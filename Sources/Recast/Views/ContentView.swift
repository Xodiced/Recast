import SwiftUI

struct ContentView: View {
    @Environment(ConversionQueue.self) private var queue
    @State private var selection: Set<UUID> = []
    @State private var isDropTarget = false
    @State private var isShowingImageSetup = false
    @State private var editing: Editing?

    private struct Editing: Identifiable {
        let item: ConversionItem
        var pane: EditView.Pane?
        var id: UUID { item.id }
    }

    var body: some View {
        Group {
            if queue.tools == nil {
                MissingToolsView()
            } else if queue.items.isEmpty {
                emptyState
            } else {
                list
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // Floats over the list, which scrolls and fades out underneath.
        .safeAreaBar(edge: .bottom) { ConversionBar() }
        .frame(minWidth: 660, minHeight: 380)
        .navigationSubtitle(subtitle)
        .sheet(isPresented: $isShowingImageSetup) { ImageSetupView() }
        .sheet(item: $editing) { editing in
            if editing.item.isJoined {
                JoinView(item: editing.item)
            } else {
                EditView(item: editing.item, pane: editing.pane)
            }
        }
        // Coming back from Terminal is a good moment to look for missing tools again.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            if queue.tools == nil || queue.imageTools == nil { queue.findTools() }
        }
        .overlay {
            if isDropTarget {
                ConcentricRectangle(corners: .concentric(minimum: 12), isUniform: true)
                    .stroke(Color.accentColor, lineWidth: 3)
                    .padding(7.5)
                    .allowsHitTesting(false)
            }
        }
        .dropDestination(for: URL.self) { urls, _ in
            queue.add(urls.filter(\.isFileURL))
            return true
        } isTargeted: { isDropTarget = $0 }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button("Add Files", systemImage: "plus") { queue.chooseFiles() }
                    .help("Add files or folders")
                Button("Join", systemImage: "link") { join(selected) }
                    .help("Join the selected files into one. Select two or more videos, or audio files, first.")
                    .disabled(!queue.canJoin(selected))
                Button("Remove Finished", systemImage: "text.badge.minus") { queue.removeFinished() }
                    .help("Remove finished files from the list")
                    .disabled(!queue.hasFinished)
            }
            ToolbarSpacer(.fixed, placement: .primaryAction)
            ToolbarItem(placement: .primaryAction) { ConvertButton() }
        }
        .focusedSceneValue(\.joinFiles, canJoinFromMenu ? { join(selected) } : nil)
    }

    private var selected: [ConversionItem] { queue.items.filter { selection.contains($0.id) } }

    /// Not while a sheet is open, which the menu bar would reach past.
    private var canJoinFromMenu: Bool {
        editing == nil && !isShowingImageSetup && queue.canJoin(selected)
    }

    /// Shows the clips right away, since their order matters.
    private func join(_ items: [ConversionItem]) {
        guard let joined = queue.join(items) else { return }
        selection = [joined.id]
        editing = Editing(item: joined)
    }

    private var subtitle: String {
        let total = queue.items.count
        guard total > 0 else { return "" }
        let active = queue.items.filter(\.isActive).count
        if active > 0 { return "\(active) of \(total) left" }
        return total == 1 ? "1 file" : "\(total) files"
    }

    private var emptyState: some View {
        ContentUnavailableView {
            Label("Drop Files Here", systemImage: "film.stack")
        } description: {
            Text("Videos, audio files, images, or whole folders.")
        } actions: {
            VStack(spacing: 12) {
                Button("Choose Files…") { queue.chooseFiles() }
                    .controlSize(.large)
                    .buttonBorderShape(.capsule)
                if queue.imageTools == nil {
                    Button("ImageMagick is needed for images…") { isShowingImageSetup = true }
                        .buttonStyle(.link)
                }
            }
        }
    }

    private var list: some View {
        List(selection: $selection) {
            ForEach(queue.items) { item in
                ItemRow(item: item, showImageSetup: { isShowingImageSetup = true },
                        edit: { editing = Editing(item: item, pane: $0) })
                    .contextMenu { menu(for: item) }
            }
        }
        .listStyle(.inset)
        .onDeleteCommand {
            for item in queue.items where selection.contains(item.id) { queue.remove(item) }
            selection = []
        }
    }

    @ViewBuilder
    private func menu(for item: ConversionItem) -> some View {
        if case .done(let url, _) = item.state {
            Button("Open") { NSWorkspace.shared.open(url) }
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
            Divider()
        }
        Button("Show Original in Finder") { NSWorkspace.shared.activateFileViewerSelecting([item.url]) }
        if item.isFinished {
            Button("Convert Again") { queue.retry(item) }
        }
        if selection.contains(item.id), queue.canJoin(selected) {
            Button("Join \(selected.count) Files") { join(selected) }
        }
        if item.isJoined, !item.isActive {
            Button("Separate Clips") { queue.separate(item) }
        }
        Divider()
        Button("Remove from List") { queue.remove(item) }
    }
}
