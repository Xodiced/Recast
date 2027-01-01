import Foundation

/// Builds the ffmpeg arguments for one conversion.
struct FFmpegCommand {
    /// The files going in. More than one are joined, in this order.
    let clips: [Clip]
    /// What the encoders are given: the file itself with its picture turned and cropped, or all clips joined.
    let info: MediaInfo
    var output: URL
    var format: OutputFormat
    var settings: ConversionSettings
    /// Whether to use Apple's hardware encoders (VideoToolbox).
    var hardware: Bool
    /// Set when aiming for a file size.
    var budget: SizeBudget?
    /// Aiming for a size takes two passes over the video. nil encodes in one.
    var pass: Pass?

    enum Pass { case analyze(log: URL), encode(log: URL) }

    init(clips: [Clip], output: URL, format: OutputFormat, settings: ConversionSettings, hardware: Bool) {
        self.clips = clips
        self.output = output
        self.format = format
        self.settings = settings
        self.hardware = hardware
        if clips.count > 1 {
            info = MediaInfo(joining: clips)
        } else {
            var info = clips[0].info
            if let video = info.video {
                let size = clips[0].edits.size(video.width, video.height, even: true)
                info.video?.width = size.width
                info.video?.height = size.height
            }
            self.info = info
        }
    }

    /// The length of the result, if known.
    var duration: Double? { joins ? info.duration : clips[0].duration }
    private var joins: Bool { clips.count > 1 }
    private var edits: Edits { clips[0].edits }

    /// True when the hardware is used at all for this conversion,
    /// and so when a failure is worth retrying in software.
    var canUseHardware: Bool {
        !format.isAudio && !(format == .mp4Copy && canCopyVideoToMP4)
    }

    /// Aiming for a size uses the software encoders, which are much better at low bitrates.
    private var hardwareEncoding: Bool { hardware && budget == nil }

    var arguments: [String] {
        var args = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-nostats", "-progress", "pipe:1"]
        for clip in clips {
            // ffmpeg decodes in software by itself if the hardware doesn't know the codec.
            if hardware && canUseHardware { args += ["-hwaccel", "videotoolbox"] }
            args += Self.range(clip) + ["-i", clip.url.path]
        }
        if case .analyze = pass { return args + analysisArguments }
        if let file = addedSubtitles { args += Self.range(clips[0]) + ["-i", file.path] }
        return args + (format.isAudio ? audioFileArguments : videoFileArguments) + [output.path]
    }

    private static func range(_ clip: Clip) -> [String] {
        guard let trim = clip.edits.trim else { return [] }
        return ["-ss", String(format: "%.3f", trim.start), "-t", String(format: "%.3f", trim.length)]
    }

    // MARK: Video

    private var videoFileArguments: [String] {
        guard let video = info.video else { return [] }
        if format == .gif { return picture(video) + ["-loop", "0"] }

        var args = format == .mp4Copy && canCopyVideoToMP4
            ? ["-map", "0:\(video.index)"]
            : picture(video, withSound: joins && !audioTracks.isEmpty)
        for track in audioTracks { args += ["-map", joins ? "[sound]" : "0:\(track.index)"] }

        switch format {
        case .mp4: args += h264 + aacTracks
        case .mp4HEVC: args += hevc(video) + aacTracks
        case .mp4Copy:
            if canCopyVideoToMP4 {
                args += ["-c:v", "copy"]
                if video.codec == "hevc" { args += ["-tag:v", "hvc1"] }
            } else {
                args += h264
            }
            args += aacTracks
        // Without copypriorss, a trimmed file keeps sound from before the picture starts.
        case .mkv: args += h264 + (budget == nil && !filtersSound ? ["-c:a", "copy", "-copypriorss:a", "0"] : aacTracks)
        case .mov:
            args += hardwareEncoding
                ? ["-c:v", "prores_videotoolbox", "-profile:v", pick("1", "2", "3"), "-pix_fmt", "p210le"]
                : ["-c:v", "prores_ks", "-profile:v", pick("1", "2", "3"),
                   "-pix_fmt", "yuv422p10le", "-vendor", "apl0"]
            args += ["-c:a", "pcm_s24le"]
        case .webm:
            args += vp9 + ["-c:a", "libopus"] + audioBitrates(perStereo: pick(96, 128, 192))
        default: break
        }

        args += soundFilterArguments + frameTiming + subtitleArguments
        if ["mp4", "mov"].contains(format.fileExtension) { args += ["-movflags", "+faststart"] }
        return args
    }

