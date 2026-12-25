import SwiftUI
import AppKit
import AVFoundation
import Observation
import CryptoKit
import ImageIO

nonisolated enum MediaFormatting {
    private static let lock = NSLock()
    private static let fileSizeFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        return formatter
    }()
    private static let binarySpeedFormatter: ByteCountFormatter = {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .binary
        return formatter
    }()

    static func fileSize(_ bytes: Int64) -> String {
        lock.lock()
        defer { lock.unlock() }
        return fileSizeFormatter.string(fromByteCount: bytes)
    }

    static func binarySpeed(_ bytesPerSecond: Double) -> String {
        lock.lock()
        defer { lock.unlock() }
        return binarySpeedFormatter.string(fromByteCount: Int64(bytesPerSecond)) + "/s"
    }
}

private actor ThumbnailLimiter {
    static let shared = ThumbnailLimiter(limit: 4)
    private let limit: Int
    private var active = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    init(limit: Int) { self.limit = limit }

    private func acquire() async {
        if active < limit {
            active += 1
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func release() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            active = max(0, active - 1)
        }
    }

    func run<T: Sendable>(_ operation: @escaping @Sendable () async -> T) async -> T {
        await acquire()
        defer { release() }
        return await Task.detached(priority: .utility) {
            await operation()
        }.value
    }
}

nonisolated private enum ThumbnailIO {
    static func downsampledCGImage(at url: URL, maxPixelSize: Int) -> CGImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithURL(url as CFURL, sourceOptions as CFDictionary) else { return nil }
        return thumbnailCGImage(from: source, maxPixelSize: maxPixelSize)
    }

    static func downsampledCGImage(data: Data, maxPixelSize: Int) -> CGImage? {
        let sourceOptions: [CFString: Any] = [kCGImageSourceShouldCache: false]
        guard let source = CGImageSourceCreateWithData(data as CFData, sourceOptions as CFDictionary) else { return nil }
        return thumbnailCGImage(from: source, maxPixelSize: maxPixelSize)
    }

    private static func thumbnailCGImage(from source: CGImageSource, maxPixelSize: Int) -> CGImage? {
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    static func writeJPEG(_ cgImage: CGImage, to url: URL, quality: CGFloat = 0.8) {
        let bitmap = NSBitmapImageRep(cgImage: cgImage)
        if let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: quality]) {
            try? jpeg.write(to: url, options: .atomic)
        }
    }
}

@Observable @MainActor
final class HoverPreview {
    static let shared = HoverPreview()
    var activeID: UUID?
    var player: AVPlayer?
    private var pending: Task<Void, Never>?
    private var observer: Any?
    func begin(id: UUID, file: URL) {
        stop()
        activeID = id
        pending = Task {
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, activeID == id else { return }
            let asset = AVURLAsset(url: file)
            guard let duration = try? await asset.load(.duration), duration.seconds > 0,
                  (try? await asset.load(.isPlayable)) == true,
                  !Task.isCancelled, activeID == id else { return }
            let player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
            player.isMuted = true
            let limit = min(6, duration.seconds)
            self.player = player
            observer = player.addPeriodicTimeObserver(forInterval: CMTime(seconds: 0.1, preferredTimescale: 600), queue: .main) { [weak player] time in
                if time.seconds >= max(0.1, limit - 0.05) { player?.seek(to: .zero); player?.play() }
            }
            player.play()
        }
    }
    func stop(id: UUID? = nil) {
        if let id, id != activeID { return }
        pending?.cancel(); pending = nil
        if let observer, let player { player.removeTimeObserver(observer) }
        observer = nil
        player?.pause(); player?.replaceCurrentItem(with: nil)
        player = nil; activeID = nil
    }
}

