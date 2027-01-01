import Foundation

/// Builds the ffmpeg arguments for one conversion.
struct FFmpegCommand {
    var input: URL
    var output: URL
    var info: MediaInfo
    var format: OutputFormat
    var settings: ConversionSettings
    /// Whether to use Apple's hardware encoders (VideoToolbox).
    var hardware: Bool
    var trim: Trim?
    /// Set when aiming for a file size.
    var budget: SizeBudget?
    /// Aiming for a size takes two passes over the video. nil encodes in one.
    var pass: Pass?

    enum Pass { case analyze(log: URL), encode(log: URL) }

    /// True when the hardware is used at all for this conversion,
    /// and so when a failure is worth retrying in software.
    var canUseHardware: Bool {
        !format.isAudio && !(format == .mp4Copy && canCopyVideoToMP4)
    }

    /// Aiming for a size uses the software encoders, which are much better at low bitrates.
    private var hardwareEncoding: Bool { hardware && budget == nil }

    var arguments: [String] {
        var args = ["-hide_banner", "-nostdin", "-y", "-loglevel", "error", "-nostats", "-progress", "pipe:1"]
        // ffmpeg decodes in software by itself if the hardware doesn't know the codec.
        if hardware && canUseHardware { args += ["-hwaccel", "videotoolbox"] }
        if let trim {
            args += ["-ss", String(format: "%.3f", trim.start), "-t", String(format: "%.3f", trim.length)]
        }
        args += ["-i", input.path]
        if case .analyze = pass { return args + analysisArguments }
        return args + (format.isAudio ? audioFileArguments : videoFileArguments) + [output.path]
    }

    // MARK: Video

    private var videoFileArguments: [String] {
        guard let video = info.video else { return [] }
        if format == .gif { return gifArguments(video) }

        var args = ["-map", "0:\(video.index)"]
        for track in audioTracks { args += ["-map", "0:\(track.index)"] }

        switch format {
        case .mp4: args += h264(video) + aacTracks
        case .mp4HEVC: args += hevc(video) + aacTracks
        case .mp4Copy:
            if canCopyVideoToMP4 {
                args += ["-c:v", "copy"]
                if video.codec == "hevc" { args += ["-tag:v", "hvc1"] }
            } else {
                args += h264(video, scaled: false)
            }
            args += aacTracks
        // Without copypriorss, a trimmed file keeps sound from before the picture starts.
        case .mkv: args += h264(video) + (budget == nil ? ["-c:a", "copy", "-copypriorss:a", "0"] : aacTracks)
        case .mov:
            args += filters(video)
            args += hardwareEncoding
                ? ["-c:v", "prores_videotoolbox", "-profile:v", pick("1", "2", "3"), "-pix_fmt", "p210le"]
                : ["-c:v", "prores_ks", "-profile:v", pick("1", "2", "3"),
                   "-pix_fmt", "yuv422p10le", "-vendor", "apl0"]
            args += ["-c:a", "pcm_s24le"]
        case .webm:
            args += vp9(video) + [
                "-c:a", "libopus",
                // Opus rejects some surround layouts ("5.1(side)") unless they are normalised.
                "-af", "aformat=channel_layouts=7.1|5.1|stereo|mono",
            ]
            args += audioBitrates(perStereo: pick(96, 128, 192))
        default: break
        }

        args += frameTiming + subtitleArguments
        if ["mp4", "mov"].contains(format.fileExtension) { args += ["-movflags", "+faststart"] }
        return args
    }

    /// The first pass only looks at the picture, and writes nothing but its log.
    private var analysisArguments: [String] {
        guard let video = info.video else { return [] }
        let encoder = switch format {
        case .mp4HEVC: hevc(video)
        case .webm: vp9(video)
        default: h264(video)
        }
        return ["-map", "0:\(video.index)"] + encoder + frameTiming + ["-an", "-sn", "-f", "null", "/dev/null"]
    }

    /// Both passes have to see exactly the same frames. Left alone, ffmpeg times them
    /// differently depending on the kind of file being written, and the second pass fails.
    private var frameTiming: [String] { pass == nil ? [] : ["-fps_mode", "vfr"] }

    /// A size limit leaves room for one audio track.
    private var audioTracks: [MediaInfo.Stream] {
        budget == nil ? info.audio : Array(info.audio.prefix(1))
    }

    private var canCopyVideoToMP4: Bool {
        ["h264", "hevc", "av1"].contains(info.video?.codec ?? "")
    }

    private func h264(_ video: MediaInfo.Stream, scaled: Bool = true) -> [String] {
        filters(video, scaled: scaled) + (hardwareEncoding
            ? ["-c:v", "h264_videotoolbox", "-q:v", pick("45", "60", "72")]
            : ["-c:v", "libx264", "-preset", "medium"] + rate(crf: pick("28", "22", "18")) + passFlags)
            + ["-pix_fmt", "yuv420p"]
    }

