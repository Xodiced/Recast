import Foundation

/// Everything the app can convert to. To add a format, add a case here and
/// teach `FFmpegCommand` (or `ImageMagick`, for images) how to encode it.
enum OutputFormat: String, CaseIterable, Codable, Identifiable, Sendable {
    case mp4, mp4HEVC, mp4Copy, mov, mkv, webm, gif
    case mp3, m4a, wav, flac
    case jpeg, png, webp, heic, avif, tiff

    var id: String { rawValue }

    static let video: [OutputFormat] = [.mp4, .mp4HEVC, .mp4Copy, .mov, .mkv, .webm, .gif]
    static let audio: [OutputFormat] = [.mp3, .m4a, .wav, .flac]

    static let image: [OutputFormat] = [.jpeg, .png, .webp, .heic, .avif, .tiff]

    var isAudio: Bool { Self.audio.contains(self) }
    var isImage: Bool { Self.image.contains(self) }
    var isVideo: Bool { Self.video.contains(self) }

    var name: String {
        switch self {
        case .mp4: "MP4"
        case .mp4HEVC: "MP4 (HEVC)"
        case .mp4Copy: "MP4 (Quick Copy)"
        case .mov: "MOV (ProRes)"
        case .mkv: "MKV"
        case .webm: "WebM"
        case .gif: "Animated GIF"
        case .mp3: "MP3"
        case .m4a: "M4A (AAC)"
        case .wav: "WAV"
        case .flac: "FLAC"
        case .jpeg: "JPEG"
        case .png: "PNG"
        case .webp: "WebP"
        case .heic: "HEIC"
        case .avif: "AVIF"
        case .tiff: "TIFF"
        }
    }

    var summary: String {
        switch self {
        case .mp4: "H.264. Plays on practically everything."
        case .mp4HEVC: "Smaller than H.264, and keeps HDR."
        case .mp4Copy: "Repackages without re-encoding if it can."
        case .mov: "Large, high-quality files for editing."
        case .mkv: "H.264. Leaves audio and subtitles as is."
        case .webm: "VP9 and Opus. Slow to encode."
        case .gif: "Silent loop. Best for short clips."
        case .mp3: "Plays on practically everything."
        case .m4a: "Better than MP3 at the same size."
        case .wav: "Uncompressed."
        case .flac: "Compressed without losing quality."
        case .jpeg: "Opens everywhere. No transparency."
        case .png: "Lossless. Best for screenshots and graphics."
        case .webp: "Smaller than JPEG, for the web."
        case .heic: "About half the size of JPEG, for Apple devices."
        case .avif: "Very small files. Slow to encode."
        case .tiff: "Large, lossless files for editing and print."
        }
    }

    var fileExtension: String {
        switch self {
        case .mp4, .mp4HEVC, .mp4Copy: "mp4"
        case .jpeg: "jpg"
        default: rawValue
        }
    }

    var usesQuality: Bool { ![.wav, .flac, .mp4Copy, .png, .tiff].contains(self) }
    /// Formats that can be squeezed under a file size.
    var usesTargetSize: Bool { [.mp4, .mp4HEVC, .mkv, .webm, .jpeg, .webp, .heic, .avif].contains(self) }
    var canKeepHDR: Bool { [.mp4HEVC, .mov].contains(self) }
    var usesResolution: Bool { !isAudio && ![.gif, .mp4Copy].contains(self) }
}

enum Quality: String, CaseIterable, Codable, Identifiable, Sendable {
    case small, balanced, high
    /// Whatever quality fits in `ConversionSettings.targetMegabytes`.
    /// Formats that can't aim for a size use `balanced` instead.
    case targetSize
    var id: String { rawValue }
    var name: String {
        switch self {
        case .small: "Smaller File"
        case .balanced: "Balanced"
        case .high: "High Quality"
        case .targetSize: "Fit a File Size"
        }
    }
}

/// A limit on the short side of the picture. Never scales up.
enum Resolution: Int, CaseIterable, Codable, Identifiable, Sendable {
    case original = 0, p2160 = 2160, p1080 = 1080, p720 = 720, p480 = 480
    var id: Int { rawValue }
    var name: String {
        switch self {
        case .original: "Original Size"
        case .p2160: "Up to 4K"
        default: "Up to \(rawValue)p"
        }
    }
}

struct ConversionSettings: Codable, Equatable, Sendable {
    var quality = Quality.balanced
    var resolution = Resolution.original
    var targetMegabytes = 10.0
    var useHardware = true
    /// Whether formats that can hold HDR keep it. Others always get SDR.
    var keepHDR = true
    /// Whether to leave out where and when a photo was taken, and with what.
    var removePhotoMetadata = false
    /// nil saves next to the original.
    var outputFolder: URL?
}

extension ConversionSettings {
    /// Settings saved by an older version lack the newer keys, which then keep their defaults.
    init(from decoder: Decoder) throws {
        self.init()
        let c = try decoder.container(keyedBy: CodingKeys.self)
        quality = try c.decodeIfPresent(Quality.self, forKey: .quality) ?? quality
        resolution = try c.decodeIfPresent(Resolution.self, forKey: .resolution) ?? resolution
        targetMegabytes = try c.decodeIfPresent(Double.self, forKey: .targetMegabytes) ?? targetMegabytes
        useHardware = try c.decodeIfPresent(Bool.self, forKey: .useHardware) ?? useHardware
        keepHDR = try c.decodeIfPresent(Bool.self, forKey: .keepHDR) ?? keepHDR
        removePhotoMetadata = try c.decodeIfPresent(Bool.self, forKey: .removePhotoMetadata) ?? removePhotoMetadata
        outputFolder = try c.decodeIfPresent(URL.self, forKey: .outputFolder)
    }
}

/// The part of a file to convert, in seconds.
struct Trim: Equatable, Sendable {
    var start: Double
    var end: Double
    var length: Double { end - start }
}
