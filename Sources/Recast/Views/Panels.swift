import AppKit
import UniformTypeIdentifiers

extension ConversionQueue {
    func chooseFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = true
        panel.prompt = "Add"
        panel.message = "Choose videos, audio files, images, or folders of them."
        if panel.runModal() == .OK { add(panel.urls) }
    }

    func chooseOutputFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Save Here"
        panel.directoryURL = settings.outputFolder
        if panel.runModal() == .OK { settings.outputFolder = panel.url }
    }

    func chooseSubtitles(near video: URL) -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = FFmpeg.subtitleExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.directoryURL = video.deletingLastPathComponent()
        panel.prompt = "Add"
        panel.message = "Choose an SRT, ASS or WebVTT subtitle file."
        return panel.runModal() == .OK ? panel.url : nil
    }
}
