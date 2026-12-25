import Foundation
import Observation
import UniformTypeIdentifiers
import CryptoKit

nonisolated struct LibraryFile: Sendable, Equatable {
    let url: URL
    let mode: DownloadMode
    let date: Date
    let size: Int64?
    let canonicalPath: String
    let id: UUID

    init(url: URL, mode: DownloadMode, date: Date, size: Int64?) {
        let path = url.standardizedFileURL.path
        let bytes = Array(SHA256.hash(data: Data(path.utf8)).prefix(16))
        self.url = url
        self.mode = mode
        self.date = date
        self.size = size
        self.canonicalPath = path
        self.id = UUID(uuid: (bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7], bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]))
    }
}

nonisolated enum LibraryScan {
    static func mode(for file: URL) -> DownloadMode? {
        let ext = file.pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)
        if type?.conforms(to: .movie) == true || ["mkv", "webm", "avi", "m4v"].contains(ext) { return .video }
        if type?.conforms(to: .audio) == true || ["opus", "flac", "ogg"].contains(ext) { return .audio }
        if type?.conforms(to: .image) == true || ["webp", "avif"].contains(ext) { return .thumbnailOnly }
        return nil
    }
    static func files(in folder: URL) -> [LibraryFile] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]
        guard let iterator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys,
                                                            options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { return [] }
        var files: [LibraryFile] = []
        for case let url as URL in iterator {
            guard let values = try? url.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                  let mode = mode(for: url) else { continue }
            files.append(LibraryFile(url: url, mode: mode, date: values.contentModificationDate ?? .distantPast,
                                     size: values.fileSize.map(Int64.init)))
        }
        return files.sorted { $0.date > $1.date }
    }
}

@Observable @MainActor final class MediaLibrary {
    static let shared = MediaLibrary()
    var entries: [HistoryEntry] = []
    private var scanID = UUID()
    private var scannedFolderPath: String?
    private var lastScannedFiles: [LibraryFile] = []
    private var fileMetadataByPath: [String: LibraryFile] = [:]
    private var watchedFolder: URL?
    private var directorySource: DispatchSourceFileSystemObject?
    private var debounceTask: Task<Void, Never>?
    private init() {}

    func startWatching(folder: URL) {
        let targetPath = folder.standardizedFileURL.path
        if watchedFolder?.standardizedFileURL.path == targetPath, directorySource != nil {
            return
        }
        stopWatching()
        watchedFolder = folder
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let fd = open(folder.path, O_EVTONLY)
        guard fd >= 0 else { return }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .delete, .rename, .extend, .attrib],
            queue: DispatchQueue.global(qos: .utility)
        )
        source.setEventHandler { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleDebouncedRefresh()
            }
        }
        source.setCancelHandler {
            close(fd)
        }
        directorySource = source
        source.resume()
    }

    func stopWatching() {
        debounceTask?.cancel()
        debounceTask = nil
        directorySource?.cancel()
        directorySource = nil
    }

    private func scheduleDebouncedRefresh() {
        debounceTask?.cancel()
        guard let folder = watchedFolder else { return }
        debounceTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            await self?.refresh(folder: folder)
        }
    }

    func refreshIfNeeded() async {
        let folder = watchedFolder ?? AppSettings.shared.downloadFolderURL
        await refresh(folder: folder)
    }

    func refresh(folder: URL) async {
        let generation = UUID(); scanID = generation
        let targetPath = folder.standardizedFileURL.path
        let sameFolder = scannedFolderPath == targetPath
        watchedFolder = folder
        let files = await Task.detached(priority: .utility) { LibraryScan.files(in: folder) }.value
        guard !Task.isCancelled, scanID == generation else { return }
        if sameFolder, files == lastScannedFiles { return }

        var previousDurations: [String: Double] = [:]
        for entry in entries {
            if let path = entry.canonicalPath, let duration = entry.durationSeconds {
                previousDurations[path] = duration
            }
        }
        let previousMeta = fileMetadataByPath
        scannedFolderPath = targetPath
        lastScannedFiles = files
        fileMetadataByPath = Dictionary(uniqueKeysWithValues: files.map { ($0.canonicalPath, $0) })

        entries = files.map { file in
            let unchanged = previousMeta[file.canonicalPath].map { $0.date == file.date && $0.size == file.size } ?? false
            let knownDuration = (unchanged ? previousDurations[file.canonicalPath] : nil)
                ?? MediaThumbnails.cachedDuration(for: file.url, modifiedAt: file.date)
            return HistoryEntry(
                id: file.id,
                url: file.url.absoluteString,
                title: file.url.deletingPathExtension().lastPathComponent,
                mode: file.mode,
                outputFile: file.url,
                errorMessage: nil,
                uploader: nil,
                durationSeconds: knownDuration,
                fileSizeBytes: file.size,
                finishedAt: file.date,
                source: .local(file.url),
                outcome: .finished
            )
        }
    }

    func combined(with history: [HistoryEntry], excluding active: [URL] = []) -> [HistoryEntry] {
        let existing = Set(history.compactMap(\.canonicalPath))
        let inProgress = Set(active.map { $0.standardizedFileURL.path })
        return (history + entries.filter { entry in
            guard let path = entry.canonicalPath else { return false }
            return !existing.contains(path) && !inProgress.contains(path)
        }).sorted { $0.finishedAt > $1.finishedAt }
    }
}
