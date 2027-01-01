import Foundation

enum ConversionError: LocalizedError, Equatable {
    case unreadable, imageFile, needsImageMagick, noAudio, folderNotWritable(String), failed(String)

    var errorDescription: String? {
        switch self {
        case .unreadable: "This doesn’t look like a video, audio file or image."
        case .imageFile: "This kind of image isn’t supported."
        case .needsImageMagick: "Converting images needs ImageMagick."
        case .noAudio: "This file has no audio to extract."
        case .folderNotWritable(let name): "Can’t save to “\(name)”. Choose another folder under Save To."
        case .failed(let message): message
        }
    }
}

struct ConversionProgress: Sendable {
    /// 0...1, or nil while it can't be known.
    var fraction: Double?
    var secondsRemaining: Double?
}

/// Finds and runs the ffmpeg command-line tools.
struct FFmpeg: Sendable {
    var ffmpeg: URL
    var ffprobe: URL

    /// Apps opened from Finder don't get the shell's PATH, so look where MacPorts and Homebrew install.
    /// Homebrew's full version comes before its basic one, which can't convert HDR.
    static func locate() -> FFmpeg? {
        let folders = ["/opt/local/bin", "/opt/local/libexec/ffmpeg8/bin", "/opt/local/libexec/ffmpeg7/bin",
                       "/opt/homebrew/opt/ffmpeg-full/bin", "/opt/homebrew/bin",
                       "/usr/local/opt/ffmpeg-full/bin", "/usr/local/bin", NSHomeDirectory() + "/.local/bin"]
        // Take both tools from one folder, so their versions match.
        return folders.map { URL(fileURLWithPath: $0) }
            .map { FFmpeg(ffmpeg: $0.appendingPathComponent("ffmpeg"), ffprobe: $0.appendingPathComponent("ffprobe")) }
            .first { tools in
                [tools.ffmpeg, tools.ffprobe].allSatisfy { FileManager.default.isExecutableFile(atPath: $0.path) }
            }
    }

    func probe(_ url: URL) async throws -> MediaInfo {
        let result = try await Subprocess().run(ffprobe, [
            "-v", "error", "-print_format", "json", "-show_format", "-show_streams", url.path,
        ])
        guard result.status == 0 else { throw ConversionError.unreadable }
        return try MediaInfo(ffprobeJSON: result.output)
    }

    /// A small PNG: a frame from the video, or the cover art of an audio file.
    func thumbnail(for url: URL, info: MediaInfo) async -> Data? {
        if info.video != nil {
            return await frame(of: url, info: info, at: min((info.duration ?? 0) * 0.1, 60), width: 240)
        }
        guard let art = info.coverArt else { return nil }
        return await picture(["-i", url.path, "-map", "0:\(art.index)", "-vf", "scale=240:-2"])
    }

    /// A PNG of the frame at a point in a video.
    func frame(of url: URL, info: MediaInfo, at time: Double, width: Int) async -> Data? {
        guard let video = info.video else { return nil }
        return await picture(["-ss", String(format: "%.3f", max(time, 0)), "-i", url.path, "-map", "0:\(video.index)",
                              "-vf", "scale=\(width):-2"])
    }

    /// A PNG of an audio file's waveform, white on clear.
    func waveform(of url: URL, info: MediaInfo) async -> Data? {
        guard let audio = info.audio.first else { return nil }
        return await picture(["-i", url.path, "-filter_complex",
                              "[0:\(audio.index)]aformat=channel_layouts=mono,showwavespic=s=1200x120:colors=white"])
    }

    private func picture(_ arguments: [String]) async -> Data? {
        let result = try? await Subprocess().run(ffmpeg, ["-v", "error", "-nostdin"] + arguments
            + ["-frames:v", "1", "-c:v", "png", "-f", "image2pipe", "pipe:1"])
        guard let data = result?.output, !data.isEmpty else { return nil }
        return data
    }

    /// Where the black bars around a picture end, in fractions of it. nil if there are none.
    func findBlackBars(in url: URL, info: MediaInfo) async -> CGRect? {
        guard let video = info.video, video.width > 0, video.height > 0 else { return nil }
        var found: CGRect?
        // Dark scenes look like bars, so look in several places and keep the largest picture seen.
        for part in [0.1, 0.25, 0.4, 0.55, 0.7, 0.85] {
            let result = try? await Subprocess().run(ffmpeg, [
                "-hide_banner", "-nostdin", "-nostats", "-ss", String(format: "%.3f", (info.duration ?? 0) * part),
                "-i", url.path, "-map", "0:\(video.index)", "-frames:v", "12",
                "-vf", "cropdetect=round=2:skip=0:reset=0", "-f", "null", "/dev/null",
            ])
            guard !Task.isCancelled else { return nil }
            guard let last = result?.errors.components(separatedBy: " crop=").dropFirst().last else { continue }
            let n = last.prefix { $0.isNumber || $0 == ":" || $0 == "-" }.split(separator: ":").compactMap { Double($0) }
            // An all-black frame gives a size below zero.
            guard n.count == 4, n[0] > 0, n[1] > 0 else { continue }
            let rect = CGRect(x: n[2], y: n[3], width: n[0], height: n[1])
            found = found?.union(rect) ?? rect
        }
        let (width, height) = (Double(video.width), Double(video.height))
        guard let found, found.width < width - 4 || found.height < height - 4 else { return nil }
        return CGRect(x: found.minX / width, y: found.minY / height, width: found.width / width, height: found.height / height)
    }

