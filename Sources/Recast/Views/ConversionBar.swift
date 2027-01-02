import SwiftUI

/// The options, on a sheet of glass floating at the bottom of the window.
struct ConversionBar: View {
    @Environment(ConversionQueue.self) private var queue

    var body: some View {
        @Bindable var queue = queue

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Picker("Convert to", selection: $queue.format) { FormatOptions() }
                    .fixedSize()

                Picker("Quality", selection: quality) {
                    ForEach(Quality.allCases.filter { $0 != .targetSize }) { Text($0.name).tag($0) }
                    if queue.format.usesTargetSize {
                        Divider()
                        Text(Quality.targetSize.name).tag(Quality.targetSize)
                    }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(!queue.format.usesQuality)
                .help("Quality")

                if quality.wrappedValue == .targetSize {
                    MegabytesField(megabytes: $queue.settings.targetMegabytes)
                    .help("Each file is kept under this size. The picture is made smaller too if it has to be. Takes longer than the other choices.")
                }

                Picker("Size", selection: $queue.settings.resolution) {
                    ForEach(Resolution.allCases) { Text($0.name).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
                .disabled(!queue.format.usesResolution)
                .help("Picture size, measured on the shorter side. Nothing is ever enlarged.")

                Spacer(minLength: 0)
            }

            HStack(spacing: 10) {
                Text(queue.format.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .help(queue.format.summary)
                Spacer(minLength: 8)
                saveMenu
            }
        }
        .padding(16)
        // Follows the curve of the window's own corners.
        .glassEffect(.regular, in: .rect(corners: .concentric(minimum: 12), isUniform: true))
        .padding([.horizontal, .bottom], 12)
    }

    /// Formats that can't aim for a size show the quality they use instead.
    private var quality: Binding<Quality> {
        Binding {
            let quality = queue.settings.quality
            return quality == .targetSize && !queue.format.usesTargetSize ? .balanced : quality
        } set: { queue.settings.quality = $0 }
    }

    private var saveMenu: some View {
        Menu {
            Button("Next to Original") { queue.settings.outputFolder = nil }
            Button("Choose Folder…") { queue.chooseOutputFolder() }
        } label: {
            Label(queue.settings.outputFolder?.lastPathComponent ?? "Next to Original", systemImage: "folder")
        }
        .fixedSize()
        .help("Save to: \(queue.settings.outputFolder?.path ?? "the same folder as each original")")
    }
}

/// The main button, in the toolbar. It offers whatever makes sense next.
struct ConvertButton: View {
    @Environment(ConversionQueue.self) private var queue

    var body: some View {
        if queue.isBusy && queue.convertible.isEmpty {
            Button("Stop") { queue.cancelAll() }
                .help("Stop converting")
        } else if queue.convertible.isEmpty && queue.hasFinished {
            Button("Convert Again") { queue.convertAgain() }
                .help("Convert the finished files again with the options below. Earlier results are kept.")
        } else {
            let count = queue.convertible.count
            Button(count > 1 ? "Convert \(count) Files" : "Convert") { queue.convertAll() }
                .buttonStyle(.glassProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(count == 0 || queue.tools == nil)
        }
    }
}

/// A file size, applied while typing, since clicking Convert doesn't leave the field first.
private struct MegabytesField: View {
    @Binding var megabytes: Double
    @State private var text = ""
    @FocusState private var isFocused: Bool

    var body: some View {
        HStack(spacing: 4) {
            TextField("Size", text: $text)
                .labelsHidden()
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .frame(width: 52)
                .focused($isFocused)
            Text("MB")
        }
        .onAppear { showValue() }
        .onChange(of: text) {
            if let value = Double(text.replacingOccurrences(of: ",", with: ".")), (0.1...100_000).contains(value) {
                megabytes = value
            }
        }
        // Put back the size in use if what was typed isn't one.
        .onChange(of: isFocused) { if !isFocused { showValue() } }
    }

    private func showValue() { text = String(format: "%g", megabytes) }
}

struct SettingsView: View {
    @Environment(ConversionQueue.self) private var queue

    var body: some View {
        @Bindable var queue = queue

        Form {
            Section {
                Toggle("Use hardware acceleration", isOn: $queue.settings.useHardware)
            } footer: {
                Text("Much faster for H.264, HEVC and ProRes. Turn it off for smaller files at the same quality.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Keep HDR in HEVC and ProRes", isOn: $queue.settings.keepHDR)
            } footer: {
                Text("Turn it off if colors look wrong on another device. Other formats always convert HDR to standard color.")
                    .foregroundStyle(.secondary)
            }
            Section {
                Toggle("Remove photo metadata", isOn: $queue.settings.removePhotoMetadata)
            } footer: {
                Text("Leaves out where and when a photo was taken, and with what camera. Applies to images only.")
                    .foregroundStyle(.secondary)
            }
            Section {
                LabeledContent("ffmpeg", value: queue.tools?.ffmpeg.path ?? "Not found")
                LabeledContent("ImageMagick", value: queue.imageTools?.path ?? "Not found")
            }
        }
        .formStyle(.grouped)
        .frame(width: 440)
        .fixedSize(horizontal: false, vertical: true)
    }
}