    /// The first pass only looks at the picture, and writes nothing but its log.
    private var analysisArguments: [String] {
        guard let video = info.video else { return [] }
        let encoder = switch format {
        case .mp4HEVC: hevc(video)
        case .webm: vp9
        default: h264
        }
        // Sound helps decide where one joined clip ends and the next begins, so it has to take part.
        let withSound = joins && !audioTracks.isEmpty
        return picture(video, withSound: withSound) + (withSound ? ["-map", "[sound]", "-c:a", "pcm_s16le"] : ["-an"])
            + encoder + frameTiming + ["-sn", "-f", "null", "/dev/null"]
    }

    /// Both passes have to see exactly the same frames. Left alone, ffmpeg times them
    /// differently depending on the kind of file being written, and the second pass fails.
    private var frameTiming: [String] { pass == nil ? [] : ["-fps_mode", "vfr"] }

    /// A size limit leaves room for one audio track.
    private var audioTracks: [MediaInfo.Stream] {
        budget == nil ? info.audio : Array(info.audio.prefix(1))
    }

    private var canCopyVideoToMP4: Bool {
        !joins && !edits.changesPicture && ["h264", "hevc", "av1"].contains(info.video?.codec ?? "")
    }

    private var h264: [String] {
        (hardwareEncoding
            ? ["-c:v", "h264_videotoolbox", "-q:v", pick("45", "60", "72")]
            : ["-c:v", "libx264", "-preset", "medium"] + rate(crf: pick("28", "22", "18")) + passFlags)
            + ["-pix_fmt", "yuv420p"]
    }

    private var vp9: [String] {
        ["-c:v", "libvpx-vp9"]
            + (budget == nil ? ["-crf", pick("37", "31", "25"), "-b:v", "0"] : rate(crf: "") + passFlags)
            + ["-row-mt", "1", "-deadline", "good", "-cpu-used", "4", "-pix_fmt", "yuv420p"]
    }

    private func rate(crf: String) -> [String] {
        budget.map { ["-b:v", "\($0.videoBitrate)"] } ?? ["-crf", crf]
    }

    private var passFlags: [String] {
        switch pass {
        case .analyze(let log): ["-pass", "1", "-passlogfile", log.path]
        case .encode(let log): ["-pass", "2", "-passlogfile", log.path]
        case nil: []
        }
    }

    /// x265 takes its passes through its own options.
    private var x265Options: String {
        switch pass {
        case .analyze(let log): "log-level=error:pass=1:stats=\(log.path)"
        case .encode(let log): "log-level=error:pass=2:stats=\(log.path)"
        case nil: "log-level=error"
        }
    }

    private func hevc(_ video: MediaInfo.Stream) -> [String] {
        let tenBit = video.bitDepth > 8 && !convertsToSDR(video)
        // hvc1 is the tag QuickTime and Finder need to play HEVC.
        return ["-tag:v", "hvc1"] + (hardwareEncoding
            ? ["-c:v", "hevc_videotoolbox", "-q:v", pick("42", "56", "68"),
               "-profile:v", tenBit ? "main10" : "main",
               "-pix_fmt", tenBit ? "p010le" : "yuv420p"]
            : ["-c:v", "libx265", "-preset", "medium"] + rate(crf: pick("29", "24", "20")) + [
               "-x265-params", x265Options,
               "-pix_fmt", tenBit ? "yuv420p10le" : "yuv420p"])
    }

    // MARK: Picture

