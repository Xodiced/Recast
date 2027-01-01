import Foundation
import Observation
import SwiftUI

@MainActor @Observable
final class ConversionItem: Identifiable {
    enum State {
        case reading, ready, waiting
        case converting(ConversionProgress)
        case done(URL, bytes: Int64)
        case failed(String)
    }

    nonisolated let id = UUID()
    let url: URL
    var state = State.reading
    var format: OutputFormat
    var info: MediaInfo?
    var thumbnail: Data?
    var edits = Edits()
    /// The files joined into this one, in order. Empty for an ordinary file.
    fileprivate(set) var parts: [ConversionItem] = []
    @ObservationIgnored var task: Task<Void, Never>?

    init(url: URL, format: OutputFormat) {
        self.url = url
        self.format = format
    }

    /// Several files that become one.
    fileprivate init(joining parts: [ConversionItem], format: OutputFormat) {
        url = parts[0].url
        self.parts = parts
        self.format = format
        state = .ready
        partsChanged()
    }

    fileprivate func partsChanged() {
        info = MediaInfo(joining: clips)
        thumbnail = parts.first?.thumbnail
    }

    var isJoined: Bool { !parts.isEmpty }
    var name: String {
        isJoined ? "\(parts[0].url.lastPathComponent) + \(parts.count - 1) more" : url.lastPathComponent
    }

    /// What goes into the conversion.
    var clips: [Clip] {
        if isJoined { return parts.flatMap(\.clips) }
        return info.map { [Clip(url: url, info: $0, edits: edits)] } ?? []
    }

    /// Subtitles the picked format can't take along.
    var lostSubtitles: LostSubtitles? { FFmpegCommand.lostSubtitles(clips, in: format) }

    /// Whether there's anything in the Edit window for this file.
    var canEdit: Bool { info != nil && !isJoined && !EditView.Pane.available(for: self).isEmpty }

    var isActive: Bool {
        switch state {
        case .waiting, .converting: true
        default: false
        }
    }

    var isConverting: Bool { if case .converting = state { true } else { false } }
    var isFinished: Bool { if case .done = state { true } else { false } }

    var needsImageMagick: Bool {
        if case .failed(let message) = state { message == ConversionError.needsImageMagick.errorDescription } else { false }
    }

    /// Formats that make sense for this file.
    func accepts(_ format: OutputFormat) -> Bool {
        guard let info else { return true }
        // Joining always re-encodes, so there is nothing quick about it.
        if isJoined && format == .mp4Copy { return false }
        if format.isAudio { return !info.audio.isEmpty }
        return format.isImage ? info.image != nil : info.video != nil
    }
}

/// The list of files and the work being done on them.
@MainActor @Observable
final class ConversionQueue {
    private(set) var items: [ConversionItem] = []
    var tools = FFmpeg.locate()
    /// Only needed for images, so the app works without it.
    var imageTools = ImageMagick.locate()
    var settings: ConversionSettings { didSet { save(settings, "settings") } }

    /// The format picked at the bottom of the window. Picking one changes every file that can use it.
    var format: OutputFormat {
        didSet {
            save(format, "format")
            if format.isAudio { audioFormat = format }
            if format.isImage { imageFormat = format }
            for item in items where !item.isActive && item.accepts(format) {
                setFormat(format, for: item)
            }
        }
    }
    /// Used for files that can't be converted to the picked format.
    private var audioFormat: OutputFormat { didSet { save(audioFormat, "audioFormat") } }
    private var imageFormat: OutputFormat { didSet { save(imageFormat, "imageFormat") } }