@MainActor enum MediaThumbnails {
    private static let memory: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 200
        return cache
    }()
    private static let fastPathMemory: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 200
        return cache
    }()
    private static let durations: NSCache<NSString, NSNumber> = {
        let cache = NSCache<NSString, NSNumber>()
        cache.countLimit = 1000
        return cache
    }()
    private static var ensuredCacheFolder = false

    nonisolated private static func keyString(path: String, timestamp: TimeInterval) -> String {
        "\(path)|\(timestamp)"
    }

    nonisolated private static func diskFilenameKey(for key: String) -> String {
        SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func cachedImage(for file: URL, modifiedAt: Date? = nil) -> NSImage? {
        let path = file.standardizedFileURL.path
        if let modifiedAt,
           let exact = memory.object(forKey: keyString(path: path, timestamp: modifiedAt.timeIntervalSince1970) as NSString) {
            return exact
        }
        return fastPathMemory.object(forKey: path as NSString)
    }

    static func cachedDuration(for file: URL, modifiedAt: Date? = nil) -> Double? {
        let path = file.standardizedFileURL.path
        let timestamp = modifiedAt?.timeIntervalSince1970
            ?? (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970
            ?? 0
        return durations.object(forKey: keyString(path: path, timestamp: timestamp) as NSString)?.doubleValue
    }

    static func duration(for file: URL, modifiedAt: Date? = nil) async -> Double? {
        let path = file.standardizedFileURL.path
        if let cached = cachedDuration(for: file, modifiedAt: modifiedAt) {
            return cached
        }
        let knownTimestamp = modifiedAt?.timeIntervalSince1970
        let result: (timestamp: TimeInterval, duration: Double)? = await ThumbnailLimiter.shared.run {
            if Task.isCancelled { return nil }
            let timestamp = knownTimestamp
                ?? (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970
                ?? 0
            let asset = AVURLAsset(url: file)
            guard let value = try? await asset.load(.duration), !Task.isCancelled else { return nil }
            let seconds = value.seconds
            guard seconds.isFinite, seconds > 0 else { return nil }
            return (timestamp, seconds)
        }
        guard let result, !Task.isCancelled else { return nil }
        durations.setObject(NSNumber(value: result.duration), forKey: keyString(path: path, timestamp: result.timestamp) as NSString)
        return result.duration
    }

    static func image(file: URL, mode: DownloadMode, modifiedAt: Date? = nil) async -> NSImage? {
        let path = file.standardizedFileURL.path
        if let modifiedAt,
           let cached = memory.object(forKey: keyString(path: path, timestamp: modifiedAt.timeIntervalSince1970) as NSString) {
            return cached
        }

        let cacheFolder = DependencyManager.shared.supportDirectory.appendingPathComponent("thumbnails")
        if !ensuredCacheFolder {
            try? FileManager.default.createDirectory(at: cacheFolder, withIntermediateDirectories: true)
            ensuredCacheFolder = true
        }
        let ffmpegPath = DependencyManager.shared.ffmpegPath
        let ffmpegEnv = DependencyManager.enhancedEnvironment
        let knownTimestamp = modifiedAt?.timeIntervalSince1970

        if let knownTimestamp {
            let memKey = keyString(path: path, timestamp: knownTimestamp) as NSString
            if let cached = memory.object(forKey: memKey) {
                return cached
            }
        }

        enum LoadedImage: Sendable {
            case cgImage(CGImage, TimeInterval)
            case fallbackFile(URL, TimeInterval)
        }

        let loaded: LoadedImage? = await ThumbnailLimiter.shared.run {
            if Task.isCancelled { return nil }
            let timestamp = knownTimestamp
                ?? (try? file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970
                ?? 0

            if mode == .thumbnailOnly {
                if let cgImage = ThumbnailIO.downsampledCGImage(at: file, maxPixelSize: 640) {
                    return .cgImage(cgImage, timestamp)
                }
                return .fallbackFile(file, timestamp)
            }

            let key = keyString(path: path, timestamp: timestamp)
            let disk = cacheFolder.appendingPathComponent(diskFilenameKey(for: key) + ".jpg")
            if let diskCG = ThumbnailIO.downsampledCGImage(at: disk, maxPixelSize: 640) {
                return .cgImage(diskCG, timestamp)
            }

            let asset = AVURLAsset(url: file)
            if mode == .audio, let metadata = try? await asset.load(.commonMetadata) {
                for item in metadata where item.commonKey == .commonKeyArtwork {
                    if let data = try? await item.load(.dataValue), !Task.isCancelled {
                        if let cgImage = ThumbnailIO.downsampledCGImage(data: data, maxPixelSize: 640) {
                            ThumbnailIO.writeJPEG(cgImage, to: disk)
                            return .cgImage(cgImage, timestamp)
                        }
                    }
                }
            }

            if Task.isCancelled { return nil }
            let videoTracks = (try? await asset.loadTracks(withMediaType: .video)) ?? []
            if !videoTracks.isEmpty {
                let generator = AVAssetImageGenerator(asset: asset)
                generator.appliesPreferredTrackTransform = true
                generator.maximumSize = CGSize(width: 640, height: 360)
                generator.requestedTimeToleranceBefore = CMTime(seconds: 1, preferredTimescale: 600)
                generator.requestedTimeToleranceAfter = CMTime(seconds: 2, preferredTimescale: 600)

                var generated = try? await generator.image(at: CMTime(seconds: 0.5, preferredTimescale: 600))
                if generated == nil, !Task.isCancelled {
                    generated = try? await generator.image(at: .zero)
                }
                if let result = generated, !Task.isCancelled {
                    ThumbnailIO.writeJPEG(result.image, to: disk)
                    return .cgImage(result.image, timestamp)
                }
            }

            if mode != .audio, !Task.isCancelled {
                let process = Process()
                process.executableURL = ffmpegPath
                process.environment = ffmpegEnv
                process.arguments = ["-hide_banner", "-loglevel", "error", "-nostdin", "-y", "-i", file.path, "-frames:v", "1", "-vf", "scale=640:-2", disk.path]
                let result = await MediaProcess.run(process)
                if result.code == 0, !Task.isCancelled,
                   let diskCG = ThumbnailIO.downsampledCGImage(at: disk, maxPixelSize: 640) {
                    return .cgImage(diskCG, timestamp)
                }
            }
            return nil
        }

        guard let loaded, !Task.isCancelled else { return nil }
        let timestamp: TimeInterval
        let nsImage: NSImage?
        switch loaded {
        case .cgImage(let cgImage, let ts):
            timestamp = ts
            nsImage = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        case .fallbackFile(let fallbackURL, let ts):
            timestamp = ts
            nsImage = NSImage(contentsOf: fallbackURL)
        }
        guard let nsImage else { return nil }
        let memKey = keyString(path: path, timestamp: timestamp) as NSString
        memory.setObject(nsImage, forKey: memKey)
        fastPathMemory.setObject(nsImage, forKey: path as NSString)
        return nsImage
    }
}

private final class PreviewLayerView: NSView {
    let videoLayer = AVPlayerLayer()
    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        videoLayer.videoGravity = .resizeAspectFill
        layer?.addSublayer(videoLayer)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    override func layout() { super.layout(); videoLayer.frame = bounds }
}
private struct SilentVideo: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> PreviewLayerView { PreviewLayerView() }
    func updateNSView(_ view: PreviewLayerView, context: Context) { view.videoLayer.player = player }
    static func dismantleNSView(_ view: PreviewLayerView, coordinator: ()) { view.videoLayer.player = nil }
}

struct MediaPreview: View {
    let id: UUID
    let file: URL?
    let thumbnail: URL?
    let mode: DownloadMode
    var revision: Date? = nil
    @State private var image: NSImage?
    @State private var previews = HoverPreview.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var playable: Bool { mode == .video || mode == .cut }
    private var displayedImage: NSImage? {
        image ?? file.flatMap { MediaThumbnails.cachedImage(for: $0, modifiedAt: revision) }
    }
    var body: some View {
        GeometryReader { geometry in
            ZStack {
                H3.ink100
                if let shown = displayedImage {
                    Image(nsImage: shown).resizable().scaledToFill()
                } else if let thumbnail {
                    AsyncImage(url: thumbnail) { image in image.resizable().scaledToFill() }
                        placeholder: { glyph }
                } else { glyph }
                if previews.activeID == id, let player = previews.player { SilentVideo(player: player) }
            }
            .frame(width: geometry.size.width, height: geometry.size.height)
            .clipped()
        }
        .onHover { hover in
            if hover && playable && !reduceMotion, let file, FileManager.default.fileExists(atPath: file.path) {
                previews.begin(id: id, file: file)
            } else { previews.stop(id: id) }
        }
        .task(id: "\(file?.absoluteString ?? "")|\(revision?.timeIntervalSince1970 ?? 0)") {
            previews.stop(id: id)
            guard let file else {
                image = nil
                return
            }
            let loaded = await MediaThumbnails.image(file: file, mode: mode)
            if !Task.isCancelled {
                image = loaded
            }
        }
        .onDisappear { previews.stop(id: id) }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in previews.stop(id: id) }
    }
    private var glyph: some View {
        Image(systemName: mode == .audio ? "music.note" : mode == .thumbnailOnly ? "photo" : "play.rectangle")
            .font(.system(size: 28)).foregroundStyle(H3.ink300)
    }
}

struct MediaActionStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        ActionSurface(configuration: configuration, enabled: enabled)
    }
    private struct ActionSurface: View {
        let configuration: ButtonStyle.Configuration
        let enabled: Bool
        @State private var hover = false
        var body: some View {
            configuration.label.font(.system(size: 12, weight: .medium))
                .frame(minWidth: 28, minHeight: 28)
                .foregroundStyle(enabled ? (hover ? H3.blue500 : H3.blue400) : H3.ink300)
                .scaleEffect(configuration.isPressed ? 0.96 : 1)
                .onHover { hover = $0 }
                .animation(H3.easeOut, value: hover)
                .animation(H3.appleSnap, value: configuration.isPressed)
        }
    }
}

