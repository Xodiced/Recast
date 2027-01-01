import SwiftUI

struct ItemRow: View {
    @Environment(ConversionQueue.self) private var queue
    let item: ConversionItem
    let showImageSetup: () -> Void
    @State private var isTrimming = false

    var body: some View {
        HStack(spacing: 12) {
            thumbnail
            VStack(alignment: .leading, spacing: 3) {
                Text(item.url.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(item.url.path)
                status
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            controls
        }
        .padding(.vertical, 4)
        .sheet(isPresented: $isTrimming) {
            if let info = item.info, let duration = info.duration {
                TrimView(item: item, info: info, duration: duration)
            }
        }
    }

    /// Too short to be worth cutting, or of unknown length, means no trimming.
    private var canTrim: Bool { (item.info?.duration ?? 0) > TrimView.shortest * 2 }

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
            if let trim = item.trim {
                Text("Trimmed to \(TimeCode.string(trim.length)) · \(item.info?.summary ?? "")")
            } else {
                Text(item.info?.summary ?? "")
            }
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
        guard item.trim == nil, let before = item.info?.fileSize, before > 0, bytes > 0, bytes < before else { return size }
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
            if canTrim {
                iconButton("Trim", "scissors") { isTrimming = true }
                    .foregroundStyle(item.trim == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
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
