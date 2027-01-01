# Recast

A small native Mac app for converting video, audio and images. Drop files in, pick a format, press Convert.

Recast is a SwiftUI front end for [ffmpeg](https://ffmpeg.org) and [ImageMagick](https://imagemagick.org). It covers everyday conversions without exposing every encoder setting.

<p align="center">
  <img src="docs/screenshot.png" width="560" alt="The Recast window with the Convert to menu open, listing video, audio and image formats">
</p>

## Features

- Converts files or whole folders, added by drag and drop, the file picker, the Dock icon or Open With in Finder.
- Sets one format for everything, or a different one for each file.
- Offers three quality levels, plus **Fit a File Size**, which keeps each file under a number of megabytes you choose.
- Limits the picture to 4K, 1080p, 720p or 480p, and never enlarges it.
- Trims video and audio, with a preview of the first and last frames or the waveform.
- Rotates, flips and crops video and images, and can find black bars by itself.
- Joins videos, or audio files, into one. Select them in the list and press Join.
- Adds subtitles from an SRT, ASS or WebVTT file, or burns them into the picture, including the picture-based ones from DVDs and Blu-rays.
- Warns when a format can't hold a file's subtitles.
- Makes quiet sound louder without distorting the loud parts.
- Uses the Mac's hardware encoders for H.264, HEVC and ProRes, and falls back to software if they fail.
- Keeps HDR in HEVC and ProRes, and converts it to standard color for other formats.
- Can remove photo metadata, such as where and when a photo was taken.

Original files are never changed or overwritten. Results are saved next to the original or in a folder you choose, and if a name is taken, the new file gets a number (`Clip 2.mp4`).

## Formats

| Type | Converts to |
| --- | --- |
| Video | MP4 (H.264), MP4 (HEVC), MP4 (Quick Copy), MOV (ProRes), MKV (H.264), WebM (VP9), animated GIF |
| Audio | MP3, M4A (AAC), WAV, FLAC |
| Image | JPEG, PNG, WebP, HEIC, AVIF, TIFF |

- **Quick Copy** repackages H.264, HEVC and AV1 video as MP4 without re-encoding the picture. Other video is converted to H.264.
- Joined clips are always re-encoded, at the size of the largest clip. They keep one audio track each, and only the subtitles that are burned in.
- Videos can also be converted to an audio format, which extracts the first audio track.
- **Fit a File Size** works with MP4 (H.264 and HEVC), MKV, WebM, JPEG, WebP, HEIC and AVIF.

What can be opened depends on your copies of ffmpeg and ImageMagick.

## Requirements

- macOS 26 or later
- ffmpeg, which the app needs to run
- ImageMagick, only for images

Install both with MacPorts:

```bash
sudo port install ffmpeg ImageMagick7
```

Or with Homebrew:

```bash
brew install ffmpeg-full imagemagick
```

On Homebrew, use `ffmpeg-full`, because the basic `ffmpeg` can't convert HDR or burn in subtitles. If a tool is missing, Recast shows these commands.

## Build

You need Xcode 26 or later, or its Command Line Tools.

```bash
./build.sh --open
```

This builds `Recast.app` in the project folder and opens it. You can also open `Recast.xcodeproj` and press Run. The layered Liquid Glass icon needs the full Xcode; without it, `build.sh` uses a flat icon.

The app is signed only for running locally. It isn't notarized.

## Code layout

Everything is in `Sources/Recast`:

| File | What it does |
| --- | --- |
| `Engine/OutputFormat.swift` | The formats and options |
| `Engine/Edits.swift` | What can be changed about a file, and joining |
| `Engine/FFmpegCommand.swift` | The ffmpeg arguments for each format |
| `Engine/SizeBudget.swift` | Bitrates and picture size for Fit a File Size |
| `Engine/MediaInfo.swift` | Reads ffprobe's report |
| `Engine/FFmpeg.swift` | Finds and runs ffmpeg, and reports progress |
| `Engine/ImageMagick.swift` | Finds and runs ImageMagick |
| `Engine/OutputFile.swift` | Names and saves results without replacing anything |
| `Model/ConversionQueue.swift` | The file list and what's running |
| `Views/` | The interface |

To add a format, add a case to `OutputFormat`. The compiler points out most of what else to fill in; the encoding itself goes in `FFmpegCommand`, or `ImageMagick` for images.

## License

Recast is available under the [BSD 3-Clause License](LICENSE). ffmpeg and ImageMagick are installed separately and have their own licenses.
