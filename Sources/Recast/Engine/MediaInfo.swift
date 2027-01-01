import Foundation

/// What the app needs to know about a file.
struct MediaInfo: Sendable {
    struct Stream: Sendable {
        var index: Int
        var codec: String
        var channels = 0
        var width = 0
        var height = 0
        var bitDepth = 8
        var frameRate = 30.0
        /// "smpte2084" (PQ) or "arib-std-b67" (HLG) for HDR video.
        var transfer = ""
        var isHDR: Bool { ["smpte2084", "arib-std-b67"].contains(transfer) }
        var isInterlaced = false
        var isCMYK = false
    }

    var duration: Double?
    var fileSize: Int64
    var video: Stream?
    var audio: [Stream] = []
    var subtitles: [Stream] = []
    var coverArt: Stream?
    /// Set for images, which have none of the above.
    var image: Stream?

    /// "1920×1080 · 3:24 · 48.2 MB"
    var summary: String {
        var parts: [String] = []
        if let picture = video ?? image { parts.append("\(picture.width)×\(picture.height)") }
        if let codec = (video ?? image ?? audio.first)?.codec { parts.append(Self.displayName(codec)) }
        if video?.isHDR == true { parts.append("HDR") }
        if let duration { parts.append(Self.format(duration: duration)) }
        parts.append(Self.format(bytes: fileSize))
        return parts.joined(separator: " · ")
    }

    static func displayName(_ codec: String) -> String {
        switch codec {
        case "h264": "H.264"
        case "mpeg2video": "MPEG-2"
        case "mpeg4": "MPEG-4"
        case let c where c.hasPrefix("pcm_"): "PCM"
        case "prores": "ProRes"
        case "vorbis": "Vorbis"
        case "opus": "Opus"
        case "webp": "WebP"
        default: codec.uppercased()
        }
    }

    static func format(duration: Double) -> String {
        let s = Int(duration.rounded())
        return s >= 3600
            ? String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
            : String(format: "%d:%02d", s / 60, s % 60)
    }

    static func format(bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }
}

extension MediaInfo {
    private struct Report: Decodable {
        struct Format: Decodable { var duration: String?; var size: String?; var format_name: String? }
        struct SideData: Decodable { var rotation: Double? }
        struct Stream: Decodable {
            var index: Int
            var codec_type: String?
            var codec_name: String?
            var channels: Int?
            var width: Int?
            var height: Int?
            var pix_fmt: String?
            var color_transfer: String?
            var field_order: String?
            var avg_frame_rate: String?
            var duration: String?
            var disposition: [String: Int]?
            var side_data_list: [SideData]?
        }
        var format: Format?
        var streams: [Stream]?
    }

    init(ffprobeJSON data: Data) throws {
        let report: Report
        do { report = try JSONDecoder().decode(Report.self, from: data) }
        catch { throw ConversionError.unreadable }

        let formatName = report.format?.format_name ?? ""
        if formatName.hasSuffix("_pipe") || formatName == "image2" {
            throw ConversionError.imageFile
        }
        let streams = report.streams ?? []
        fileSize = report.format?.size.flatMap { Int64($0) } ?? 0
        duration = (report.format?.duration ?? streams.compactMap(\.duration).first)
            .flatMap(Double.init).flatMap { $0 > 0 ? $0 : nil }

        for s in streams {
            guard let codec = s.codec_name else { continue }
            var stream = Stream(index: s.index, codec: codec)
            switch s.codec_type {
            case "video":
                let rotation = abs(Int(s.side_data_list?.compactMap(\.rotation).first ?? 0)) % 180
                stream.width = (rotation == 90 ? s.height : s.width) ?? 0
                stream.height = (rotation == 90 ? s.width : s.height) ?? 0
                let pix = s.pix_fmt ?? ""
                stream.bitDepth = ["p10", "10le", "10be", "12le", "12be", "16le"].contains { pix.contains($0) } ? 10 : 8
                stream.transfer = s.color_transfer ?? ""
                let rate = (s.avg_frame_rate ?? "").split(separator: "/").compactMap { Double($0) }
                if rate.count == 2, rate[0] > 0, rate[1] > 0 { stream.frameRate = rate[0] / rate[1] }
                stream.isInterlaced = ["tt", "bb", "tb", "bt"].contains(s.field_order ?? "")
                if s.disposition?["attached_pic"] == 1 {
                    if coverArt == nil { coverArt = stream }
                } else if video == nil {
                    video = stream
                }
            case "audio":
                stream.channels = s.channels ?? 2
                audio.append(stream)
            case "subtitle":
                subtitles.append(stream)
            default: break
            }
        }
        if video == nil && audio.isEmpty { throw ConversionError.unreadable }
    }
}