    /// Called when the last conversion of a batch ends.
    @ObservationIgnored var onFinish: ((_ failures: Int) -> Void)?
    /// Called when work starts and stops, to keep the Mac awake in between.
    @ObservationIgnored var onBusyChange: ((Bool) -> Void)?
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private var reader: Task<Void, Never>?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        func load<T: Decodable>(_ key: String) -> T? {
            defaults.data(forKey: key).flatMap { try? JSONDecoder().decode(T.self, from: $0) }
        }
        settings = load("settings") ?? ConversionSettings()
        format = load("format") ?? .mp4
        audioFormat = load("audioFormat") ?? .mp3
        imageFormat = load("imageFormat") ?? .jpeg
        // Forget an output folder that has since been moved or deleted.
        if let folder = settings.outputFolder, !FileManager.default.fileExists(atPath: folder.path) {
            settings.outputFolder = nil
        }
    }

    private func save<T: Encodable>(_ value: T, _ key: String) {
        defaults.set(try? JSONEncoder().encode(value), forKey: key)
    }

    // MARK: State

    var isBusy: Bool { items.contains(where: \.isActive) }
    var convertible: [ConversionItem] {
        items.filter { if case .ready = $0.state { true } else { false } }
    }
    var hasFinished: Bool { items.contains(where: \.isFinished) }

    // MARK: Adding and removing

    func add(_ urls: [URL]) {
        let present = Set(items.flatMap { [$0] + $0.parts }.map(\.url.standardizedFileURL))
        var seen = present
        for url in urls.flatMap(Self.files) where seen.insert(url.standardizedFileURL).inserted {
            items.append(ConversionItem(url: url, format: format))
        }
        readNewItems()
    }

    /// Opens up folders, skipping hidden files.
    private nonisolated static func files(at url: URL) -> [URL] {
        guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { return [url] }
        let walker = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: [.isRegularFileKey], options: [.skipsHiddenFiles, .skipsPackageDescendants])
        let found = (walker?.allObjects as? [URL] ?? []).filter {
            let ext = $0.pathExtension.lowercased()
            return mediaExtensions.contains(ext) || ImageMagick.extensions.contains(ext)
        }
        return found.sorted { $0.path < $1.path }
    }

    /// Only used to pick files out of a folder. Files added directly are always tried.
    private nonisolated static let mediaExtensions: Set<String> = [
        "mp4", "m4v", "mov", "mkv", "webm", "avi", "wmv", "flv", "mpg", "mpeg", "ts", "mts", "m2ts", "3gp", "ogv", "vob", "mxf", "gif",
        "mp3", "m4a", "aac", "wav", "aif", "aiff", "flac", "ogg", "opus", "wma", "caf", "m4b", "ac3", "mka",
    ]

    /// Reads files one at a time, so dropping hundreds doesn't start hundreds of processes.
    private func readNewItems() {
        guard reader == nil, let tools else { return }
        reader = Task {
            while let item = items.first(where: { if case .reading = $0.state { true } else { false } }) {
                do {
                    let info = try await read(item.url, tools)
                    item.info = info
                    if !item.accepts(item.format) {
                        item.format = info.image != nil ? imageFormat : info.video != nil ? .mp4 : audioFormat
                    }
                    item.state = .ready
                    item.thumbnail = info.image == nil
                        ? await tools.thumbnail(for: item.url, info: info)
                        : await imageTools?.thumbnail(for: item.url)
                } catch {
                    item.state = .failed(error.localizedDescription)
                }
            }
            reader = nil
        }
    }

    private func read(_ url: URL, _ tools: FFmpeg) async throws -> MediaInfo {
        if !ImageMagick.extensions.contains(url.pathExtension.lowercased()) {
            do { return try await tools.probe(url) }
            catch ConversionError.imageFile { /* An image with an unusual name. */ }
        }
        guard let imageTools else { throw ConversionError.needsImageMagick }
        return try await imageTools.probe(url)
    }

    func remove(_ item: ConversionItem) {
        cancel(item)
        items.removeAll { $0.id == item.id }
    }

    func removeFinished() { items.removeAll(where: \.isFinished) }
    func removeAll() { cancelAll(); items.removeAll() }

    /// Looks for missing tools again, after the user has installed them.
    func findTools() {
        if tools == nil { tools = FFmpeg.locate() }
        if imageTools == nil {
            imageTools = ImageMagick.locate()
            // Images that were turned away for lack of it get another chance.
            if imageTools != nil { for item in items where item.needsImageMagick { item.state = .reading } }
        }
        readNewItems()
    }

    // MARK: Converting

    /// Changing the format of a finished or failed file makes it ready to go again.
    func setFormat(_ format: OutputFormat, for item: ConversionItem) {
        guard !item.isActive else { return }
        let changed = item.format != format
        item.format = format
        if changed, item.info != nil { item.state = .ready }
    }

    /// The item may also be one of the clips in a joined file.
    func setEdits(_ edits: Edits, for item: ConversionItem) {
        let owner = items.first { $0.parts.contains { $0 === item } } ?? item
        guard !owner.isActive, item.edits != edits else { return }
        item.edits = edits
        if owner.isJoined { owner.partsChanged() }
        if owner.info != nil { owner.state = .ready }
    }

    // MARK: Joining

    /// Videos can be joined with videos, and sound with sound. Joined files can be joined further.
    func canJoin(_ batch: [ConversionItem]) -> Bool {
        guard batch.count > 1 else { return false }
        let infos = batch.compactMap(\.info)
        return infos.count == batch.count && batch.allSatisfy { !$0.isActive }
            && infos.allSatisfy { $0.image == nil && $0.duration != nil && ($0.video == nil) == (infos[0].video == nil) }
    }

    /// Replaces the files with a single one that holds them all, in the order of the list.
    @discardableResult
    func join(_ batch: [ConversionItem]) -> ConversionItem? {
        guard canJoin(batch), let index = items.firstIndex(where: { $0.id == batch[0].id }) else { return nil }
        let joined = ConversionItem(joining: batch.flatMap { $0.isJoined ? $0.parts : [$0] }, format: format)
        if !joined.accepts(format) { joined.format = joined.info?.video != nil ? .mp4 : audioFormat }
        items[index] = joined
        let ids = Set(batch.map(\.id))
        items.removeAll { ids.contains($0.id) }
        return joined
    }

    /// Puts the files of a joined one back in the list.
    func separate(_ item: ConversionItem) {
        guard !item.isActive, item.isJoined, let index = items.firstIndex(where: { $0.id == item.id }) else { return }
        for part in item.parts { part.state = .ready }
        items.replaceSubrange(index...index, with: item.parts)
    }

    func moveParts(of item: ConversionItem, from source: IndexSet, to destination: Int) {
        guard !item.isActive else { return }
        item.parts.move(fromOffsets: source, toOffset: destination)
        item.partsChanged()
        item.state = .ready
    }

    func retry(_ item: ConversionItem) {
        guard !item.isActive else { return }
        if item.info == nil {
            item.state = .reading
            readNewItems()
        } else {
            start([item])
        }
    }

    func convertAll() { start(convertible) }

    /// Redoes the finished files, for example after changing the quality. Earlier results are kept.
    func convertAgain() { start(items.filter(\.isFinished)) }

    private func start(_ batch: [ConversionItem]) {
        guard !batch.isEmpty else { return }
        let wasBusy = isBusy
        for item in batch { item.state = .waiting }
        if !wasBusy { onBusyChange?(true) }
        startNext()
    }

    /// Video encoders use the whole machine, so videos go one at a time. Everything else goes four at a time.
    private func startNext() {
        guard let tools else { return }
        while let next = items.first(where: { if case .waiting = $0.state { true } else { false } }) {
            let running = items.filter(\.isConverting)
            let limit = !next.format.isVideo && running.allSatisfy { !$0.format.isVideo } ? 4 : 1
            guard running.count < limit, let info = next.info else { return }
            next.state = .converting(ConversionProgress())
            let settings = settings
            next.task = Task { await convert(next, info: info, tools: tools, settings: settings) }
        }
    }

    private func convert(_ item: ConversionItem, info: MediaInfo, tools: FFmpeg, settings: ConversionSettings) async {
        var cancelled = false
        do {
            let output: URL
            if info.image != nil {
                guard let imageTools else { throw ConversionError.needsImageMagick }
                output = try await imageTools.convert(item.url, info: info, edits: item.edits, to: item.format, settings: settings)
            } else {
                output = try await tools.convert(
                    item.clips, to: item.format, settings: settings
                ) { progress in
                    Task { @MainActor in
                        // A late report must not overwrite the final state.
                        if item.isConverting { item.state = .converting(progress) }
                    }
                }
            }
            let size = try? FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber
            item.state = .done(output, bytes: size?.int64Value ?? 0)
        } catch is CancellationError {
            item.state = .ready
            cancelled = true
        } catch {
            item.state = .failed(error.localizedDescription)
        }
        item.task = nil
        startNext()
        finishIfIdle(notify: !cancelled)
    }

    func cancel(_ item: ConversionItem) {
        if case .waiting = item.state {
            item.state = .ready
            finishIfIdle(notify: false)
        }
        item.task?.cancel()
    }

    func cancelAll() {
        for item in items { if case .waiting = item.state { item.state = .ready } }
        for item in items { item.task?.cancel() }
    }

    private func finishIfIdle(notify: Bool) {
        guard !isBusy else { return }
        onBusyChange?(false)
        let failures = items.filter { if case .failed = $0.state { true } else { false } }.count
        if notify, hasFinished || failures > 0 { onFinish?(failures) }
    }
}
