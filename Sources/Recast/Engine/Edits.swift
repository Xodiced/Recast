import CoreGraphics
import Foundation

/// The part of a file to convert, in seconds.
struct Trim: Equatable, Sendable {
    var start: Double
    var end: Double
    var length: Double { end - start }
}

/// Everything done to one file besides changing its format.
struct Edits: Equatable, Sendable {
    enum Burn: Hashable, Sendable {
        /// The subtitle file that was added.
        case file
        /// A subtitle track the video already has, by its stream index.
        case track(Int)
    }

    /// nil converts the whole file.
    var trim: Trim?
    /// Quarter turns clockwise, 0 to 3.
    private(set) var turns = 0
    /// Mirrored left to right, after turning.
    private(set) var isFlipped = false
    /// The part of the picture to keep, in fractions of the turned and flipped picture. nil keeps it all.
    var crop: CGRect?
    /// Added as a track that can be turned on and off, unless it's burned in.
    var subtitleFile: URL?
    /// Subtitles drawn into the picture for good.
    var burn: Burn?
    /// How much louder to make the sound, in decibels.
    var boost = 0.0

    var turnsOrCrops: Bool { turns != 0 || isFlipped || crop != nil }
    var changesPicture: Bool { turnsOrCrops || burn != nil }
    /// The added file, when it becomes a track of its own.
    var subtitleTrack: URL? { burn == .file ? nil : subtitleFile }

    // MARK: Turning

    mutating func rotateRight() {
        // Turning a mirrored picture is the same as mirroring one that was turned the other way.
        turns = (turns + (isFlipped ? 3 : 1)) % 4
        crop = crop.map { CGRect(x: 1 - $0.maxY, y: $0.minX, width: $0.height, height: $0.width) }
    }

    mutating func rotateLeft() { for _ in 1...3 { rotateRight() } }

    mutating func flipHorizontally() {
        isFlipped.toggle()
        crop = crop.map { CGRect(x: 1 - $0.maxX, y: $0.minY, width: $0.width, height: $0.height) }
    }

    mutating func flipVertically() {
        rotateRight()
        rotateRight()
        flipHorizontally()
    }

    mutating func resetPicture() { (turns, isFlipped, crop) = (0, false, nil) }

    /// Sets the crop from a part of the original picture, before any turning.
    mutating func setCrop(ofOriginal rect: CGRect) {
        var fresh = Edits()
        fresh.crop = rect
        for _ in 0..<turns { fresh.rotateRight() }
        if isFlipped { fresh.flipHorizontally() }
        crop = fresh.crop
    }

    // MARK: Sizes

    /// The size after turning, before cropping.
    func turnedSize(_ width: Int, _ height: Int) -> (width: Int, height: Int) {
        turns % 2 == 0 ? (width, height) : (height, width)
    }

    /// The crop in pixels. Video needs even dimensions.
    func cropPixels(_ width: Int, _ height: Int, even: Bool) -> (width: Int, height: Int, x: Int, y: Int)? {
        guard let crop else { return nil }
        let full = turnedSize(width, height)
        func side(_ fraction: Double, of length: Int) -> Int {
            let step = even ? 2 : 1
            let size = Int((fraction * Double(length) / Double(step)).rounded()) * step
            return min(max(size, even ? 16 : 1), length / step * step)
        }
        let w = side(crop.width, of: full.width), h = side(crop.height, of: full.height)
        return (w, h, min(max(Int((crop.minX * Double(full.width)).rounded()), 0), full.width - w),
                min(max(Int((crop.minY * Double(full.height)).rounded()), 0), full.height - h))
    }

    /// The size after turning and cropping.
    func size(_ width: Int, _ height: Int, even: Bool) -> (width: Int, height: Int) {
        cropPixels(width, height, even: even).map { ($0.width, $0.height) } ?? turnedSize(width, height)
    }

    // MARK: Filters