    /// Picks the picture and everything done to it on the way to the encoder.
    private func picture(_ video: MediaInfo.Stream, withSound: Bool = false) -> [String] {
        let size = outputSize(video)
        let gif = "split[a][b];[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=4[picture]"
        if joins {
            let graph = joinGraph(size, withSound: withSound)
            return ["-filter_complex", format == .gif ? graph.replacingOccurrences(of: "[picture]", with: ",\(gif)") : graph,
                    "-map", "[picture]"]
        }

        let clip = clips[0]
        guard let source = clip.info.video else { return [] }
        var chain = prepare(source, clip.edits)
        // Scaling changes nothing but the size here. Odd sizes lose a row or column, which most encoders require.
        if size != (video.width, video.height) {
            let isSmaller = size.width < video.width - 1 || size.height < video.height - 1
            chain.append(isSmaller ? "scale=\(size.width):\(size.height)\(format == .gif ? ":flags=lanczos" : "")"
                                   : "crop=\(size.width):\(size.height):0:0")
        }
        // Color comes after scaling, when there are fewer pixels to convert.
        chain += toneMapping(source)

        let input = "[0:\(source.index)]"
        if let subtitles = pictureSubtitles(clip, 0, size) {
            let graph = "\(input)\(chain.isEmpty ? "null" : chain.joined(separator: ","))[under];\(subtitles)[over];"
                + "[under][over]\(Self.overlay)"
            return ["-filter_complex", graph + (format == .gif ? ",\(gif)" : "[picture]"), "-map", "[picture]"]
        }
        chain += textSubtitles(clip, size)
        if format == .gif {
            return ["-filter_complex", input + (chain + [gif]).joined(separator: ","), "-map", "[picture]"]
        }
        return ["-map", "0:\(source.index)"] + (chain.isEmpty ? [] : ["-vf", chain.joined(separator: ",")])
    }

    /// Brings all clips to the same size, frame rate, color and kind of sound, then puts them one after another.
    private func joinGraph(_ size: (width: Int, height: Int)?, withSound: Bool) -> String {
        var parts: [String] = []
        var order = ""
        for (i, clip) in clips.enumerated() {
            if let size, let source = clip.info.video {
                var chain = prepare(source, clip.edits) + toneMapping(source)
                // Make the pixels square, fit the picture inside the frame, and fill the rest with black.
                chain += ["scale=trunc(iw*sar/2)*2:ih", "setsar=1", fit(source, size),
                          "pad=\(size.width):\(size.height):(ow-iw)/2:(oh-ih)/2", "setsar=1", "format=\(joinedPixels)"]
                let tags = keepsHDR
                    ? "setparams=range=tv:color_primaries=bt2020:color_trc=\(source.transfer):colorspace=bt2020nc"
                    : "setparams=range=tv:color_primaries=bt709:color_trc=bt709:colorspace=bt709"
                chain.append(tags)
                let input = "[\(i):\(source.index)]"
                if let subtitles = pictureSubtitles(clip, i, size) {
                    parts.append("\(input)\(chain.joined(separator: ","))[under\(i)]")
                    parts.append("\(subtitles)[over\(i)]")
                    parts.append("[under\(i)][over\(i)]\(Self.overlay),format=\(joinedPixels),\(tags)[v\(i)]")
                } else {
                    chain += textSubtitles(clip, size)
                    parts.append("\(input)\(chain.joined(separator: ",")),format=\(joinedPixels)[v\(i)]")
                }
                order += "[v\(i)]"
            }
            if withSound, let joined = info.audio.first {
                let layout = joined.channels > 2 ? "5.1" : "stereo"
                let shape = "aformat=sample_fmts=fltp:sample_rates=\(joined.sampleRate):channel_layouts=\(layout)"
                if let track = clip.info.audio.first {
                    // Silence fills in where the sound starts late or has gaps, so it stays with the picture.
                    let chain = ["aresample=async=1:first_pts=0"] + clip.edits.soundFilters + [shape]
                    parts.append("[\(i):\(track.index)]\(chain.joined(separator: ","))[a\(i)]")
                } else {
                    parts.append("anullsrc=sample_rate=\(joined.sampleRate):channel_layout=\(layout),"
                        + "atrim=duration=\(String(format: "%.3f", clip.duration ?? 0)),\(shape)[a\(i)]")
                }
                order += "[a\(i)]"
            }
        }
        parts.append("\(order)concat=n=\(clips.count):v=\(size == nil ? 0 : 1):a=\(withSound ? 1 : 0)"
            + (size == nil ? "" : "[joined]") + (withSound ? "[sound]" : ""))
        if size != nil, let video = info.video {
            parts.append("[joined]fps=\(format == .gif ? "\(gifRate)" : String(format: "%.6f", video.frameRate))[picture]")
        }
        return parts.joined(separator: ";")
    }

    /// Clips can disagree about the formula behind their colors. Those that don't say go by their size.
    private func fit(_ source: MediaInfo.Stream, _ size: (width: Int, height: Int)) -> String {
        let scale = "scale=\(size.width):\(size.height):force_original_aspect_ratio=decrease:force_divisible_by=2"
        if keepsHDR { return scale }
        let guess = source.matrix.isEmpty && !source.isHDR
            ? ":in_color_matrix=\(min(source.width, source.height) >= 720 ? "bt709" : "bt601")" : ""
        return scale + guess + ":out_color_matrix=bt709:out_range=tv"
    }