    /// Converts a file, or joins several into one, and returns where it was saved.
    func convert(_ clips: [Clip], to format: OutputFormat, settings: ConversionSettings,
                 onProgress: @escaping @Sendable (ConversionProgress) -> Void) async throws -> URL {
        if format.isAudio && clips.allSatisfy(\.info.audio.isEmpty) { throw ConversionError.noAudio }
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("recast-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let clips = format.isAudio ? clips : try Self.prepareSubtitles(clips, in: folder)

        let first = clips[0].url
        let name = clips.count > 1 ? first.deletingPathExtension().lastPathComponent + " (Joined)" : nil
        return try await OutputFile.save(first, named: name, as: format, in: settings.outputFolder) { partial in
            var command = FFmpegCommand(clips: clips, output: partial, format: format,
                                        settings: settings, hardware: settings.useHardware)
            do {
                try await encode(&command, onProgress: onProgress)
            } catch let error as ConversionError where command.hardware && command.canUseHardware {
                // The hardware doesn't take every size or format. Software does.
                guard case .failed = error else { throw error }
                command.hardware = false
                onProgress(ConversionProgress())
                try await encode(&command, onProgress: onProgress)
            }
        }
    }

    /// Subtitle files ffmpeg can read, by extension.
    static let subtitleExtensions = ["srt", "ass", "ssa", "vtt"]

    /// Gives files used by filters plain names, and added subtitles the UTF-8 encoding ffmpeg insists on.
    private static func prepareSubtitles(_ clips: [Clip], in folder: URL) throws -> [Clip] {
        guard clips.contains(where: { $0.edits.subtitleFile != nil || $0.edits.burn != nil }) else { return clips }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return try clips.enumerated().map { i, clip in
            var clip = clip
            if case .track = clip.edits.burn {
                let link = folder.appendingPathComponent("clip\(i)")
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: clip.url)
                clip.link = link
            }
            if let file = clip.edits.subtitleFile {
                guard let data = try? Data(contentsOf: file) else {
                    throw ConversionError.failed("Can\u{2019}t read \u{201C}\(file.lastPathComponent)\u{201D}. Add the subtitles again.")
                }
                var text: NSString?
                if let utf8 = String(data: data, encoding: .utf8) {
                    text = utf8 as NSString
                } else {
                    _ = NSString.stringEncoding(for: data, encodingOptions: nil, convertedString: &text, usedLossyConversion: nil)
                }
                guard let text, text.length > 0 else {
                    throw ConversionError.failed("\u{201C}\(file.lastPathComponent)\u{201D} doesn\u{2019}t look like subtitles.")
                }
                let copy = folder.appendingPathComponent("subtitles\(i).\(file.pathExtension.lowercased())")
                try Data((text as String).utf8).write(to: copy)
                clip.subtitles = copy
            }
            return clip
        }
    }

