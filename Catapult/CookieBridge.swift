import Foundation
import CommonCrypto
import SQLite3
import CryptoKit
import Security
import Darwin

// Helium and Ardia aren't in yt-dlp's `--cookies-from-browser` list, so
// passing those names upstream fails with "unsupported browser". We do the
// extraction ourselves instead: snapshot the Chromium cookie database, decrypt
// rows with the browser's login-keychain key, and write a Netscape cookies.txt
// that yt-dlp consumes via `--cookies`.

/// Shared cookie-flag resolution for every yt-dlp invocation. Native
/// browsers map straight to `--cookies-from-browser`; Helium and Ardia go
/// through an exported Netscape file.
struct CookieImport {
    let arguments: [String]
    let profile: String?
    let error: String?
    let temporaryFile: URL?
    func cleanup() { if let temporaryFile { try? FileManager.default.removeItem(at: temporaryFile) } }
}

enum CookieArgs {
    private static let defaultCacheMaxAge: TimeInterval = 600

    static func resolve(for url: String, source: CookieSource? = nil, refresh: Bool = false) async -> CookieImport {
        let resolved = source ?? AppSettings.shared.cookieSource(for: url)
        if resolved == .off { return CookieImport(arguments: [], profile: nil, error: nil, temporaryFile: nil) }
        if let browser = resolved.chromiumBridgeBrowser {
            let profile = AppSettings.shared.chromiumProfile(for: resolved)
            let maxAge: TimeInterval = refresh ? 0 : defaultCacheMaxAge
            let result = await Task.detached(priority: .userInitiated) {
                HeliumCookieBridge.operationExport(browser: browser, profile: profile, maxAge: maxAge)
            }.value
            return CookieImport(arguments: result.file.map { ["--cookies", $0.path] } ?? [],
                                profile: result.profile, error: result.error, temporaryFile: result.file)
        }
        return CookieImport(arguments: ["--cookies-from-browser", resolved.ytdlpName!],
                            profile: resolved.label, error: nil, temporaryFile: nil)
    }
}