    private var joinedPixels: String {
        if format == .mov { return "yuv422p10le" }
        return format == .mp4HEVC && (info.video?.bitDepth ?? 8) > 8 && (keepsHDR || info.video?.isHDR == false)
            ? "yuv420p10le" : "yuv420p"
    }

    /// Deinterlaces, turns and crops.
    private func prepare(_ source: MediaInfo.Stream, _ edits: Edits) -> [String] {
        (source.isInterlaced ? ["bwdif=mode=send_frame"] : [])
            + (format == .gif && !joins ? ["fps=\(gifRate)"] : [])
            + edits.pictureFilters(source.width, source.height)
    }

    private var gifRate: Int { pick(10, 15, 20) }

    /// Limits the short side, or the width of a GIF, and keeps dimensions even.
    private func outputSize(_ video: MediaInfo.Stream) -> (width: Int, height: Int) {
        func even(_ value: Double) -> Int { max(Int((value / 2).rounded()) * 2, 2) }
        let (width, height) = (Double(video.width), Double(video.height))
        if format == .gif, video.width > pick(400, 560, 800) {
            let limit = pick(400, 560, 800)
            return (limit, even(height * Double(limit) / width))
        }
        let limits = [settings.resolution.rawValue, budget?.shortSide ?? 0].filter { $0 > 0 }
        if format.usesResolution, let limit = limits.min(), min(video.width, video.height) > limit {
            return video.width >= video.height
                ? (even(width * Double(limit) / height), limit) : (limit, even(height * Double(limit) / width))
        }
        return (video.width / 2 * 2, video.height / 2 * 2)
    }

    private var keepsHDR: Bool { info.video?.isHDR == true && format.canKeepHDR && settings.keepHDR }

    private func convertsToSDR(_ video: MediaInfo.Stream) -> Bool { video.isHDR && !keepsHDR }

    /// Brings HDR down to ordinary BT.709 video. Highlights roll off instead of clipping:
    /// HDR white (203 nits) ends up at 84% and mid-gray at 42%.
    private func toneMapping(_ video: MediaInfo.Stream) -> [String] {
        guard convertsToSDR(video) else { return [] }
        return [
            // Files often leave out some of the color tags, and zscale refuses to guess.
            "setparams=color_primaries=bt2020:color_trc=\(video.transfer):colorspace=bt2020nc",
            "zscale=t=linear:npl=203", "format=gbrpf32le", "zscale=p=bt709",
            "tonemap=mobius:desat=0", "zscale=t=bt709:m=bt709:r=tv",
            format == .mov ? "format=yuv422p10le" : "format=yuv420p",
        ]
    }

    // MARK: Subtitles

    /// White at full strength is blinding in HDR, where it means the brightest the screen can go.
    /// This is where ordinary white sits instead.
    private func whiteLevel(_ clip: Clip) -> Double? {
        keepsHDR ? (clip.info.video?.transfer == "smpte2084" ? 0.58 : 0.75) : nil
    }

    /// Draws the chosen text subtitles into the picture.
    private func textSubtitles(_ clip: Clip, _ size: (width: Int, height: Int)) -> [String] {
        let file: URL, order: Int, isStyled: Bool
        switch clip.edits.burn {
        case .file:
            guard let url = clip.subtitles else { return [] }
            (file, order, isStyled) = (url, 0, ["ass", "ssa"].contains(url.pathExtension))
        case .track(let index):
            guard let link = clip.link, let n = clip.info.subtitles.firstIndex(where: { $0.index == index }) else { return [] }
            (file, order, isStyled) = (link, n, ["ass", "ssa"].contains(clip.info.subtitles[n].codec))
        case nil: return []
        }
        var style: [String] = []
        if let level = whiteLevel(clip) {
            let gray = String(format: "%02X", Int(level * 255))
            style.append("PrimaryColour=&H00\(gray)\(gray)\(gray)")
        }
        // Text is sized by the height of the picture, which makes it huge in an upright video.
        if !isStyled, size.width < size.height {
            style.append("FontSize=\(max(20 * size.width / size.height, 6))")
        }
        let filter = "subtitles=filename='\(file.path)':stream_index=\(order)"
            + (style.isEmpty ? "" : ":force_style='\(style.joined(separator: ","))'")
        // A trimmed video starts at zero, but its subtitles still go by the original times.
        guard let start = clip.edits.trim?.start, start > 0 else { return [filter] }
        let shift = String(format: "%.3f", start)
        return ["setpts=PTS+\(shift)/TB", filter, "setpts=PTS-\(shift)/TB"]
    }

