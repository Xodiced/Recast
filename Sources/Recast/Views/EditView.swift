import SwiftUI

/// Everything that can be changed about one file, in tabs.
struct EditView: View {
    enum Pane: String, Identifiable {
        case trim = "Trim", picture = "Rotate and Crop", subtitles = "Subtitles", volume = "Volume"
        var id: String { rawValue }

        /// The ones that make sense for a file.
        @MainActor static func available(for item: ConversionItem) -> [Pane] {
            guard let info = item.info else { return [] }
            var panes: [Pane] = []
            // Too short to be worth cutting, or of unknown length, means no trimming.
            if (info.duration ?? 0) > TrimPane.shortest * 2 { panes.append(.trim) }
            if info.video != nil || info.image != nil { panes.append(.picture) }
            if info.video != nil { panes.append(.subtitles) }
            if !info.audio.isEmpty { panes.append(.volume) }
            return panes
        }
    }

    @Environment(ConversionQueue.self) private var queue
    @Environment(\.dismiss) private var dismiss
    let item: ConversionItem
    private let panes: [Pane]
    @State private var pane: Pane
    @State private var edits: Edits

    init(item: ConversionItem, pane: Pane? = nil) {
        self.item = item
        let panes = Pane.available(for: item)
        self.panes = panes
        _pane = State(initialValue: panes.first { $0 == pane } ?? panes.first ?? .trim)
        _edits = State(initialValue: item.edits)
    }