    private func vp9(_ video: MediaInfo.Stream) -> [String] {
        filters(video) + ["-c:v", "libvpx-vp9"]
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
        return filters(video) + ["-tag:v", "hvc1"] + (hardwareEncoding
            ? ["-c:v", "hevc_videotoolbox", "-q:v", pick("42", "56", "68"),
               "-profile:v", tenBit ? "main10" : "main",
               "-pix_fmt", tenBit ? "p010le" : "yuv420p"]
            : ["-c:v", "libx265", "-preset", "medium"] + rate(crf: pick("29", "24", "20")) + [
               "-x265-params", x265Options,
               "-pix_fmt", tenBit ? "yuv420p10le" : "yuv420p"])
    }

    private func convertsToSDR(_ video: MediaInfo.Stream) -> Bool {
        video.isHDR && !(format.canKeepHDR && settings.keepHDR)
    }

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

    /// Deinterlaces if needed, limits the short side, and keeps dimensions even,
    /// which most encoders require. Color comes last, when there are fewer pixels to convert.
    private func filters(_ video: MediaInfo.Stream, scaled: Bool = true) -> [String] {
        var chain: [String] = video.isInterlaced ? ["bwdif=mode=send_frame"] : []
        let limits = [settings.resolution.rawValue, budget?.shortSide ?? 0].filter { $0 > 0 }
        if scaled, let limit = limits.min(), min(video.width, video.height) > limit {
            chain.append(video.width >= video.height ? "scale=-2:\(limit)" : "scale=\(limit):-2")
        } else if video.width % 2 != 0 || video.height % 2 != 0 {
            chain.append("crop=trunc(iw/2)*2:trunc(ih/2)*2")
        }
        chain += toneMapping(video)
        return chain.isEmpty ? [] : ["-vf", chain.joined(separator: ",")]
    }

    private func gifArguments(_ video: MediaInfo.Stream) -> [String] {
        let width = min(video.width, pick(400, 560, 800))
        let fps = pick(10, 15, 20)
        let prepare = ["fps=\(fps)", "scale=\(width):-2:flags=lanczos"] + toneMapping(video)
        return ["-filter_complex",
                "[0:\(video.index)]\(prepare.joined(separator: ",")),split[a][b];"
                    + "[a]palettegen=stats_mode=diff[p];[b][p]paletteuse=dither=bayer:bayer_scale=4[out]",
                "-map", "[out]", "-loop", "0"]
    }

    private var subtitleArguments: [String] {
        let text = ["subrip", "ass", "ssa", "webvtt", "mov_text", "text"]
        let bitmap = ["hdmv_pgs_subtitle", "dvd_subtitle"]
        var args: [String] = []
        var n = 0
        for s in info.subtitles {
            let codec: String? = switch format {
            case .mp4, .mp4HEVC, .mp4Copy, .mov: text.contains(s.codec) ? "mov_text" : nil
            case .webm: text.contains(s.codec) ? "webvtt" : nil
            case .mkv: s.codec == "mov_text" ? "srt" : (text + bitmap).contains(s.codec) ? "copy" : nil
            default: nil
            }
            guard let codec else { continue }
            args += ["-map", "0:\(s.index)", "-c:s:\(n)", codec]
            n += 1
        }
        return args
    }

    // MARK: Audio

    /// AAC for each track, copying the ones that are AAC already.
    /// Trimmed files are re-encoded so that sound and picture start together.
    private var aacTracks: [String] {
        if let budget {
            return audioTracks.isEmpty ? [] : ["-c:a", "aac", "-ac", "2", "-b:a", "\(budget.audioBitrate)"]
        }
        return info.audio.enumerated().flatMap { n, track in
            track.codec == "aac" && (trim == nil || format == .mp4Copy)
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
        let art = format == .wav ? nil : info.coverArt.flatMap { ["mjpeg", "png"].contains($0.codec) ? $0 : nil }
        // Trimming would cut the picture away with the start of the file, so take it from an untrimmed copy.
        if art != nil, trim != nil { args += ["-i", input.path] }
        args += ["-map", "0:\(track.index)"]
        if let art {
            args += ["-map", "\(trim == nil ? 0 : 1):\(art.index)", "-c:v", "copy", "-disposition:v:0", "attached_pic"]
        }
        switch format {
        case .mp3:
            args += ["-c:a", "libmp3lame", "-q:a", pick("5", "2", "0"), "-id3v2_version", "3"]
        case .m4a:
            args += track.codec == "aac" && trim == nil
                ? ["-c:a", "copy"]
                : ["-c:a", "aac", "-b:a", bitrate(track, perStereo: pick(128, 192, 256))]
            args += ["-movflags", "+faststart"]
        case .wav:
            let deep = ["pcm_s24le", "pcm_s24be", "pcm_s32le", "pcm_f32le", "flac", "alac"].contains(track.codec)
            args += ["-c:a", deep ? "pcm_s24le" : "pcm_s16le", "-rf64", "auto"]
        case .flac:
            args += ["-c:a", "flac"]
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