    /// The chosen picture-based subtitles, made as wide as the video. nil if there are none.
    private func pictureSubtitles(_ clip: Clip, _ input: Int, _ size: (width: Int, height: Int)) -> String? {
        guard case .track(let index) = clip.edits.burn,
              clip.info.subtitles.contains(where: { $0.index == index && $0.isPictureSubtitle }) else { return nil }
        let dim = whiteLevel(clip).map { ",colorchannelmixer=rr=\($0):gg=\($0):bb=\($0)" } ?? ""
        return "[\(input):\(index)]scale=\(size.width):-2\(dim)"
    }

    /// Lined up at the bottom, so that subtitles that sat in a cropped-off black bar move into the picture.
    private static let overlay = "overlay=x=(W-w)/2:y=H-h:eof_action=pass"

    /// The codec that carries these subtitles over to a format, or nil if it can't hold them.
    private static func subtitleCodec(_ codec: String, in format: OutputFormat) -> String? {
        let text = ["subrip", "ass", "ssa", "webvtt", "mov_text", "text"]
        let bitmap = ["hdmv_pgs_subtitle", "dvd_subtitle", "dvb_subtitle"]
        return switch format {
        case .mp4, .mp4HEVC, .mp4Copy, .mov: text.contains(codec) ? "mov_text" : nil
        case .webm: text.contains(codec) ? "webvtt" : nil
        case .mkv: codec == "mov_text" ? "srt" : (text + bitmap).contains(codec) ? "copy" : nil
        default: nil
        }
    }

    /// The added subtitle file, if it becomes a track in this format.
    private var addedSubtitles: URL? {
        guard !joins, edits.subtitleTrack != nil, let file = clips[0].subtitles,
              Self.subtitleCodec("subrip", in: format) != nil else { return nil }
        return file
    }

    /// Carries over the tracks the format can hold. One that's burned in would only show twice.
    private var subtitleArguments: [String] {
        var args: [String] = []
        var n = 0
        if let file = addedSubtitles {
            let codec = format == .mkv ? (file.pathExtension == "srt" ? "srt" : "copy") : Self.subtitleCodec("subrip", in: format)!
            args += ["-map", "1:0", "-c:s:0", codec]
            n = 1
        }
        for s in info.subtitles where edits.burn != .track(s.index) {
            guard let codec = Self.subtitleCodec(s.codec, in: format) else { continue }
            args += ["-map", "0:\(s.index)", "-c:s:\(n)", codec]
            n += 1
        }
        if n > 0, let trim = edits.trim { args += ["-bsf:s", Self.trimmedSubtitles(trim.length)] }
        return args
    }

    /// Left alone, subtitles from before the start of a trimmed file push everything else back to make room.
    /// This drops those that are over by then, and shortens the ones that are cut through. Blu-ray subtitles
    /// have no duration and stay until the next one, so they all move to the start, where the last one shows.
    private static func trimmedSubtitles(_ length: Double) -> String {
        let end = String(format: "%.3f", length)
        return "noise=drop='gt(d,0)*lte(pts+d,0)+gte(pts*tb,\(end))',"
            + "setts=pts='max(PTS,0)':dts='max(PTS,0)'"
            + ":duration='if(gt(DURATION,0),min(DURATION+min(PTS,0),\(end)/TB-max(PTS,0)),DURATION)'"
    }

    /// Subtitles that would be missing from the result.
    static func lostSubtitles(_ clips: [Clip], in format: OutputFormat) -> LostSubtitles? {
        guard format.isVideo else { return nil }
        let tracks = clips.flatMap { clip in clip.info.subtitles.filter { clip.edits.burn != .track($0.index) } }
        let added = clips.filter { $0.edits.subtitleTrack != nil }.count
        if clips.count > 1 {
            let count = tracks.count + added
            return count == 0 || format == .gif ? nil : LostSubtitles(count: count, reason: .joining)
        }
        // Nobody expects a GIF to have tracks, unless they just added one.
        if format == .gif { return added == 0 ? nil : LostSubtitles(count: added, reason: .format) }
        let lost = tracks.filter { subtitleCodec($0.codec, in: format) == nil }
        guard !lost.isEmpty else { return nil }
        return LostSubtitles(count: lost.count, reason: lost.allSatisfy(\.isPictureSubtitle) ? .pictureBased : .format,
                             fitInMKV: lost.allSatisfy { subtitleCodec($0.codec, in: .mkv) != nil })
    }

