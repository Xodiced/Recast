import SwiftUI

struct ItemRow: View {
    @Environment(ConversionQueue.self) private var queue
    let item: ConversionItem
    let showImageSetup: () -> Void
    /// Opens the Edit window, or the list of clips for a joined file.
    let edit: (EditView.Pane?) -> Void
    @State private var isShowingWarning = false

    var body: some View {
        HStack(spacing: 12) {
            thumbnail
            VStack(alignment: .leading, spacing: 3) {
                Text(item.name)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.isJoined ? item.parts.map(\.url.lastPathComponent).joined(separator: "\n") : item.url.path)
                status
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if let lost = shownWarning { warning(lost) }
            }
            Spacer(minLength: 8)
            controls
        }
        .padding(.vertical, 4)
    }

    /// Before converting, and after, in case it was missed.
    private var shownWarning: LostSubtitles? {
        switch item.state {
        case .ready, .done: item.lostSubtitles
        default: nil
        }
    }

    private func warning(_ lost: LostSubtitles) -> some View {
        Button { isShowingWarning = true } label: {
            Label(lost.headline(isDone: item.isFinished), systemImage: "exclamationmark.triangle.fill")
                .font(.callout)
                .foregroundStyle(.orange)
                .lineLimit(1)
        }
        .buttonStyle(.plain)
        .help("Show what can be done about it")
        .popover(isPresented: $isShowingWarning, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 12) {
                Text(lost.explanation(format: item.format))
                    .fixedSize(horizontal: false, vertical: true)
                HStack {
                    if lost.fitInMKV {
                        Button("Convert to MKV") {
                            isShowingWarning = false
                            queue.setFormat(.mkv, for: item)
                        }
                    }
                    Button(item.isJoined ? "Show Clips\u{2026}" : "Burn In\u{2026}") {
                        isShowingWarning = false
                        edit(.subtitles)
                    }
                }
            }
            .padding(16)
            .frame(width: 320)
        }
    }

    private var thumbnail: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if let data = item.thumbnail, let image = NSImage(data: data) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: placeholder)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(width: 72, height: 44)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        .accessibilityHidden(true)
    }

    private var placeholder: String {
        if item.needsImageMagick || item.info?.image != nil { return "photo" }
        return item.info != nil && item.info?.video == nil ? "music.note" : "film"
    }

    @ViewBuilder
    private var status: some View {
        switch item.state {
        case .reading:
            Text("Reading…")
        case .ready:
            let changes = item.isJoined ? "\(item.parts.count) clips" : item.edits.summary
            Text([changes, item.info?.summary ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
        case .waiting:
            Text("Waiting…")
        case .converting(let progress):
            HStack(spacing: 8) {
                if let fraction = progress.fraction {
                    ProgressView(value: fraction)
                    Text(fraction, format: .percent.precision(.fractionLength(0)))
                        .monospacedDigit()
                    if let left = progress.secondsRemaining, left >= 1 {
                        Text("\(MediaInfo.format(duration: left)) left")
                            .monospacedDigit()
                    }
                } else {
                    ProgressView().progressViewStyle(.linear)
                }
            }
            .controlSize(.small)
        case .done(let url, let bytes):
            Text("\(url.lastPathComponent) · \(sizeChange(bytes))")
                .truncationMode(.middle)
        case .failed(let message):
            Text(message)
                .foregroundStyle(.red)
                .help(message)
        }
    }

    /// "12.1 MB, 64% smaller"
    private func sizeChange(_ bytes: Int64) -> String {
        let size = MediaInfo.format(bytes: bytes)
        // Comparing part of a file with the whole of it would be misleading.
        guard item.clips.allSatisfy({ $0.edits.trim == nil }), let before = item.info?.fileSize, before > 0, bytes > 0, bytes < before else { return size }
        let saved = Int((1 - Double(bytes) / Double(before)) * 100)
        return saved > 0 ? "\(size), \(saved)% smaller" : size
    }

    @ViewBuilder
    private var controls: some View {
        switch item.state {
        case .waiting, .converting:
            Text(item.format.name)
                .foregroundStyle(.secondary)
            iconButton("Stop", "xmark.circle.fill") { queue.cancel(item) }
        case .done(let url, _):
            Image(systemName: "checkmark.circle.fill")
                .foregroundStyle(.green)
                .accessibilityLabel("Finished")
            iconButton("Show in Finder", "magnifyingglass") {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        case .failed:
            if item.needsImageMagick {
                Button("How to Install…", action: showImageSetup)
            }
            iconButton("Try Again", "arrow.clockwise") { queue.retry(item) }
            iconButton("Remove", "xmark") { queue.remove(item) }
        case .reading, .ready:
            Picker("Convert to", selection: Binding(
                get: { item.format },
                set: { queue.setFormat($0, for: item) }
            )) {
                FormatOptions { item.accepts($0) }
            }
            .labelsHidden()
            .fixedSize()
            if item.isJoined {
                iconButton("Arrange Clips", "list.number") { edit(nil) }
                    .foregroundStyle(.tint)
            } else if item.canEdit {
                iconButton("Edit", "slider.horizontal.3") { edit(nil) }
                    .foregroundStyle(item.edits == Edits() ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
            }
            iconButton("Remove", "xmark") { queue.remove(item) }
        }
    }

    private func iconButton(_ title: String, _ symbol: String, action: @escaping () -> Void) -> some View {
        Button(title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(title)
    }
}

extension LostSubtitles {
    func headline(isDone: Bool) -> String {
        let what = switch reason {
        case .pictureBased: "Picture-based subtitles"
        case .format, .joining: "Subtitles"
        }
        return what + (isDone ? " were left out" : " will be left out")
    }

    func explanation(format: OutputFormat) -> String {
        let tracks = count == 1 ? "1 subtitle track" : "\(count) subtitle tracks"
        return switch reason {
        case .pictureBased:
            "This file has \(tracks) stored as pictures, as on DVDs and Blu-rays. \(format.name) can\u{2019}t hold that kind. "
                + (fitInMKV ? "Convert to MKV to keep them, or burn one into the picture." : "You can burn one into the picture instead.")
        case .format:
            "\(format.name) can\u{2019}t hold \(tracks) from this file. "
                + (fitInMKV ? "Convert to MKV to keep them, or burn one into the picture." : "You can burn one into the picture instead.")
        case .joining:
            "Joined files don\u{2019}t keep subtitle tracks. To see them anyway, edit each clip and burn its subtitles into the picture."
        }
    }
}

/// The contents of a format picker, limited to formats that pass `allowed`.
struct FormatOptions: View {
    var allowed: (OutputFormat) -> Bool = { _ in true }

    var body: some View {
        let video = OutputFormat.video.filter(allowed)
        let audio = OutputFormat.audio.filter(allowed)
        let image = OutputFormat.image.filter(allowed)
        if !video.isEmpty {
            Section("Video") {
                ForEach(video) { Text($0.name).tag($0) }
            }
        }
        if !audio.isEmpty {
            Section("Audio") {
                ForEach(audio) { Text($0.name).tag($0) }
            }
        }
        if !image.isEmpty {
            Section("Image") {
                ForEach(image) { Text($0.name).tag($0) }
            }
        }
    }
}