    /// Turns and crops a picture of this size.
    func pictureFilters(_ width: Int, _ height: Int) -> [String] {
        var chain = [[], ["transpose=clock"], ["hflip", "vflip"], ["transpose=cclock"]][turns]
        if isFlipped { chain.append("hflip") }
        if let c = cropPixels(width, height, even: true) { chain.append("crop=\(c.width):\(c.height):\(c.x):\(c.y)") }
        return chain
    }

    /// The limiter turns down the peaks that would otherwise distort.
    var soundFilters: [String] {
        boost == 0 ? [] : ["volume=\(boost)dB", "alimiter=level=false:limit=0.95:latency=true"]
    }

    /// "Trimmed to 0:12.0, cropped". Empty if nothing was changed.
    var summary: String {
        var parts: [String] = []
        if let trim { parts.append("trimmed to \(TimeCode.string(trim.length))") }
        if turns != 0 { parts.append("rotated") }
        if isFlipped { parts.append("flipped") }
        if crop != nil { parts.append("cropped") }
        if burn != nil { parts.append("subtitles burned in") } else if subtitleFile != nil { parts.append("subtitles added") }
        if boost != 0 { parts.append(String(format: "+%g dB", boost)) }
        let text = parts.joined(separator: ", ")
        return text.prefix(1).uppercased() + text.dropFirst()
    }
}

/// One file going into a conversion. Joining takes several.
struct Clip: Sendable {
    var url: URL
    var info: MediaInfo
    var edits = Edits()
    /// Stand-ins with plain names for the file and its added subtitles, since ffmpeg's filters
    /// give quotes, commas and colons in a path a meaning of their own.
    var link: URL?
    var subtitles: URL?

    var duration: Double? { edits.trim?.length ?? info.duration }

    /// Roughly how much of the file is used.
    var bytes: Double {
        guard let trim = edits.trim, let whole = info.duration else { return Double(info.fileSize) }
        return Double(info.fileSize) * trim.length / whole
    }
}

extension MediaInfo {
    /// What comes out of joining clips, before any change of format.
    init(joining clips: [Clip]) {
        self.init(duration: clips.compactMap(\.duration).reduce(0, +), fileSize: clips.map { Int64($0.bytes) }.reduce(0, +))

        // The largest picture sets the size, so that no clip loses detail.
        let pictures = clips.compactMap { clip in clip.info.video.map { ($0, clip.edits) } }
        if pictures.count == clips.count, let first = pictures.first?.0 {
            let sizes = pictures.map { video, edits in
                edits.size(Int((Double(video.width) * video.pixelAspect).rounded()), video.height, even: true)
            }
            let largest = sizes.max { $0.width * $0.height < $1.width * $1.height }!
            var picture = Stream(index: 0, codec: "")
            picture.width = largest.width / 2 * 2
            picture.height = largest.height / 2 * 2
            picture.bitDepth = pictures.map(\.0.bitDepth).min()!
            picture.transfer = pictures.allSatisfy { $0.0.transfer == first.transfer } ? first.transfer : ""
            let rate = min(max(pictures.map(\.0.frameRate).max()!, 24), 60)
            let usual = [24000.0 / 1001, 24, 25, 30000.0 / 1001, 30, 50, 60000.0 / 1001, 60]
            let nearest = usual.min { abs($0 - rate) < abs($1 - rate) }!
            picture.frameRate = abs(nearest - rate) < rate * 0.01 ? nearest : rate
            video = picture
        }

        let tracks = clips.compactMap(\.info.audio.first)
        if !tracks.isEmpty {
            var sound = Stream(index: 0, codec: tracks.contains(where: \.isDeep) ? "pcm_s24le" : "pcm_s16le")
            sound.channels = tracks.allSatisfy { $0.channels >= 6 } ? 6 : 2
            sound.sampleRate = tracks.map(\.sampleRate).max()!
            audio = [sound]
        }
    }
}