    /// Runs the command once, or as often as it takes to get under the size limit.
    private func encode(_ command: inout FFmpegCommand,
                        onProgress: @escaping @Sendable (ConversionProgress) -> Void) async throws {
        let settings = command.settings
        guard settings.quality == .targetSize && command.format.usesTargetSize else {
            return try await run(command, onProgress: onProgress)
        }
        let limit = settings.targetMegabytes * 1_000_000
        let output = command.output

        // If it fits already, an ordinary conversion usually still does, at full size and quality.
        if command.clips.map(\.bytes).reduce(0, +) <= limit {
            try await run(command, onProgress: onProgress)
            if try OutputFile.size(of: output) <= limit { return }
        }

        command.budget = try SizeBudget(megabytes: settings.targetMegabytes, info: command.info, duration: command.duration,
                                        format: command.format, maxShortSide: settings.resolution.rawValue)
        defer { command.budget = nil; command.pass = nil }
        let logs = FileManager.default.temporaryDirectory.appendingPathComponent("recast-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: logs) }
        let log = logs.appendingPathComponent("pass")

        // Two passes land within a few percent, so a second attempt is rare and a third rarer.
        for _ in 1...3 {
            // The first pass does less work, so count it as a third of the way.
            command.pass = .analyze(log: log)
            try await run(command) { onProgress(ConversionProgress(fraction: $0.fraction.map { $0 / 3 })) }
            command.pass = .encode(log: log)
            try await run(command) {
                onProgress(ConversionProgress(fraction: $0.fraction.map { (1 + $0 * 2) / 3 },
                                              secondsRemaining: $0.secondsRemaining))
            }
            let size = try OutputFile.size(of: output)
            if size <= limit { return }
            command.budget!.videoBitrate = Int(Double(command.budget!.videoBitrate) * limit / size * 0.95)
        }
        throw ConversionError.failed("Couldn\u{2019}t get this under \(SizeBudget.format(settings.targetMegabytes)). Trim it or allow a larger size.")
    }

    private func run(_ command: FFmpegCommand,
                     onProgress: @escaping @Sendable (ConversionProgress) -> Void) async throws {
        let duration = command.duration
        var position = 0.0
        let result = try await Subprocess().run(ffmpeg, command.arguments) { line in
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2 else { return }
            if parts[0] == "out_time_us", let us = Double(parts[1]) { position = us / 1_000_000 }
            // "speed" is the last useful line of each report, e.g. "speed=12.3x".
            if parts[0] == "speed", let duration, position > 0 {
                let speed = Double(parts[1].dropLast()) ?? 0
                onProgress(ConversionProgress(
                    fraction: min(position / duration, 1),
                    secondsRemaining: speed > 0 ? max(duration - position, 0) / speed : nil))
            }
        }
        try Task.checkCancellation()
        guard result.status == 0 else {
            throw ConversionError.failed(Self.explain(result.errors))
        }
    }

    private static func explain(_ log: String) -> String {
        if log.contains("No such filter: 'zscale'") {
            return "This copy of ffmpeg can\u{2019}t convert HDR. Pick MP4 (HEVC) to keep HDR, or install ffmpeg-full if you use Homebrew."
        }
        if log.contains("No such filter: 'subtitles'") {
            return "This copy of ffmpeg can\u{2019}t burn in subtitles. Install ffmpeg-full if you use Homebrew."
        }
        if log.contains("No space left") { return "The disk is full." }
        let lines = log.split(separator: "\n").suffix(6).joined(separator: "\n")
        return lines.isEmpty ? "ffmpeg stopped unexpectedly." : lines
    }
}

/// Runs one command-line tool. Cancelling the surrounding task stops the process.
final class Subprocess: @unchecked Sendable {
    struct Result: Sendable {
        var status: Int32
        var output: Data
        var errors: String
    }

    private let lock = NSLock()
    private var process: Process?
    private var cancelled = false

    /// When `onLine` is given, output is handed over line by line instead of being collected.
    func run(_ tool: URL, _ arguments: [String], onLine: ((String) -> Void)? = nil) async throws -> Result {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.start(tool, arguments, onLine: onLine, continuation: continuation)
            }
        } onCancel: {
            self.lock.withLock {
                self.cancelled = true
                if let process = self.process, process.isRunning { process.terminate() }
            }
        }
    }

    private func start(_ tool: URL, _ arguments: [String], onLine: ((String) -> Void)?,
                       continuation: CheckedContinuation<Result, Error>) {
        let process = Process()
        let out = Pipe(), err = Pipe()
        process.executableURL = tool
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = out
        process.standardError = err

        let done = DispatchGroup()
        done.enter()
        process.terminationHandler = { _ in done.leave() }

        lock.lock()
        if cancelled {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        do {
            try process.run()
            self.process = process
            lock.unlock()
        } catch {
            lock.unlock()
            continuation.resume(throwing: error)
            return
        }

        // Both pipes have to be drained at once, or a chatty process blocks on a full one.
        let collected = Collected()
        DispatchQueue.global().async(group: done) {
            var pending = Data()
            while case let chunk = out.fileHandleForReading.availableData, !chunk.isEmpty {
                guard let onLine else { collected.output.append(chunk); continue }
                pending.append(chunk)
                while let end = pending.firstIndex(of: 10) {
                    onLine(String(decoding: pending[pending.startIndex..<end], as: UTF8.self))
                    pending = Data(pending[(end + 1)...])
                }
            }
        }
        DispatchQueue.global().async(group: done) {
            collected.errors = err.fileHandleForReading.readDataToEndOfFile()
        }
        done.notify(queue: .global()) {
            continuation.resume(returning: Result(
                status: process.terminationStatus, output: collected.output,
                errors: String(decoding: collected.errors, as: UTF8.self)))
        }
    }

    /// Each property is written by one reader and read only after both have finished.
    private final class Collected: @unchecked Sendable {
        var output = Data()
        var errors = Data()
    }
}
