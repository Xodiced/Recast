import SwiftUI

/// Fills the window when ffmpeg isn't installed, since almost nothing works without it.
struct MissingToolsView: View {
    @Environment(ConversionQueue.self) private var queue

    var body: some View {
        if queue.imageTools == nil {
            SetupPage(
                symbol: "terminal", title: "Recast Needs ffmpeg and ImageMagick",
                text: "ffmpeg converts video and audio, and ImageMagick converts images. Install both by running one of these in Terminal:"
            ) { checkAgain }
        } else {
            SetupPage(
                symbol: "terminal", title: "Recast Needs ffmpeg",
                text: "It converts video and audio. Install it by running one of these in Terminal:"
            ) { checkAgain }
        }
    }

    private var checkAgain: some View {
        Button("Check Again") { queue.findTools() }
    }
}

/// How to get ImageMagick, for when only images are affected.
struct ImageSetupView: View {
    @Environment(ConversionQueue.self) private var queue
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        SetupPage(
            symbol: "photo.badge.plus", title: "Images Need ImageMagick",
            text: "Video and audio work without it. To convert images too, install it by running one of these in Terminal:"
        ) {
            Button("Not Now", role: .cancel) { dismiss() }
                .keyboardShortcut(.cancelAction)
            Button("Check Again") { queue.findTools() }
                .keyboardShortcut(.defaultAction)
        }
        .padding(24)
        .onChange(of: queue.imageTools != nil) { dismiss() }
    }
}

private struct SetupPage<Buttons: View>: View {
    let symbol: String
    let title: String
    let text: String
    @ViewBuilder let buttons: Buttons

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text(title)
                .font(.title2.bold())
            Text(text)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
            InstallCommands()
            HStack { buttons }
                .controlSize(.large)
                .buttonBorderShape(.capsule)
                .padding(.top, 4)
        }
        .frame(width: 480)
    }
}

/// Commands that install whatever is missing, for both package managers.
private struct InstallCommands: View {
    @Environment(ConversionQueue.self) private var queue

    var body: some View {
        Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
            row("MacPorts", "sudo port install", ffmpeg: "ffmpeg", imageMagick: "ImageMagick7")
            // Homebrew's basic ffmpeg can't convert HDR or burn in subtitles.
            row("Homebrew", "brew install", ffmpeg: "ffmpeg-full", imageMagick: "imagemagick")
        }
    }

    private func row(_ name: String, _ install: String, ffmpeg: String, imageMagick: String) -> some View {
        var words = [install]
        if queue.tools == nil { words.append(ffmpeg) }
        if queue.imageTools == nil { words.append(imageMagick) }
        let command = words.joined(separator: " ")

        return GridRow {
            Text(name)
                .foregroundStyle(.secondary)
            Text(command)
                .font(.body.monospaced())
                .textSelection(.enabled)
                .fixedSize()
            Button("Copy") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(command, forType: .string)
            }
        }
    }
}