// The project builds with default MainActor isolation; this bridge does
// blocking file/keychain/sqlite work and runs on background tasks.
nonisolated enum HeliumCookieBridge {
    enum Browser: String, Sendable, CaseIterable {
        case helium, ardia

        var displayName: String {
            switch self {
            case .helium: return "Helium"
            case .ardia:  return "Ardia"
            }
        }

        var dataDirCandidates: [String] {
            switch self {
            case .helium:
                return [
                    ("~/Library/Application Support/net.imput.helium" as NSString).expandingTildeInPath,
                    ("~/Library/Application Support/Helium" as NSString).expandingTildeInPath,
                ]
            case .ardia:
                return [
                    ("~/Library/Application Support/com.ardia.browser/Chromium" as NSString).expandingTildeInPath,
                    ("~/Library/Application Support/com.ardia.browser" as NSString).expandingTildeInPath,
                    ("~/Library/Application Support/Ardia" as NSString).expandingTildeInPath,
                ]
            }
        }

        var keychainServices: [(service: String, account: String)] {
            switch self {
            case .helium:
                return [
                    ("Helium Storage Key", "Helium"),
                    ("Helium Safe Storage", "Helium"),
                ]
            case .ardia:
                return [
                    ("Ardia Safe Storage", "Ardia"),
                    ("Ardia Storage Key", "Ardia"),
                ]
            }
        }

        var exportFilename: String {
            switch self {
            case .helium: return "helium.txt"
            case .ardia:  return "ardia.txt"
            }
        }
    }

    nonisolated(unsafe) static private(set) var lastError: String?

    /// Test hook — when set, replaces the login-keychain lookup so the
    /// export pipeline can be exercised end-to-end without a real browser
    /// install. Never set in production code paths.
    nonisolated(unsafe) static var keychainPasswordOverride: String?

    // Chromium os_crypt constants for macOS.
    private static let pbkdfSalt = Data("saltysalt".utf8)
    private static let pbkdfIterations: UInt32 = 1003
    private static let keyLength = 16
    private static let iv = Data(repeating: 0x20, count: 16)  // 16 spaces
    private static let hashPrefixLength = 32                   // SHA-256 prefix, meta version ≥ 24

    struct CacheEntry: Sendable {
        let dbMtime: Date
        let database: URL
        let fingerprint: String
        let file: URL
        let at: Date
    }
    private static let exportLock = NSLock()
    struct Profile: Identifiable, Sendable {
        let id: String
        let label: String
        let database: URL
    }
    struct ExportResult: Sendable { let file: URL?; let profile: String?; let error: String? }

    private struct LocalStateInfo: Sendable {
        let infoCacheNames: [String: String]
        let preferredProfiles: [String]
    }
    private static let stateLock = NSLock()
    nonisolated(unsafe) private static var localStateCache: [String: (mtime: Date, info: LocalStateInfo)] = [:]

    private static let keyLock = NSLock()
    nonisolated(unsafe) private static var derivedKeyCache: [String: Data] = [:]

    private static func localStateInfo(for rootURL: URL) -> LocalStateInfo {
        let stateURL = rootURL.appendingPathComponent("Local State")
        let mtime = (try? stateURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        stateLock.lock()
        if let cached = localStateCache[stateURL.path], cached.mtime == mtime {
            stateLock.unlock()
            return cached.info
        }
        stateLock.unlock()

        var infoNames: [String: String] = [:]
        var preferred: [String] = []
        if let data = try? Data(contentsOf: stateURL),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let profile = json["profile"] as? [String: Any] {
            if let infoCache = profile["info_cache"] as? [String: [String: Any]] {
                for (dirName, meta) in infoCache {
                    if let name = meta["name"] as? String, !name.isEmpty {
                        infoNames[dirName] = name
                    }
                }
            }
            if let lastUsed = profile["last_used"] as? String, !lastUsed.isEmpty {
                preferred.append(lastUsed)
            }
            if let active = profile["last_active_profiles"] as? [String] {
                for name in active where !name.isEmpty && !preferred.contains(name) {
                    preferred.append(name)
                }
            }
            if let ordered = profile["profiles_order"] as? [String] {
                for name in ordered where !name.isEmpty && !preferred.contains(name) {
                    preferred.append(name)
                }
            }
        }
        let info = LocalStateInfo(infoCacheNames: infoNames, preferredProfiles: preferred)
        stateLock.lock()
        localStateCache[stateURL.path] = (mtime, info)
        stateLock.unlock()
        return info
    }

    static func profiles(browser: Browser = .helium, roots: [String]? = nil) -> [Profile] {
        let fm = FileManager.default
        var byID: [String: Profile] = [:]
        for root in roots ?? browser.dataDirCandidates {
            let rootURL = URL(fileURLWithPath: root)
            guard let children = try? fm.contentsOfDirectory(at: rootURL, includingPropertiesForKeys: nil) else { continue }
            let stateInfo = localStateInfo(for: rootURL)
            for child in children {
                let dirName = child.lastPathComponent
                let isKnownProfile = dirName == "Default"
                    || dirName.hasPrefix("Profile ")
                    || stateInfo.infoCacheNames[dirName] != nil
                guard isKnownProfile else { continue }
                let candidates = [child.appendingPathComponent("Network/Cookies"), child.appendingPathComponent("Cookies")]
                guard let database = candidates.first(where: { fm.fileExists(atPath: $0.path) }) else { continue }
                let label = stateInfo.infoCacheNames[dirName] ?? dirName
                byID[child.path] = Profile(id: child.path, label: label, database: database)
            }
        }
        return byID.values.sorted { $0.id < $1.id }
    }

    static func selectedProfile(_ id: String, browser: Browser = .helium, roots: [String]? = nil) -> Profile? {
        let available = profiles(browser: browser, roots: roots)
        guard !available.isEmpty else { return nil }
        if !id.isEmpty, let explicit = available.first(where: { $0.id == id }) {
            return explicit
        }

        let byID = Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0) })
        let nonEmpty: (Profile) -> Bool = { profile in
            let size = (try? profile.database.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return size > 0
        }

        for root in roots ?? browser.dataDirCandidates {
            let rootURL = URL(fileURLWithPath: root)
            let preferredNames = localStateInfo(for: rootURL).preferredProfiles
            for name in preferredNames {
                let candidateID = rootURL.appendingPathComponent(name).path
                if let match = byID[candidateID], nonEmpty(match) {
                    return match
                }
            }
            for name in preferredNames {
                let candidateID = rootURL.appendingPathComponent(name).path
                if let match = byID[candidateID] {
                    return match
                }
            }
        }

        return available.max { lhs, rhs in
            let lSize = (try? lhs.database.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            let rSize = (try? rhs.database.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            if (lSize > 0) != (rSize > 0) { return rSize > 0 }
            let lDate = (try? lhs.database.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            let rDate = (try? rhs.database.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            return lDate < rDate
        } ?? available.first
    }

    private static func fingerprint(_ database: URL) -> String {
        [database.path, database.path + "-wal", database.path + "-journal"].map { path in
            var st = stat()
            if stat(path, &st) == 0 {
                return "\(path):\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec):\(st.st_size)"
            }
            return "\(path):missing"
        }.joined(separator: "|")
    }

    static func operationExport(profile: String, maxAge: TimeInterval) -> ExportResult {
        operationExport(browser: .helium, profile: profile, maxAge: maxAge)
    }

    static func operationExport(browser: Browser, profile: String, maxAge: TimeInterval) -> ExportResult {
        exportLock.lock(); defer { exportLock.unlock() }
        let selected = selectedProfile(profile, browser: browser)
        guard let file = exportUnlocked(browser: browser, maxAge: maxAge, selected: selected) else {
            return ExportResult(file: nil, profile: selected?.label, error: lastError)
        }
        let privateFile = file.deletingLastPathComponent().appendingPathComponent("operation-\(UUID().uuidString).txt")
        do {
            try FileManager.default.copyItem(at: file, to: privateFile)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: privateFile.path)
            return ExportResult(file: privateFile, profile: selected?.label, error: nil)
        } catch { return ExportResult(file: nil, profile: selected?.label, error: error.localizedDescription) }
    }
    /// SQLite backup includes committed WAL transactions without copying inconsistent sidecars.
    static func snapshot(database: URL, to destination: URL) throws {
        var source: OpaquePointer?, target: OpaquePointer?
        guard sqlite3_open_v2(database.path, &source, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            if let source { sqlite3_close(source) }
            throw CookieError.sqlite("Could not open the cookie database.")
        }
        defer { sqlite3_close(source) }
        guard sqlite3_open(destination.path, &target) == SQLITE_OK else {
            if let target { sqlite3_close(target) }
            throw CookieError.sqlite("Could not create the cookie snapshot.")
        }
        defer { sqlite3_close(target) }
        sqlite3_busy_timeout(source, 1500)
        guard let backup = sqlite3_backup_init(target, "main", source, "main") else {
            throw CookieError.sqlite("Could not start the cookie snapshot.")
        }
        var status: Int32 = SQLITE_OK
        for _ in 0..<20 {
            status = sqlite3_backup_step(backup, -1)
            if status == SQLITE_DONE { break }
            if status != SQLITE_BUSY && status != SQLITE_LOCKED { break }
            sqlite3_sleep(50)
        }
        let finish = sqlite3_backup_finish(backup)
        guard status == SQLITE_DONE && finish == SQLITE_OK else { throw CookieError.sqlite("Cookie database is busy. Try refreshing cookies.") }
    }

    private enum CookieError: LocalizedError {
        case sqlite(String)
        var errorDescription: String? {
            if case .sqlite(let m) = self { return m }
            return nil
        }
    }
    nonisolated(unsafe) private static var caches: [String: CacheEntry] = [:]
    private static let cacheLock = NSLock()

    private static func cachedExport(maxAge: TimeInterval, dbMtime: Date, database: URL, currentFingerprint: String) -> URL? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let cache = caches[database.path],
              Date().timeIntervalSince(cache.at) < maxAge,
              cache.dbMtime == dbMtime, cache.database == database, cache.fingerprint == currentFingerprint,
              FileManager.default.fileExists(atPath: cache.file.path) else { return nil }
        return cache.file
    }

    private static func storeCache(_ entry: CacheEntry) {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        caches[entry.database.path] = entry
    }

    /// Where the Netscape file is written (the catapult-cli.sh wrapper
    /// also picks helium.txt up for `capu` downloads).
    static var exportURL: URL {
        exportURL(for: .helium)
    }

    static func exportURL(for browser: Browser) -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory,
                                            in: .userDomainMask).first!
        return base
            .appendingPathComponent("Catapult", isDirectory: true)
            .appendingPathComponent("cookies", isDirectory: true)
            .appendingPathComponent(browser.exportFilename)
    }

    /// Export a browser's cookies to a Netscape-format file. Returns the file
    /// URL, or nil (with `lastError` explaining why). A fresh export is
    /// reused while the cookie DB + sidecars remain unchanged within `maxAge`.
    static func exportCookieFile(browser: Browser = .helium, maxAge: TimeInterval = 600) -> URL? {
        exportLock.lock(); defer { exportLock.unlock() }
        return exportUnlocked(browser: browser, maxAge: maxAge, selected: selectedProfile("", browser: browser))
    }

    private static func exportUnlocked(browser: Browser, maxAge: TimeInterval, selected: Profile?) -> URL? {
        lastError = nil
        let fm = FileManager.default
        let name = browser.displayName
        guard let selected else {
            lastError = "\(name)'s cookie database wasn't found — is \(name) installed?"
            return nil
        }
        let db = selected.database
        let initialFingerprint = fingerprint(db)
        let mtime = (try? db.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
        if maxAge > 0, let file = cachedExport(maxAge: maxAge, dbMtime: mtime, database: db, currentFingerprint: initialFingerprint) {
            return file
        }

        let bypassKeyCache = (keychainPasswordOverride != nil)
        guard var resolved = resolvedKey(for: browser, bypassCache: bypassKeyCache) else {
            if lastError == nil {
                lastError = "Couldn't read \(name)'s encryption key from the login keychain — unlock it or approve access, then retry."
            }
            return nil
        }

        // A running browser keeps the cookie database locked — work on a copy.
        let tmp = fm.temporaryDirectory
            .appendingPathComponent("\(browser.rawValue)-cookies-\(UUID().uuidString)", isDirectory: true)
        do {
            try fm.createDirectory(at: tmp, withIntermediateDirectories: true)
        } catch {
            lastError = "Couldn't create a temp folder: \(error.localizedDescription)"
            return nil
        }
        defer { try? fm.removeItem(at: tmp) }

        let dbCopy = tmp.appendingPathComponent("Cookies")
        do {
            try snapshot(database: db, to: dbCopy)
        } catch {
            lastError = "Couldn't copy \(name)'s cookie database: \(error.localizedDescription)"
            return nil
        }

        var cookies: [NetscapeCookie]
        do {
            cookies = try readCookies(from: dbCopy, key: resolved.key)
        } catch {
            lastError = "Couldn't read \(name)'s cookie database: \(error.localizedDescription)"
            return nil
        }
        if cookies.isEmpty && resolved.fromCache {
            invalidateCachedKey(for: browser)
            if let fresh = resolvedKey(for: browser, bypassCache: true) {
                resolved = fresh
                do {
                    cookies = try readCookies(from: dbCopy, key: resolved.key)
                } catch {
                    lastError = "Couldn't read \(name)'s cookie database: \(error.localizedDescription)"
                    return nil
                }
            } else {
                if lastError == nil {
                    lastError = "Couldn't read \(name)'s encryption key from the login keychain — unlock it or approve access, then retry."
                }
                return nil
            }
        }
        if cookies.isEmpty {
            invalidateCachedKey(for: browser)
            lastError = "\(name) had no readable cookies — open \(name) and sign in to the site first."
            return nil
        }
        if keychainPasswordOverride == nil {
            storeCachedKey(resolved.key, for: browser)
        }

        let destination = exportURL(for: browser)
        do {
            try writeNetscapeFile(cookies, browser: browser, to: destination)
        } catch {
            lastError = "Couldn't write the cookie file: \(error.localizedDescription)"
            return nil
        }
        storeCache(CacheEntry(dbMtime: mtime, database: db, fingerprint: initialFingerprint, file: destination, at: Date()))
        return destination
    }

    // MARK: - Netscape output

    private struct NetscapeCookie {
        let domain: String
        let includeSubdomains: Bool
        let path: String
        let secure: Bool
        let expiry: Int64   // unix seconds; 0 = session cookie
        let name: String
        let value: String
    }

    private static func writeNetscapeFile(_ cookies: [NetscapeCookie], browser: Browser, to destination: URL) throws {
        var out = ""
        out.reserveCapacity(cookies.count * 128 + 128)
        out += "# Netscape HTTP Cookie File\n"
        out += "# Generated by Catapult from \(browser.displayName)'s cookie database. Do not edit.\n"
        for c in cookies {
            out += c.domain
            out += "\t"
            out += c.includeSubdomains ? "TRUE" : "FALSE"
            out += "\t"
            out += c.path.isEmpty ? "/" : c.path
            out += "\t"
            out += c.secure ? "TRUE" : "FALSE"
            out += "\t"
            out += String(c.expiry)
            out += "\t"
            out += sanitizeField(c.name)
            out += "\t"
            out += sanitizeField(c.value)
            out += "\n"
        }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                withIntermediateDirectories: true)
        try out.write(to: destination, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600],
                                              ofItemAtPath: destination.path)
    }

    // Tabs/newlines would corrupt the Netscape record structure.
    private static func sanitizeField(_ s: String) -> String {
        guard s.contains(where: { $0 == "\t" || $0 == "\r" || $0 == "\n" }) else { return s }
        return String(s.map { $0 == "\t" || $0 == "\r" || $0 == "\n" ? " " : $0 })
    }

    // MARK: - Database discovery

    // MARK: - Keychain + crypto

    private static var keysCacheURL: URL {
        exportURL(for: .helium).deletingLastPathComponent().appendingPathComponent("keys.json")
    }

    private static func readKeysFileLocked() -> [String: String] {
        guard keychainPasswordOverride == nil,
              let data = try? Data(contentsOf: keysCacheURL),
              let dict = try? JSONDecoder().decode([String: String].self, from: data) else {
            return [:]
        }
        return dict
    }

    private static func writeKeysFileLocked(_ dict: [String: String]) {
        guard keychainPasswordOverride == nil else { return }
        let url = keysCacheURL
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard let data = try? JSONEncoder().encode(dict) else { return }
        try? data.write(to: url, options: .atomic)
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private static func resolvedKey(for browser: Browser, bypassCache: Bool) -> (key: Data, fromCache: Bool)? {
        if !bypassCache {
            if let cached = cachedKey(for: browser) {
                return (cached, true)
            }
        } else {
            invalidateCachedKey(for: browser)
        }
        guard let password = keychainPassword(for: browser) else {
            return nil
        }
        guard let key = deriveKey(password: password) else {
            lastError = "Couldn't derive \(browser.displayName)'s cookie decryption key."
            return nil
        }
        return (key, false)
    }

    private static func cachedKey(for browser: Browser) -> Data? {
        keyLock.lock()
        defer { keyLock.unlock() }
        if let cached = derivedKeyCache[browser.rawValue] {
            return cached
        }
        let disk = readKeysFileLocked()
        if let b64 = disk[browser.rawValue],
           let data = Data(base64Encoded: b64),
           data.count == keyLength {
            derivedKeyCache[browser.rawValue] = data
            return data
        }
        return nil
    }

    private static func storeCachedKey(_ key: Data, for browser: Browser) {
        guard key.count == keyLength else { return }
        keyLock.lock()
        defer { keyLock.unlock() }
        derivedKeyCache[browser.rawValue] = key
        guard keychainPasswordOverride == nil else { return }
        var disk = readKeysFileLocked()
        let encoded = key.base64EncodedString()
        if disk[browser.rawValue] != encoded {
            disk[browser.rawValue] = encoded
            writeKeysFileLocked(disk)
        }
    }

    private static func invalidateCachedKey(for browser: Browser) {
        keyLock.lock()
        defer { keyLock.unlock() }
        derivedKeyCache.removeValue(forKey: browser.rawValue)
        guard keychainPasswordOverride == nil else { return }
        var disk = readKeysFileLocked()
        if disk.removeValue(forKey: browser.rawValue) != nil {
            writeKeysFileLocked(disk)
        }
    }

    private static func keychainPassword(for browser: Browser) -> String? {
        if let override = keychainPasswordOverride { return override.isEmpty ? nil : override }

        var needsSecurityCLIFallback = false
        for (service, account) in browser.keychainServices {
            for acct in [account, nil] as [String?] {
                var baseQuery: [CFString: Any] = [
                    kSecClass: kSecClassGenericPassword,
                    kSecAttrService: service,
                    kSecMatchLimit: kSecMatchLimitOne,
                ]
                if let acct {
                    baseQuery[kSecAttrAccount] = acct
                }
                var dataQuery = baseQuery
                dataQuery[kSecReturnData] = true
                // Skip Keychain UI in-process: ad-hoc builds fail with -67062 on
                // "Always Allow", so interactive prompts belong on /usr/bin/security.
                dataQuery[kSecUseAuthenticationUI] = kSecUseAuthenticationUISkip

                var result: CFTypeRef?
                let status = SecItemCopyMatching(dataQuery as CFDictionary, &result)
                if status == errSecSuccess, let data = result as? Data {
                    var pw = String(data: data, encoding: .utf8) ?? ""
                    while pw.hasSuffix("\n") || pw.hasSuffix("\r") { pw.removeLast() }
                    if !pw.isEmpty { return pw }
                } else if status == errSecUserCanceled || status == errSecAuthFailed {
                    return nil
                } else if status != errSecItemNotFound {
                    needsSecurityCLIFallback = true
                } else {
                    // kSecUseAuthenticationUISkip returns errSecItemNotFound when an item
                    // requires UI; check attributes silently before skipping CLI fallback.
                    var attrQuery = baseQuery
                    attrQuery[kSecReturnAttributes] = true
                    var attrResult: CFTypeRef?
                    if SecItemCopyMatching(attrQuery as CFDictionary, &attrResult) == errSecSuccess {
                        needsSecurityCLIFallback = true
                    }
                }
            }
        }

        guard needsSecurityCLIFallback else { return nil }

        func queryCLI(_ args: [String]) -> (status: Int32, out: String)? {
            let t = Process()
            t.executableURL = URL(fileURLWithPath: "/usr/bin/security")
            t.arguments = args
            let out = Pipe(), err = Pipe()
            t.standardOutput = out
            t.standardError = err
            guard (try? t.run()) != nil else { return nil }
            let data = out.fileHandleForReading.readDataToEndOfFile()
            t.waitUntilExit()
            return (t.terminationStatus, String(data: data, encoding: .utf8) ?? "")
        }
        for (service, account) in browser.keychainServices {
            for args in [
                ["find-generic-password", "-w", "-a", account, "-s", service],
                ["find-generic-password", "-w", "-s", service],
            ] {
                guard let r = queryCLI(args), r.status == 0 else { continue }
                var pw = r.out
                while pw.hasSuffix("\n") || pw.hasSuffix("\r") { pw.removeLast() }
                if !pw.isEmpty { return pw }
            }
        }
        return nil
    }

    private static func deriveKey(password: String) -> Data? {
        var key = Data(repeating: 0, count: keyLength)
        let passwordData = Data(password.utf8)
        let salt = pbkdfSalt
        let status = key.withUnsafeMutableBytes { keyPtr in
            passwordData.withUnsafeBytes { pwPtr in
                salt.withUnsafeBytes { saltPtr in
                    CCKeyDerivationPBKDF(
                        CCPBKDFAlgorithm(kCCPBKDF2),
                        pwPtr.baseAddress?.assumingMemoryBound(to: Int8.self),
                        passwordData.count,
                        saltPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        salt.count,
                        CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA1),
                        pbkdfIterations,
                        keyPtr.baseAddress?.assumingMemoryBound(to: UInt8.self),
                        keyLength)
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        return key
    }

    /// Chromium v24 binds each encrypted value to its host with a SHA-256 prefix.
    static func decryptValue(_ encrypted: Data, key: Data, hashPrefixFirst: Bool, domain: String) -> Data? {
        guard encrypted.count > 3 else { return nil }
        let version = String(data: encrypted.prefix(3), encoding: .utf8)
        guard version == "v10" else {
            if version == "v11" || version == "v20" { return nil }
            return encrypted
        }
        guard let cipher = aesCBCDecrypt(Data(encrypted.dropFirst(3)), key: key),
              let plain = pkcs7Unpad(cipher) else { return nil }
        let value: Data
        if hashPrefixFirst {
            let digest = Data(SHA256.hash(data: Data(domain.utf8)))
            guard plain.count >= hashPrefixLength, plain.prefix(hashPrefixLength) == digest else { return nil }
            value = Data(plain.dropFirst(hashPrefixLength))
        } else { value = plain }
        return String(data: value, encoding: .utf8) == nil ? nil : value
    }

    private static func aesCBCDecrypt(_ data: Data, key: Data) -> Data? {
        guard !data.isEmpty, data.count % kCCBlockSizeAES128 == 0 else { return nil }
        var out = Data(count: data.count)
        var moved = 0
        let status = out.withUnsafeMutableBytes { outPtr in
            data.withUnsafeBytes { dataPtr in
                key.withUnsafeBytes { keyPtr in
                    iv.withUnsafeBytes { ivPtr in
                        CCCrypt(CCOperation(kCCDecrypt),
                                CCAlgorithm(kCCAlgorithmAES),
                                CCOptions(0),  // manual PKCS7 so bad padding is detectable
                                keyPtr.baseAddress, keyPtr.count,
                                ivPtr.baseAddress,
                                dataPtr.baseAddress, dataPtr.count,
                                outPtr.baseAddress, outPtr.count, &moved)
                    }
                }
            }
        }
        guard status == kCCSuccess, moved > 0 else { return nil }
        return Data(out.prefix(moved))
    }

    private static func pkcs7Unpad(_ data: Data) -> Data? {
        guard let last = data.last else { return nil }
        let pad = Int(last)
        guard pad >= 1, pad <= 16, pad <= data.count else { return nil }
        guard data.suffix(pad).allSatisfy({ Int($0) == pad }) else { return nil }
        return Data(data.dropLast(pad))
    }

    private static func withDatabase(_ url: URL, _ body: (OpaquePointer?) throws -> Void) throws {
        var db: OpaquePointer?
        guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "couldn't open database"
            sqlite3_close(db)
            throw CookieError.sqlite(msg)
        }
        defer { sqlite3_close(db) }
        try body(db)
    }

    private static func columnString(_ stmt: OpaquePointer?, _ index: Int32) -> String {
        guard let ptr = sqlite3_column_text(stmt, index) else { return "" }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return "" }
        return String(decoding: UnsafeBufferPointer(start: ptr, count: count), as: UTF8.self)
    }

    private static func readCookies(from dbURL: URL, key: Data) throws -> [NetscapeCookie] {
        var result: [NetscapeCookie] = []
        result.reserveCapacity(1024)
        try withDatabase(dbURL) { db in
            // Newer Chromium stores the secure flag as `is_secure`; older as `secure`.
            var hasIsSecure = false
            var hasSecure = false
            do {
                var pragmaStmt: OpaquePointer?
                guard sqlite3_prepare_v2(db, "PRAGMA table_info(cookies)", -1, &pragmaStmt, nil) == SQLITE_OK else {
                    throw CookieError.sqlite(String(cString: sqlite3_errmsg(db)))
                }
                defer { sqlite3_finalize(pragmaStmt) }
                while sqlite3_step(pragmaStmt) == SQLITE_ROW {
                    let colName = columnString(pragmaStmt, 1)
                    if colName == "is_secure" { hasIsSecure = true }
                    else if colName == "secure" { hasSecure = true }
                }
            }
            let secureColumn: String? = hasIsSecure ? "is_secure" : (hasSecure ? "secure" : nil)

            var metaVersion: Int64 = 0
            do {
                var metaStmt: OpaquePointer?
                if sqlite3_prepare_v2(db, "SELECT value FROM meta WHERE key = 'version'", -1, &metaStmt, nil) == SQLITE_OK {
                    defer { sqlite3_finalize(metaStmt) }
                    if sqlite3_step(metaStmt) == SQLITE_ROW {
                        metaVersion = sqlite3_column_int64(metaStmt, 0)
                    }
                }
            }
            let hashPrefixFirst = metaVersion >= 24

            let selectSQL = secureColumn.map {
                "SELECT host_key, name, value, encrypted_value, path, expires_utc, \($0) FROM cookies WHERE expires_utc = 0 OR expires_utc > ?1"
            } ?? "SELECT host_key, name, value, encrypted_value, path, expires_utc FROM cookies WHERE expires_utc = 0 OR expires_utc > ?1"

            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, selectSQL, -1, &stmt, nil) == SQLITE_OK else {
                throw CookieError.sqlite(String(cString: sqlite3_errmsg(db)))
            }
            defer { sqlite3_finalize(stmt) }
            let cutoffMicros = (Int64(Date().timeIntervalSince1970) - 60 + 11_644_473_600) * 1_000_000
            sqlite3_bind_int64(stmt, 1, cutoffMicros)

            let hasSecureCol = secureColumn != nil
            while sqlite3_step(stmt) == SQLITE_ROW {
                let domain = columnString(stmt, 0)
                let name = columnString(stmt, 1)
                guard !domain.isEmpty, !name.isEmpty else { continue }

                let plainValue = columnString(stmt, 2)
                let expiry = unixSeconds(fromChromiumMicros: sqlite3_column_int64(stmt, 5))
                let secure = hasSecureCol && sqlite3_column_int64(stmt, 6) != 0

                let value: String
                if !plainValue.isEmpty {
                    value = plainValue
                } else {
                    let encCount = Int(sqlite3_column_bytes(stmt, 3))
                    guard encCount > 0, let encPtr = sqlite3_column_blob(stmt, 3) else { continue }
                    let enc = Data(bytes: encPtr, count: encCount)
                    guard let dec = decryptValue(enc, key: key, hashPrefixFirst: hashPrefixFirst, domain: domain) else {
                        continue
                    }
                    value = String(decoding: dec, as: UTF8.self)
                }

                let path = columnString(stmt, 4)
                result.append(NetscapeCookie(
                    domain: domain,
                    includeSubdomains: domain.hasPrefix("."),
                    path: path.isEmpty ? "/" : path,
                    secure: secure,
                    expiry: expiry,
                    name: name,
                    value: value))
            }
        }
        return result
    }

    /// Chromium stores expiry as microseconds since 1601-01-01; Netscape
    /// files want unix seconds (0 = session cookie).
    private static func unixSeconds(fromChromiumMicros micros: Int64) -> Int64 {
        guard micros > 0 else { return 0 }
        let unix = micros / 1_000_000 - 11_644_473_600
        return unix > 0 ? unix : 0
    }
}
