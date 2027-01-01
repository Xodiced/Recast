import Foundation

/// How to spend a file size on picture and sound.
struct SizeBudget: Equatable, Sendable {
    /// Bits per second.
    var videoBitrate: Int
    var audioBitrate: Int
    /// The largest short side that still looks decent at this bitrate. nil keeps the original size.
    var shortSide: Int?

    /// Throws if the file can't reasonably be made that small.
    init(megabytes: Double, info: MediaInfo, trim: Trim?, format: OutputFormat, maxShortSide: Int) throws {
        guard let video = info.video, let fullDuration = info.duration else {
            throw ConversionError.failed("The length of this file is unknown, so it can\u{2019}t be fitted to a size.")
        }
        let duration = trim?.length ?? fullDuration

        // Leave a little for the container.
        let total = (megabytes * 1_000_000 * 0.97 - 5_000) * 8 / duration

        audioBitrate = info.audio.isEmpty ? 0
            : total > 1_200_000 ? 128_000 : total > 500_000 ? 96_000 : total > 200_000 ? 64_000 : 32_000
        videoBitrate = Int(total) - audioBitrate
        guard videoBitrate >= 40_000 else {
            throw ConversionError.failed("\(MediaInfo.format(duration: duration)) of video is too long for \(Self.format(megabytes)). Trim it or allow a larger size.")
        }

        // Fewer pixels look better than too few bits for each. HEVC and VP9 get by with less.
        let bitsPerPixel = format == .mp4 || format == .mkv ? 0.05 : 0.033
        let affordable = Double(videoBitrate) / bitsPerPixel / min(max(video.frameRate, 10), 60)
        let short = Double(min(video.width, video.height))
        let long = Double(max(video.width, video.height))
        let current = maxShortSide > 0 ? min(short, Double(maxShortSide)) : short
        let sizes: [Double] = [2160, 1440, 1080, 720, 540, 480, 360, 240].filter { $0 < current }
        if current * current * long / short > affordable, let smallest = sizes.last {
            shortSide = Int(sizes.first { $0 * $0 * long / short <= affordable } ?? smallest)
        }
    }

    static func format(_ megabytes: Double) -> String { String(format: "%g MB", megabytes) }
}
