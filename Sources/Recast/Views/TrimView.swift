import AVFoundation
import SwiftUI

/// Picks the part of a file to convert.
struct TrimView: View {
    @Environment(ConversionQueue.self) private var queue
    @Environment(\.dismiss) private var dismiss

    let item: ConversionItem
    let info: MediaInfo
    let duration: Double

    @State private var start: Double
    @State private var end: Double
    @State private var startFrame: NSImage?
    @State private var endFrame: NSImage?
    @State private var strip: [NSImage] = []
    @State private var waveform: NSImage?
    @State private var player = SelectionPlayer()

    private static let stripCount = 8

    init(item: ConversionItem, info: MediaInfo, duration: Double) {
        self.item = item
        self.info = info
        self.duration = duration
        _start = State(initialValue: item.trim?.start ?? 0)
        _end = State(initialValue: item.trim?.end ?? duration)
    }

    var body: some View {
        VStack(spacing: 16) {
            Text(item.url.lastPathComponent)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)

            if info.video != nil {
                HStack(spacing: 12) {
                    preview(startFrame, label: "First frame")
                    preview(endFrame, label: "Last frame")
                }
            }

            RangeSlider(start: $start, end: $end, startRange: startRange, endRange: endRange, duration: duration) { track }
                .frame(height: 52)

            HStack {
                TimeField(title: "Start", time: $start, range: startRange)
                Spacer()
                VStack(spacing: 2) {
                    Text(TimeCode.string(end - start))
                        .monospacedDigit()
                    Text("Length")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                TimeField(title: "End", time: $end, range: endRange)
            }

            HStack {
                Button("Use Whole File") {
                    start = 0
                    end = duration
                }
                .disabled(isWhole)
                if player.canPlay {
                    Button(player.isPlaying ? "Stop" : "Play Selection",
                           systemImage: player.isPlaying ? "stop.fill" : "play.fill") {
                        player.isPlaying ? player.stop() : player.play(from: start, to: end)
                    }
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Done") {
                    queue.setTrim(isWhole ? nil : Trim(start: start, end: end), for: item)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 600)
        .onChange(of: start) { player.stop() }
        .onChange(of: end) { player.stop() }
        .onDisappear { player.stop() }
        .task(id: start) { await loadFrame(at: start) { startFrame = $0 } }
        // The very end of a file has no frame to show, so step back by one.
        .task(id: end) { await loadFrame(at: end - 1 / (info.video?.frameRate ?? 30)) { endFrame = $0 } }
        .task { await loadTrack() }
    }

    /// The shortest part that can be kept, in seconds.
    static let shortest = 0.1

    // Rounding can push these a hair past the ends, and a backwards range would crash.
    private var startRange: ClosedRange<Double> { 0...max(end - Self.shortest, 0) }
    private var endRange: ClosedRange<Double> { min(start + Self.shortest, duration)...duration }

    private var isWhole: Bool { start < 0.01 && end > duration - 0.01 }

    private func preview(_ image: NSImage?, label: String) -> some View {
        VStack(spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 8).fill(.black)
                if let image {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(height: 156)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private var track: some View {
        if let waveform {
            Image(nsImage: waveform)
                .renderingMode(.template)
                .resizable()
                .foregroundStyle(.tint)
        } else {
            HStack(spacing: 0) {
                ForEach(strip.indices, id: \.self) { i in
                    Color.clear
                        .overlay {
                            Image(nsImage: strip[i])
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        }
                        .clipped()
                }
                ForEach(strip.count..<max(strip.count, Self.stripCount), id: \.self) { _ in Color.clear }
            }
        }
    }

    private func loadFrame(at time: Double, show: (NSImage) -> Void) async {
        guard info.video != nil, let tools = queue.tools else { return }
        // Wait for a pause in dragging, so a drag doesn't start hundreds of processes.
        try? await Task.sleep(for: .milliseconds(120))
        guard !Task.isCancelled else { return }
        let data = await tools.frame(of: item.url, info: info, at: time, width: 560)
        guard !Task.isCancelled, let data, let image = NSImage(data: data) else { return }
        show(image)
    }

    private func loadTrack() async {
        guard let tools = queue.tools else { return }
        if info.video == nil {
            await player.load(item.url)
            waveform = await tools.waveform(of: item.url, info: info).flatMap { NSImage(data: $0) }
            return
        }
        for i in 0..<Self.stripCount {
            let time = duration * (Double(i) + 0.5) / Double(Self.stripCount)
            let data = await tools.frame(of: item.url, info: info, at: time, width: 160)
            guard !Task.isCancelled else { return }
            if let image = data.flatMap({ NSImage(data: $0) }) { strip.append(image) }
        }
    }
}

/// Plays part of an audio file, for the formats macOS can play by itself.
@MainActor @Observable
private final class SelectionPlayer {
    private(set) var canPlay = false
    private(set) var isPlaying = false
    @ObservationIgnored private var player: AVPlayer?
    @ObservationIgnored private var ending: Task<Void, Never>?

    func load(_ url: URL) async {
        let asset = AVURLAsset(url: url)
        guard (try? await asset.load(.isPlayable)) == true else { return }
        player = AVPlayer(playerItem: AVPlayerItem(asset: asset))
        canPlay = true
    }

    func play(from start: Double, to end: Double) {
        guard let player else { return }
        ending?.cancel()
        isPlaying = true
        ending = Task {
            await player.seek(to: CMTime(seconds: start, preferredTimescale: 1000),
                              toleranceBefore: .zero, toleranceAfter: .zero)
            guard !Task.isCancelled else { return }
            player.play()
            try? await Task.sleep(for: .seconds(end - start))
            guard !Task.isCancelled else { return }
            player.pause()
            isPlaying = false
        }
    }

    func stop() {
        ending?.cancel()
        player?.pause()
        isPlaying = false
    }
}

/// A track with a handle at each end of the selection.
private struct RangeSlider<Track: View>: View {
    @Binding var start: Double
    @Binding var end: Double
    let startRange: ClosedRange<Double>
    let endRange: ClosedRange<Double>
    let duration: Double
    @ViewBuilder let track: Track

    private let handleWidth = 12.0

    var body: some View {
        GeometryReader { geometry in
            let width = max(geometry.size.width - handleWidth * 2, 1)
            let left = start / duration * width
            let right = end / duration * width

            ZStack(alignment: .leading) {
                ZStack(alignment: .leading) {
                    Rectangle().fill(.quaternary)
                    track
                    Rectangle().fill(.black.opacity(0.6)).frame(width: left)
                    Rectangle().fill(.black.opacity(0.6)).frame(width: max(width - right, 0)).offset(x: right)
                }
                .frame(width: width)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .offset(x: handleWidth)
                // The pictures reach past where they're clipped, and would catch clicks meant for the handles.
                .allowsHitTesting(false)
                .accessibilityHidden(true)

                RoundedRectangle(cornerRadius: 6)
                    .strokeBorder(Color.accentColor, lineWidth: 2)
                    .frame(width: right - left + handleWidth * 2)
                    .offset(x: left)
                    .allowsHitTesting(false)

                handle("Start", $start, startRange)
                    .offset(x: left)
                    .gesture(drag(width) { start = clamp($0, to: startRange) })
                handle("End", $end, endRange)
                    .offset(x: right + handleWidth)
                    .gesture(drag(width) { end = clamp($0, to: endRange) })
            }
            .coordinateSpace(.named("track"))
        }
    }

    private func drag(_ width: Double, set: @escaping (Double) -> Void) -> some Gesture {
        DragGesture(minimumDistance: 0, coordinateSpace: .named("track"))
            .onChanged { set((Double($0.location.x) - handleWidth) / width * duration) }
    }

    private func handle(_ name: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        RoundedRectangle(cornerRadius: 5)
            .fill(Color.accentColor)
            .overlay { Capsule().fill(.white).frame(width: 2, height: 18) }
            .frame(width: handleWidth)
            .contentShape(Rectangle())
            .accessibilityElement()
            .accessibilityLabel(name)
            .accessibilityValue(TimeCode.string(value.wrappedValue))
            .accessibilityAdjustableAction { direction in
                let step = direction == .increment ? 1.0 : -1.0
                value.wrappedValue = clamp(value.wrappedValue + step, to: range)
            }
    }
}

/// A text field for a time like 1:23.5. It applies while typing, since clicking a button
/// doesn't leave the field first, and tidies up the text afterwards.
private struct TimeField: View {
    let title: String
    @Binding var time: Double
    let range: ClosedRange<Double>
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        VStack(spacing: 2) {
            TextField(title, text: $text)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.center)
                .monospacedDigit()
                .frame(width: 100)
                .focused($isFocused)
                .onSubmit(apply)
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .onAppear { text = TimeCode.string(time) }
        .onChange(of: text) {
            if let seconds = TimeCode.seconds(text), range.contains(seconds), !shows(time) { time = seconds }
        }
        .onChange(of: time) { if !shows(time) { text = TimeCode.string(time) } }
        .onChange(of: isFocused) { if !isFocused { apply() } }
    }

    /// Whether the text already means this time, however it's written. Fields show tenths,
    /// so this also keeps an unedited time from being rounded off.
    private func shows(_ time: Double) -> Bool {
        TimeCode.seconds(text).map(TimeCode.string) == TimeCode.string(time)
    }

    private func apply() {
        if let seconds = TimeCode.seconds(text), !shows(time) { time = clamp(seconds, to: range) }
        text = TimeCode.string(time)
    }
}

private func clamp(_ value: Double, to range: ClosedRange<Double>) -> Double {
    min(max(value, range.lowerBound), range.upperBound)
}
