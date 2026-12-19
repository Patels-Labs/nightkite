// SPDX-License-Identifier: Apache-2.0
import AppKit
import NightKit
import Shuttle
import SwiftUI

/// The right column, on glass: the folder of the session in front, as a tree, with git's status on each file.
struct FilesPanel: View {
    let daemon: Daemon
    let folder: Folder

    @State private var expanded: [UInt32: Set<String>] = [:]
    @State private var selected: String?
    @Namespace private var ns

    var body: some View {
        let listing = daemon.files[folder.id]
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.s8) {
                Text(folder.name).fontWeight(.semibold).lineLimit(1).help(folder.path)
                Spacer(minLength: 0)
                if let branch = listing?.branch {
                    Label(branch, systemImage: "arrow.triangle.branch")
                        .labelStyle(.titleAndIcon)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .accessibilityElement(children: .ignore)
                        .accessibilityAddTraits(.isStaticText)
                        .accessibilityLabel("Branch \(branch)")
                }
            }
            .nightText(.body)
            .padding(.horizontal, Space.s12)
            .frame(height: Height.h36)
            .padding(.top, Space.s8)

            Text(note(listing))
                .nightText(.footnote)
                .lineLimit(1)
                .padding(.horizontal, Space.s12)
                .frame(height: Height.h28)

            if let listing {
                let tree = listing.tree
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(tree.rows(expanded: expanded[folder.id] ?? []), id: \.entry.path) { row in
                            FileRow(row: row, open: expanded[folder.id]?.contains(row.entry.path) == true,
                                    selected: selected == row.entry.path, ns: ns) {
                                select(row)
                            }
                            .contextMenu { menu(for: row.entry) }
                        }
                    }
                    .animation(Motion.follow.animation, value: selected)
                }
                .scrollIndicators(.never)
                .onAppear { expandChanges(tree) }
                .onChange(of: listing.tree.entries.count) { expandChanges(tree) }
            } else {
                Spacer()
            }
        }
        .padding(.horizontal, Space.s8)
        .padding(.bottom, Space.s8)
        .onAppear { daemon.watch(folder.id) }
        .onDisappear { daemon.unwatch(folder.id) }
        .onChange(of: folder.id) { old, new in
            daemon.unwatch(old)
            daemon.watch(new)
            selected = nil
        }
    }

    private func note(_ listing: Daemon.FolderFiles?) -> String {
        guard let listing else {
            return FileManager.default.fileExists(atPath: folder.path) ? "Reading…" : "Not found: it moved, or was deleted"
        }
        if listing.truncated { return "Showing the first \(listing.tree.entries.count.formatted()) files" }
        guard listing.branch != nil else { return "Not a git repository" }
        let changed = listing.tree.entries.count { $0.status != nil }
        return changed == 0 ? "No changes" : changed == 1 ? "1 file changed" : "\(changed) files changed"
    }

    private func select(_ row: FileTree.Row) {
        selected = row.entry.path
        // A file opens in a tab (a deleted one has nothing to open).
        guard row.entry.dir else {
            if row.entry.status != "D" { Workspace.shared.openFile(folder.id, row.entry.path) }
            return
        }
        withAnimation(Motion.quick.animation) {
            if expanded[folder.id, default: []].remove(row.entry.path) == nil { expanded[folder.id, default: []].insert(row.entry.path) }
        }
    }

    /// The first time a folder's files arrive, open the directories that hold changes, so they show.
    private func expandChanges(_ tree: FileTree) {
        guard expanded[folder.id] == nil else { return }
        let changed = tree.entries.filter { $0.status != nil }.prefix(200)
        expanded[folder.id] = Set(changed.flatMap { FileTree.ancestors(of: $0.path) })
    }

    @ViewBuilder private func menu(for entry: FileEntry) -> some View {
        let url = URL(fileURLWithPath: folder.path).appending(path: entry.path)
        if !entry.dir {
            Button("Open") { Workspace.shared.openFile(folder.id, entry.path) }
            Button("Open in Default App") { NSWorkspace.shared.open(url) }
        }
        Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
        Button("Copy Path") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.path, forType: .string)
        }
    }
}

private struct FileRow: View {
    let row: FileTree.Row
    let open: Bool
    let selected: Bool
    let ns: Namespace.ID
    let pick: () -> Void
    /// Down on the row: it acts once per press, on mouse down as native lists do, selected or not
    /// (a selected folder still has to collapse, a selected file to reopen its closed tab).
    @State private var down = false

    var body: some View {
        HStack(spacing: Space.s4) {
            ZStack {  // the chevron's slot, kept for files too so names line up
                if row.entry.dir {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(open ? 90 : 0))
                }
            }
            .frame(width: 16, height: 16)
            Text(row.name)
                .fontWeight(row.entry.status != nil ? .semibold : .regular)
                .strikethrough(row.entry.status == "D")
                .lineLimit(1)
                .truncationMode(.middle)
            Spacer(minLength: 0)
            Text(row.entry.status ?? "")
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(row.entry.status == "C" ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                .frame(width: 12, alignment: .trailing)
        }
        .nightText(.body)
        .padding(.leading, Space.s8 + CGFloat(row.depth) * Space.s12)
        .padding(.trailing, Space.s8)
        .frame(height: Height.h28)
        .background {
            if selected {
                RoundedRectangle(cornerRadius: Radius.sm, style: .continuous)
                    .fill(Color.primary.opacity(0.1))
                    .matchedGeometryEffect(id: "file", in: ns)
            }
        }
        .contentShape(Rectangle())
        .hoverFill(radius: Radius.sm)
        .simultaneousGesture(DragGesture(minimumDistance: 0)
            .onChanged { _ in if !down { down = true; pick() } }
            .onEnded { _ in down = false })
        .accessibilityElement(children: .combine)
        .accessibilityLabel(row.entry.dir ? "\(row.name), folder" : row.name + (row.entry.status.map { ", \(FileTree.statusName($0))" } ?? ""))
        .accessibilityValue(row.entry.dir ? (open ? "expanded" : "collapsed") : "")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction(.default, pick)
    }
}
