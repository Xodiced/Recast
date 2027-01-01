import Foundation

/// Finds and runs ImageMagick, which handles the images.
struct ImageMagick: Sendable {
    private var converter: URL
    private var identifier: URL
    /// Version 7 has one tool for everything. Version 6 has one for each job.
    private var identifyArguments: [String]

    static func locate() -> ImageMagick? {
        // MacPorts keeps version 7 in a folder of its own, so it can sit beside version 6.
        let folders = ["/opt/local/lib/ImageMagick7/bin", "/opt/local/bin", "/opt/homebrew/bin", "/usr/local/bin",
                       NSHomeDirectory() + "/.local/bin"].map { URL(fileURLWithPath: $0) }
        return folders.lazy.compactMap(find).first
    }

    static func find(in folder: URL) -> ImageMagick? {
        func tool(_ name: String) -> URL? {
            let url = folder.appendingPathComponent(name)
            return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
        }
        if let magick = tool("magick") {
            return ImageMagick(converter: magick, identifier: magick, identifyArguments: ["identify"])
        }
        if let convert = tool("convert"), let identify = tool("identify") {
            return ImageMagick(converter: convert, identifier: identify, identifyArguments: [])
        }
        return nil
    }

    var path: String { converter.path }

    /// What to treat as an image. Animated GIFs count as video.
    static let extensions: Set<String> = [
        "jpg", "jpeg", "jpe", "jfif", "png", "webp", "heic", "heif", "avif", "tif", "tiff", "bmp", "psd", "jp2", "jxl", "tga",
        "dng", "cr2", "cr3", "nef", "arw", "raf", "orf", "rw2", "pef",
    ]

    // MARK: Reading

    func probe(_ url: URL) async throws -> MediaInfo {
        try await withSafePaths(url) { input, _ in
            let result = try await Subprocess().run(identifier, identifyArguments + [
                "-ping", "-format", "%m|%w|%h|%[orientation]|%[colorspace]|%C\n", input,
            ])
            let fields = String(decoding: result.output, as: UTF8.self)
                .split(separator: "\n").first?.components(separatedBy: "|") ?? []
            guard fields.count == 6, let width = Int(fields[1]), let height = Int(fields[2]) else {
                throw Self.missingFormat(result.errors, url.pathExtension, verb: "read") ?? ConversionError.unreadable
            }
            // ImageMagick scrambles the colors of this rare kind, without noticing.
            if fields[0] == "TIFF" && fields[4] == "YCbCr" && fields[5] != "JPEG" {
                throw ConversionError.failed("This kind of TIFF (YCbCr) isn\u{2019}t supported.")
            }
            // These are turned on their side by the camera's orientation tag.
            let isSideways = ["LeftTop", "RightTop", "RightBottom", "LeftBottom"].contains(fields[3])
            var image = MediaInfo.Stream(index: 0, codec: fields[0].lowercased())
            image.width = isSideways ? height : width
            image.height = isSideways ? width : height
            image.isCMYK = fields[4] == "CMYK"
            return MediaInfo(fileSize: Int64(try OutputFile.size(of: url)), image: image)
        }
    }

    /// A small PNG of the whole picture, the right way up.
    func thumbnail(for url: URL, size: Int = 240) async -> Data? {
        let data = try? await withSafePaths(url) { input, _ in
            try await Subprocess().run(converter, [input, "-auto-orient", "-thumbnail", "\(size)x\(size)>", "-depth", "8", "png:-"]).output
        }
        return data?.isEmpty == false ? data : nil
    }

    // MARK: Converting

    func convert(_ url: URL, info: MediaInfo, edits: Edits, to format: OutputFormat, settings: ConversionSettings) async throws -> URL {
        guard let image = info.image else { throw ConversionError.unreadable }
        return try await OutputFile.save(url, as: format, in: settings.outputFolder) { partial in
            try await withSafePaths(url, partial) { input, output in
                func write(quality: Int, scale: Double = 1) async throws -> Double {
                    let arguments = [input] + Self.adjustments(image, edits, format, settings, scale: scale)
                        + Self.encoding(format, quality: quality)
                        // Named outright, or it would quietly write another format when it can't do this one.
                        + ["\(format.rawValue):\(output)"]
                    let result = try await Subprocess().run(converter, arguments)
                    try Task.checkCancellation()
                    guard result.status == 0, FileManager.default.fileExists(atPath: partial.path) else {
                        throw Self.missingFormat(result.errors, format.name, verb: "write")
                            ?? ConversionError.failed(Self.explain(result.errors))
                    }
                    return try OutputFile.size(of: partial)
                }

                guard settings.quality == .targetSize && format.usesTargetSize else {
                    _ = try await write(quality: Self.quality(settings.quality, format))
                    return
                }
                try await fit(settings.targetMegabytes, highest: Self.quality(.high, format), write: write)
            }
        }
    }