    var body: some View {
        VStack(spacing: 16) {
            Text(item.url.lastPathComponent)
                .font(.headline)
                .lineLimit(1)
                .truncationMode(.middle)

            if panes.count > 1 {
                Picker("Edit", selection: $pane) {
                    ForEach(panes) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
            }

            if let info = item.info {
                Group {
                    switch pane {
                    case .trim: TrimPane(item: item, info: info, duration: info.duration ?? 0, edits: $edits)
                    case .picture: PicturePane(item: item, info: info, edits: $edits)
                    case .subtitles: SubtitlesPane(item: item, info: info, edits: $edits)
                    case .volume: VolumePane(edits: $edits)
                    }
                }
                // One height for all tabs of a video, so the window doesn't jump around.
                .frame(height: info.video != nil ? 370 : nil, alignment: .top)
            }

            HStack {
                if let note {
                    Text(note)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Done") {
                    queue.setEdits(edits, for: item)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 600)
    }

    private var note: String? {
        item.format == .mp4Copy && edits.changesPicture ? "Quick Copy will have to re-encode the picture." : nil
    }
}

// MARK: - Rotate and crop

/// Turns, flips and crops the picture.
private struct PicturePane: View {
    @Environment(ConversionQueue.self) private var queue
    let item: ConversionItem
    let info: MediaInfo
    @Binding var edits: Edits
    @State private var data: Data?
    @State private var picture: NSImage?
    @State private var isLooking = false
    @State private var foundNoBars = false

    var body: some View {
        VStack(spacing: 12) {
            ZStack {
                if let picture {
                    Image(nsImage: picture)
                        .resizable()
                        .aspectRatio(aspect, contentMode: .fit)
                        .overlay { CropBox(crop: $edits.crop) }
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: 290)

            HStack(spacing: 8) {
                turn("Rotate Left", "rotate.left") { $0.rotateLeft() }
                turn("Rotate Right", "rotate.right") { $0.rotateRight() }
                turn("Flip Horizontally", "arrow.left.and.right.righttriangle.left.righttriangle.right") { $0.flipHorizontally() }
                turn("Flip Vertically", "arrow.up.and.down.righttriangle.up.righttriangle.down") { $0.flipVertically() }
                if info.video != nil {
                    Button(foundNoBars ? "No Black Bars Found" : "Crop Black Bars") { cropBars() }
                        .disabled(isLooking || foundNoBars)
                    if isLooking { ProgressView().controlSize(.small) }
                }
                Spacer()
                Text(sizeText)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                Button("Reset") { edits.resetPicture() }
                    .disabled(!edits.turnsOrCrops)
            }
            Text("Drag the edges of the picture to crop it.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .task { await load() }
        .onChange(of: edits) { show() }
    }

    private func turn(_ title: String, _ symbol: String, change: @escaping (inout Edits) -> Void) -> some View {
        Button(title, systemImage: symbol) { change(&edits) }
            .labelStyle(.iconOnly)
            .help(title)
    }

    private var size: (width: Int, height: Int) {
        let stream = info.video ?? info.image
        return (stream?.width ?? 1, stream?.height ?? 1)
    }

    /// The shape it's meant to be seen in, which for DVD video isn't that of its pixels.
    private var aspect: Double {
        let width = Double(size.width) * (info.video?.pixelAspect ?? 1)
        let ratio = width / Double(max(size.height, 1))
        return edits.turns % 2 == 0 ? ratio : 1 / ratio
    }

    private var sizeText: String {
        let result = edits.size(size.width, size.height, even: info.video != nil)
        return "\(result.width)×\(result.height)"
    }

    private func load() async {
        if info.image != nil {
            data = await queue.imageTools?.thumbnail(for: item.url, size: 1120)
        } else {
            // The middle of what's kept is less likely to be black than the start.
            let whole = Trim(start: 0, end: info.duration ?? 0)
            let trim = edits.trim ?? whole
            data = await queue.tools?.frame(of: item.url, info: info, at: (trim.start + trim.end) / 2, width: 1120)
        }
        show()
    }

    private func show() { picture = data.flatMap { edits.turned($0) } }

    private func cropBars() {
        guard let tools = queue.tools else { return }
        isLooking = true
        Task {
            if let found = await tools.findBlackBars(in: item.url, info: info) {
                edits.setCrop(ofOriginal: found)
            } else {
                foundNoBars = true
            }
            isLooking = false
        }
    }
}

extension Edits {
    /// A preview of the picture after turning, but not cropping.
    func turned(_ data: Data) -> NSImage? {
        guard turns != 0 || isFlipped else { return NSImage(data: data) }
        guard var image = CIImage(data: data) else { return nil }
        for _ in 0..<turns { image = image.oriented(.right) }
        if isFlipped { image = image.oriented(.upMirrored) }
        guard let result = CIContext().createCGImage(image, from: image.extent) else { return nil }
        return NSImage(cgImage: result, size: image.extent.size)
    }
}

/// A frame over the picture, to drag by its edges, corners or middle.
private struct CropBox: View {
    @Binding var crop: CGRect?
    /// What was grabbed, and the crop as it was then.
    @State private var grab: (edges: Edge.Set, start: CGRect)?

    private static let smallest = 0.05

    var body: some View {
        GeometryReader { geometry in
            let size = geometry.size
            let full = crop ?? CGRect(x: 0, y: 0, width: 1, height: 1)
            let box = CGRect(x: full.minX * size.width, y: full.minY * size.height,
                             width: full.width * size.width, height: full.height * size.height)
            ZStack {
                Path { path in
                    path.addRect(CGRect(origin: .zero, size: size))
                    path.addRect(box)
                }
                .fill(.black.opacity(0.6), style: FillStyle(eoFill: true))
                Path(box.insetBy(dx: 1, dy: 1))
                    .stroke(Color.accentColor, lineWidth: 2)
                ForEach(0..<8, id: \.self) { i in
                    let spot = [(0, 0), (0.5, 0), (1, 0), (0, 0.5), (1, 0.5), (0, 1), (0.5, 1), (1, 1)][i]
                    Circle()
                        .fill(.white)
                        .stroke(Color.accentColor, lineWidth: 2)
                        .frame(width: 10, height: 10)
                        .position(x: box.minX + box.width * spot.0, y: box.minY + box.height * spot.1)
                }
            }
            // Reaches a little past the picture, so its outer edges are easy to grab.
            .contentShape(Rectangle().inset(by: -10))
            .gesture(DragGesture(minimumDistance: 0)
                .onChanged { drag in
                    let held = grab ?? (edges(at: drag.startLocation, of: box), full)
                    if grab == nil { grab = held }
                    move(held, by: CGSize(width: drag.translation.width / size.width,
                                          height: drag.translation.height / size.height))
                }
                .onEnded { _ in grab = nil })
        }
        .accessibilityElement()
        .accessibilityLabel("Crop")
        .accessibilityValue(crop.map { "\(Int($0.width * 100))% of the width, \(Int($0.height * 100))% of the height" } ?? "Whole picture")
    }

    /// The edges near a point. None means the middle, which moves the whole frame.
    private func edges(at point: CGPoint, of box: CGRect) -> Edge.Set {
        let reach = 14.0
        var edges: Edge.Set = []
        // In a narrow frame both sides can be in reach, so take the nearer one.
        let (left, right) = (abs(point.x - box.minX), abs(point.x - box.maxX))
        let (top, bottom) = (abs(point.y - box.minY), abs(point.y - box.maxY))
        if min(left, right) < reach { edges.insert(left < right ? .leading : .trailing) }
        if min(top, bottom) < reach { edges.insert(top < bottom ? .top : .bottom) }
        return edges
    }

    private func move(_ held: (edges: Edge.Set, start: CGRect), by delta: CGSize) {
        let old = held.start
        var (left, top, right, bottom) = (old.minX, old.minY, old.maxX, old.maxY)
        if held.edges.isEmpty {
            left = clamp(old.minX + delta.width, to: 0...max(1 - old.width, 0))
            top = clamp(old.minY + delta.height, to: 0...max(1 - old.height, 0))
            (right, bottom) = (left + old.width, top + old.height)
        }
        if held.edges.contains(.leading) { left = clamp(left + delta.width, to: 0...max(right - Self.smallest, 0)) }
        if held.edges.contains(.trailing) { right = clamp(right + delta.width, to: min(left + Self.smallest, 1)...1) }
        if held.edges.contains(.top) { top = clamp(top + delta.height, to: 0...max(bottom - Self.smallest, 0)) }
        if held.edges.contains(.bottom) { bottom = clamp(bottom + delta.height, to: min(top + Self.smallest, 1)...1) }
        let rect = CGRect(x: left, y: top, width: right - left, height: bottom - top)
        crop = rect.width > 0.998 && rect.height > 0.998 ? nil : rect
    }
}

// MARK: - Subtitles

/// Adds a subtitle file, and burns subtitles into the picture.
private struct SubtitlesPane: View {
    @Environment(ConversionQueue.self) private var queue
    let item: ConversionItem
    let info: MediaInfo
    @Binding var edits: Edits

    var body: some View {
        Form {
            Section {
                LabeledContent("Subtitle file") {
                    if let file = edits.subtitleFile {
                        Text(file.lastPathComponent)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Button("Remove", systemImage: "xmark.circle.fill") {
                            edits.subtitleFile = nil
                            if edits.burn == .file { edits.burn = nil }
                        }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                    }
                    Button(edits.subtitleFile == nil ? "Add…" : "Change…") {
                        if let file = queue.chooseSubtitles(near: item.url) { edits.subtitleFile = file }
                    }
                }
                Picker("Burn into the picture", selection: $edits.burn) {
                    Text("None").tag(Edits.Burn?.none)
                    if let file = edits.subtitleFile {
                        Text(file.lastPathComponent).tag(Edits.Burn?.some(.file))
                    }
                    ForEach(Array(info.subtitles.enumerated()), id: \.element.index) { n, track in
                        Text(name(track, n)).tag(Edits.Burn?.some(.track(track.index)))
                    }
                }
                .disabled(edits.subtitleFile == nil && info.subtitles.isEmpty)
            } footer: {
                Text(explanation)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
    }

    /// "Track 2: English (picture-based)"
    private func name(_ track: MediaInfo.Stream, _ n: Int) -> String {
        let language = track.language.map { Locale.current.localizedString(forLanguageCode: $0) ?? $0 }
        let details = [language, track.title].compactMap { $0 }.joined(separator: ", ")
        return "Track \(n + 1)" + (details.isEmpty ? "" : ": \(details)") + (track.isPictureSubtitle ? " (picture-based)" : "")
    }

    private var explanation: String {
        if edits.burn != nil {
            return "Burned-in subtitles always show, and can\u{2019}t be turned off."
        }
        if edits.subtitleFile != nil {
            return "The subtitles are added as a track you can turn on and off while watching. Burn them in if they should always show."
        }
        return "Add an SRT, ASS or WebVTT file as a track you can turn on and off, or burn subtitles into the picture so they always show."
    }
}

// MARK: - Volume

/// Makes quiet sound louder.
private struct VolumePane: View {
    @Binding var edits: Edits

    var body: some View {
        Form {
            Section {
                Slider(value: $edits.boost, in: 0...20, step: 1) {
                    Text("Volume boost")
                } minimumValueLabel: {
                    Image(systemName: "speaker.wave.1")
                } maximumValueLabel: {
                    Image(systemName: "speaker.wave.3")
                }
                LabeledContent("Louder by") {
                    Text(edits.boost == 0 ? "Unchanged" : String(format: "%g dB", edits.boost))
                        .monospacedDigit()
                }
            } footer: {
                Text("10 dB sounds about twice as loud. Loud moments are held back so they don\u{2019}t distort.")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .frame(minHeight: 170)
    }
}