struct MediaFileActions: View {
    let file: URL
    let mode: DownloadMode
    var isAvailable: Bool? = nil
    var onFocusChange: ((Bool) -> Void)? = nil
    private enum Action: Hashable { case open, finder, trim }
    @FocusState private var focusedAction: Action?
    @Environment(\.openWindow) private var openWindow
    private var available: Bool { isAvailable ?? FileManager.default.fileExists(atPath: file.path) }
    var body: some View {
        HStack(spacing: 6) {
            Button {
                if mode == .thumbnailOnly { NSWorkspace.shared.open(file) }
                else { NSWorkspace.openInQuickTime(url: file) }
            } label: { Image(systemName: mode == .thumbnailOnly ? "arrow.up.forward.app" : "play.rectangle") }
            .help(mode == .thumbnailOnly ? "Open image" : "Open in QuickTime")
            .focused($focusedAction, equals: .open)
            Button { NSWorkspace.shared.activateFileViewerSelecting([file]) } label: { Image(systemName: "folder") }.help("Show in Finder")
                .focused($focusedAction, equals: .finder)
            if mode != .thumbnailOnly {
                Button {
                    HoverPreview.shared.stop()
                    CutCoordinator.shared.pendingSource = .local(file)
                    openWindow(id: "cut")
                    NSApp.activate(ignoringOtherApps: true)
                } label: { Image(systemName: "scissors") }.help("Trim this file")
                    .focused($focusedAction, equals: .trim)
            }
        }
        .buttonStyle(MediaActionStyle())
        .disabled(!available)
        .onChange(of: focusedAction) { _, value in onFocusChange?(value != nil) }
    }
}