    /// Finds the best quality that fits, and makes the picture smaller if even the lowest doesn't.
    private func fit(_ megabytes: Double, highest: Int, write: (Int, Double) async throws -> Double) async throws {
        let limit = megabytes * 1_000_000
        if try await write(highest, 1) <= limit { return }

        let lowest = 35
        var scale = 1.0
        for _ in 1...8 {
            let size = try await write(lowest, scale)
            if size > limit {
                // Size goes roughly with area. Aim a bit low, and never crawl.
                scale *= min(max((limit / size).squareRoot() * 0.95, 0.25), 0.9)
                continue
            }
            var (good, bad, last) = (lowest, highest, lowest)
            while bad - good > 3 {
                last = (good + bad) / 2
                if try await write(last, scale) <= limit { good = last } else { bad = last }
            }
            if last != good { _ = try await write(good, scale) }
            return
        }
        throw ConversionError.failed("Couldn\u{2019}t get this under \(SizeBudget.format(megabytes)). Allow a larger size.")
    }

    /// Everything done to the picture before it's written.
    private static func adjustments(_ image: MediaInfo.Stream, _ edits: Edits, _ format: OutputFormat,
                                    _ settings: ConversionSettings, scale: Double) -> [String] {
        // Turn the pixels themselves, since not every app honors the orientation tag.
        var args = ["-auto-orient"]
        if edits.turns != 0 { args += ["-rotate", "\(edits.turns * 90)"] }
        if edits.isFlipped { args += ["-flop"] }
        // Without +repage, the result would remember where in the larger picture it came from.
        if let c = edits.cropPixels(image.width, image.height, even: false) {
            args += ["+repage", "-crop", "\(c.width)x\(c.height)+\(c.x)+\(c.y)"]
        }
        if edits.turnsOrCrops { args += ["+repage"] }
        let size = edits.size(image.width, image.height, even: false)

        let limit = Double(settings.resolution.rawValue)
        let short = Double(min(size.width, size.height))
        let factor = (limit > 0 && short > limit ? limit / short : 1) * scale
        if factor < 1 {
            let width = max(Int((Double(size.width) * factor).rounded()), 1)
            let height = max(Int((Double(size.height) * factor).rounded()), 1)
            args += ["-resize", "\(width)x\(height)!"]
        }
        if image.isCMYK && format != .tiff {
            // Going through the profiles gives the right colors. Without them, the plain formula has to do.
            let sRGB = "/System/Library/ColorSync/Profiles/sRGB Profile.icc"
            if FileManager.default.fileExists(atPath: sRGB) { args += ["-profile", sRGB] }
            args += ["-colorspace", "sRGB"]
        }
        if format == .jpeg { args += ["-background", "white", "-alpha", "remove", "-alpha", "off"] }
        // Everything but the color profile, which the picture needs to look right.
        if settings.removePhotoMetadata { args += ["+profile", "!icc,!icm,*", "+set", "comment"] }
        return args
    }

    private static func encoding(_ format: OutputFormat, quality: Int) -> [String] {
        switch format {
        // For PNG the number means compression effort. It never loses quality.
        case .png: ["-quality", "95"]
        case .tiff: ["-compress", "LZW"]
        case .webp: ["-depth", "8", "-quality", "\(quality)", "-define", "webp:method=5"]
        default: ["-depth", "8", "-quality", "\(quality)"]
        }
    }

    /// The same number means different things to different formats.
    private static func quality(_ quality: Quality, _ format: OutputFormat) -> Int {
        let (small, balanced, high) = switch format {
        case .webp: (68, 80, 92)
        case .heic, .avif: (45, 60, 78)
        default: (72, 85, 94)
        }
        return switch quality {
        case .small: small
        case .balanced, .targetSize: balanced
        case .high: high
        }
    }

    // MARK: Running

    /// ImageMagick gives brackets, percent signs, colons and more in file names a meaning of their own.
    /// Going through links with plain names keeps it from misreading any of them.
    private func withSafePaths<T>(_ input: URL, _ output: URL? = nil,
                                  _ body: (_ input: String, _ output: String) async throws -> T) async throws -> T {
        let files = FileManager.default
        let folder = files.temporaryDirectory.appendingPathComponent("recast-\(UUID().uuidString)")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: folder) }

        let ext = input.pathExtension.lowercased()
        let link = folder.appendingPathComponent("input." + (Self.extensions.contains(ext) ? ext : "image"))
        try files.createSymbolicLink(at: link, withDestinationURL: input)
        var outputPath = ""
        if let output {
            let outputFolder = folder.appendingPathComponent("output")
            try files.createSymbolicLink(at: outputFolder, withDestinationURL: output.deletingLastPathComponent())
            outputPath = outputFolder.appendingPathComponent(output.lastPathComponent).path
        }
        // [0] is the whole picture in a layered file, and the first page or frame in others.
        return try await body(link.path + "[0]", outputPath)
    }

    private static func missingFormat(_ log: String, _ name: String, verb: String) -> ConversionError? {
        guard log.contains("no decode delegate") || log.contains("no encode delegate")
            || log.contains("Unsupported codec") || log.contains("encoding plugin") else { return nil }
        return .failed("This copy of ImageMagick can\u{2019}t \(verb) \(name.uppercased()) files.")
    }

    private static func explain(_ log: String) -> String {
        if log.contains("No space left") { return "The disk is full." }
        // "convert: message `/long/path' @ error/file.c/Function/123." Only the message is of any use.
        let message = log.split(separator: "\n").first.map(String.init) ?? ""
        let text = message.components(separatedBy: ": ").dropFirst().joined(separator: ": ")
            .components(separatedBy: " `").first ?? ""
        return text.isEmpty ? "ImageMagick stopped unexpectedly." : "ImageMagick: \(text)"
    }
}
