import SwiftUI

/// The clips of a joined file, to put in order and edit one by one.
struct JoinView: View {
    @Environment(ConversionQueue.self) private var queue
    @Environment(\.dismiss) private var dismiss
    let item: ConversionItem
    @State private var editing: ConversionItem?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Join \(item.parts.count) Clips")
                .font(.headline)
            List {
                ForEach(Array(item.parts.enumerated()), id: \.element.id) { n, part in
                    row(part, n)
                }
                .onMove { queue.moveParts(of: item, from: $0, to: $1) }
            }
            .listStyle(.bordered)
            .frame(height: 260)
            Text(note)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Separate Clips") {
                    dismiss()
                    queue.separate(item)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 520)
        .sheet(item: $editing) { EditView(item: $0) }
    }

    private func row(_ part: ConversionItem, _ n: Int) -> some View {
        HStack(spacing: 10) {
            Text("\(n + 1)")
                .monospacedDigit()
                .foregroundStyle(.secondary)
                .frame(minWidth: 18)
            VStack(alignment: .leading, spacing: 2) {
                Text(part.url.lastPathComponent)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text([part.edits.summary, part.info?.summary ?? ""].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            Button("Edit", systemImage: "slider.horizontal.3") { editing = part }
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
                .help("Edit")
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 4)
        // Dragging isn't for everyone.
        .contextMenu { moves(n) }
        .accessibilityActions { moves(n) }
    }

    @ViewBuilder
    private func moves(_ n: Int) -> some View {
        if n > 0 {
            Button("Move Up") { queue.moveParts(of: item, from: [n], to: n - 1) }
        }
        if n < item.parts.count - 1 {
            Button("Move Down") { queue.moveParts(of: item, from: [n], to: n + 2) }
        }
    }

    private var note: String {
        guard let video = item.info?.video else { return "Drag to change the order." }
        return "Drag to change the order. The result is \(video.width)×\(video.height), the size of the largest clip. "
            + "Clips of another shape get black bars. Each clip keeps its first audio track."
    }
}