struct MediaGalleryCard: View {
    let entry: HistoryEntry
    @State private var hover = false
    @State private var localDuration: Double?
    @State private var checkedAvailable: Bool?
    private var isAvailable: Bool {
        checkedAvailable ?? (entry.outcome == .finished && entry.outputFile != nil)
    }
    private var previewDuration: Double? {
        entry.durationSeconds
            ?? localDuration
            ?? entry.outputFile.flatMap { MediaThumbnails.cachedDuration(for: $0, modifiedAt: entry.finishedAt) }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            MediaPreview(id: entry.id, file: isAvailable ? entry.outputFile : nil, thumbnail: entry.thumbnailURL, mode: entry.mode, revision: entry.finishedAt)
                .frame(height: 142)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(alignment: .bottomTrailing) {
                    if let duration = previewDuration {
                        Text(MediaTime.format(duration).dropLast(4)).font(.system(size: 10, design: .monospaced))
                            .padding(5).foregroundStyle(.white).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 4)).padding(7)
                    }
                }
            Text(entry.title).font(H3.body(size: 13, weight: .semibold)).lineLimit(2).frame(height: 36, alignment: .topLeading)
            HStack {
                Label(entry.mode.rawValue.capitalized, systemImage: entry.mode == .audio ? "waveform" : "film")
                Spacer()
                if let bytes = entry.fileSizeBytes { Text(MediaFormatting.fileSize(bytes)) }
            }.font(H3.body(size: 10)).foregroundStyle(H3.ink500)
            HStack {
                if let file = entry.outputFile { MediaFileActions(file: file, mode: entry.mode, isAvailable: isAvailable) }
                Spacer()
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entry.url, forType: .string)
                } label: { Image(systemName: "link") }.buttonStyle(MediaActionStyle()).help("Copy source")
            }
            if entry.outcome != .finished || !isAvailable {
                Label(entry.outcome == .finished ? "File unavailable" : entry.outcome.rawValue.capitalized,
                      systemImage: "exclamationmark.circle").font(H3.body(size: 11)).foregroundStyle(H3.orange)
            }
            if let error = entry.errorMessage { Text(error).font(H3.body(size: 11)).foregroundStyle(H3.red).lineLimit(2) }
        }
        .padding(12)
        .background(H3.cardFill, in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).stroke(hover ? H3.blue400.opacity(0.45) : H3.cardStroke, lineWidth: 1))
        .onHover { hover = $0 }
        .task(id: "\(entry.outputFile?.path ?? "")|\(entry.finishedAt)") {
            guard let file = entry.outputFile else {
                checkedAvailable = false
                return
            }
            let exists = await Task.detached(priority: .utility) {
                FileManager.default.fileExists(atPath: file.path)
            }.value
            guard !Task.isCancelled else { return }
            checkedAvailable = exists
            if exists, entry.durationSeconds == nil, entry.mode != .thumbnailOnly {
                if let seconds = await MediaThumbnails.duration(for: file) {
                    localDuration = seconds
                }
            }
        }
        .contextMenu {
            Button("Copy source URL", systemImage: "link") {
                NSPasteboard.general.clearContents(); NSPasteboard.general.setString(entry.url, forType: .string)
            }
            if HistoryStore.shared.contains(id: entry.id) {
                Button("Remove from history", systemImage: "trash", role: .destructive) { HistoryStore.shared.remove(entry) }
            }
        }
    }
}