    // MARK: Audio

    /// Whether the sound passes through filters, and so can't be copied as it is.
    private var filtersSound: Bool { joins || edits.boost != 0 }

    /// Joined sound has been through its filters already.
    private var soundFilterArguments: [String] {
        guard !joins, !info.audio.isEmpty else { return [] }
        // Opus rejects some surround layouts ("5.1(side)") unless they are normalised.
        let chain = edits.soundFilters + (format == .webm ? ["aformat=channel_layouts=7.1|5.1|stereo|mono"] : [])
        return chain.isEmpty ? [] : ["-af", chain.joined(separator: ",")]
    }

    /// AAC for each track, copying the ones that are AAC already.
    /// Trimmed files are re-encoded so that sound and picture start together.
    private var aacTracks: [String] {
        if let budget {
            return audioTracks.isEmpty ? [] : ["-c:a", "aac", "-ac", "2", "-b:a", "\(budget.audioBitrate)"]
        }
        return info.audio.enumerated().flatMap { n, track in
            track.codec == "aac" && !filtersSound && (edits.trim == nil || (format == .mp4Copy && canCopyVideoToMP4))
                ? ["-c:a:\(n)", "copy"]
                : ["-c:a:\(n)", "aac", "-b:a:\(n)", bitrate(track, perStereo: pick(128, 192, 256))]
        }
    }

    private func audioBitrates(perStereo kbps: Int) -> [String] {
        if let budget {
            return audioTracks.isEmpty ? [] : ["-ac", "2", "-b:a", "\(budget.audioBitrate)"]
        }
        return info.audio.enumerated().flatMap { n, track in ["-b:a:\(n)", bitrate(track, perStereo: kbps)] }
    }

    private func bitrate(_ track: MediaInfo.Stream, perStereo kbps: Int) -> String {
        "\(track.channels > 2 ? kbps * 2 : kbps)k"
    }

    private var audioFileArguments: [String] {
        guard let track = info.audio.first else { return [] }
        var args: [String] = []
        if joins {
            args += ["-filter_complex", joinGraph(nil, withSound: true), "-map", "[sound]"]
        } else {
            let art = format == .wav ? nil : info.coverArt.flatMap { ["mjpeg", "png"].contains($0.codec) ? $0 : nil }
            // Trimming would cut the picture away with the start of the file, so take it from an untrimmed copy.
            if art != nil, edits.trim != nil { args += ["-i", clips[0].url.path] }
            args += ["-map", "0:\(track.index)"]
            if let art {
                args += ["-map", "\(edits.trim == nil ? 0 : 1):\(art.index)", "-c:v", "copy",
                         "-disposition:v:0", "attached_pic"]
            }
            args += soundFilterArguments
        }
        switch format {
        case .mp3:
            args += ["-c:a", "libmp3lame", "-q:a", pick("5", "2", "0"), "-id3v2_version", "3"]
        case .m4a:
            args += track.codec == "aac" && edits.trim == nil && !filtersSound
                ? ["-c:a", "copy"]
                : ["-c:a", "aac", "-b:a", bitrate(track, perStereo: pick(128, 192, 256))]
            args += ["-movflags", "+faststart"]
        case .wav:
            args += ["-c:a", track.isDeep ? "pcm_s24le" : "pcm_s16le", "-rf64", "auto"]
        case .flac:
            args += ["-c:a", "flac"]
            // Filters work in more detail than the original had, which would only make the file larger.
            if filtersSound { args += ["-sample_fmt", track.isDeep ? "s32" : "s16"] }
        default: break
        }
        return args
    }

    private func pick<T>(_ small: T, _ balanced: T, _ high: T) -> T {
        switch settings.quality {
        case .small: small
        case .balanced, .targetSize: balanced
        case .high: high
        }
    }
}

/// Subtitles a conversion would leave out.
struct LostSubtitles: Equatable {
    enum Reason { case pictureBased, format, joining }
    var count: Int
    var reason: Reason
    var fitInMKV = false
}
