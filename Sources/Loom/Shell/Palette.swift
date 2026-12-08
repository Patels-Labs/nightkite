import AppKit
import LoomKit
import Shuttle
import SwiftUI

/// ⌘K: one field for everything. Sessions, the folder's files and commands that match what you type; ↑↓ to choose,
/// ↩ to go, esc to close.
struct CommandPalette: View {
    let daemon: Daemon
    let workspace: Workspace
    @State private var query = Snapshot.palette ?? ""
    @State private var chosen = 0
    @FocusState private var focused: Bool

    struct Item {
        let group: String
        let label: String
        var detail = ""
        var keys: [String] = []
        let run: () -> Void
    }

    var body: some View {
        let items = items(query)
        ZStack(alignment: .top) {
            // Anywhere else closes it.
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: close)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Space.s12) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Sessions, files and commands", text: $query)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        .onSubmit { run(items) }
                        .accessibilityLabel("Command palette")
                }
                .font(.system(size: 15))
                .padding(.horizontal, Space.s12)
                .frame(height: Height.h44)

                ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                    if i == 0 || items[i - 1].group != item.group {
                        Text(item.group).loomText(.headline).padding(EdgeInsets(top: Space.s12, leading: Space.s12, bottom: Space.s4, trailing: Space.s12))
                    }
                    row(item, on: i == chosen).onTapGesture { chosen = i; run(items) }
                }
                if items.isEmpty {
                    Text("Nothing matches “\(query)”").loomText(.footnote).padding(Space.s12)
                }
            }
            .padding(Space.s8)
            .frame(width: 560)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: Radius.lgMax, style: .continuous))
            .padding(.top, 88)
            .onKeyPress(.downArrow) { move(1, items.count) }
            .onKeyPress(.upArrow) { move(-1, items.count) }
            .onKeyPress(.escape) { close(); return .handled }
        }
        .loomText(.body)
        .onAppear { focused = true }
        .onChange(of: query) { chosen = 0 }
    }

    private func row(_ item: Item, on: Bool) -> some View {
        HStack(spacing: Space.s8) {
            Text(item.label).lineLimit(1).truncationMode(.middle).layoutPriority(1)
            if !item.detail.isEmpty { Text(item.detail).foregroundStyle(.secondary).lineLimit(1) }
            Spacer(minLength: Space.s8)
            HStack(spacing: Space.s4) { ForEach(item.keys, id: \.self) { Keycap($0) } }
        }
        .padding(.horizontal, Space.s12)
        .frame(height: 34)
        .background(on ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(on ? [.isButton, .isSelected] : .isButton)
    }

    private func move(_ by: Int, _ count: Int) -> KeyPress.Result {
        guard count > 0 else { return .ignored }
        chosen = (chosen + by + count) % count
        return .handled
    }

    private func run(_ items: [Item]) {
        guard items.indices.contains(chosen) else { return }
        let item = items[chosen]
        close()
        item.run()
    }

    private func close() { workspace.paletteShown = false }

    // MARK: What matches

    private func items(_ query: String) -> [Item] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return sessions(q) + files(q) + commands(q)
    }

    private func sessions(_ q: String) -> [Item] {
        let live = daemon.sessions.filter { !$0.archived }
        let ranked: [Session] = q.isEmpty
            ? Array(live.sorted { $0.active > $1.active }.prefix(5))
            : live.compactMap { s in Fuzzy.score(q, s.title).map { (s, $0) } }.sorted { $0.1 > $1.1 }.prefix(5).map(\.0)
        return ranked.map { s in
            let folder = daemon.folders.first { $0.id == s.folder }?.name ?? ""
            let tab = workspace.tabs.firstIndex(of: s.id).map { $0 + 2 }  // ⌘1 is the overview
            return Item(group: "Sessions", label: s.title, detail: [folder, s.state.label.lowercased()].filter { !$0.isEmpty }.joined(separator: " · "),
                        keys: tab.flatMap { $0 <= 9 ? ["⌘", "\($0)"] : nil } ?? []) { workspace.open(s.id) }
        }
    }

    /// The folder in view's files. Opening one hands it to its default app until Loom's editor lands.
    private func files(_ q: String) -> [Item] {
        guard !q.isEmpty, let folder = daemon.folders.first(where: { $0.id == workspace.folder }) ?? daemon.folders.first,
              let entries = daemon.files[folder.id]?.tree.entries else { return [] }
        let ranked = entries.lazy.filter { !$0.dir }.compactMap { e in Fuzzy.score(q, e.path).map { (e, $0) } }
        return Array(ranked).sorted { $0.1 > $1.1 }.prefix(6).map { e, _ in
            Item(group: "Files", label: e.path, detail: e.status.map(FileTree.statusName) ?? "") {
                NSWorkspace.shared.open(URL(fileURLWithPath: folder.path).appending(path: e.path))
            }
        }
    }

    private func commands(_ q: String) -> [Item] {
        var all: [Item] = []
        if !q.isEmpty {
            all.append(Item(group: "Commands", label: "Search all sessions for “\(q)”", keys: ["⇧", "⌘", "F"]) {
                workspace.query = q
                workspace.open(Workspace.search)
            })
            all.append(Item(group: "Commands", label: "New Agent", detail: "with task “\(q)”", keys: ["⌘", "N"]) {
                workspace.newAgentPrompt = q
                workspace.newAgentShown = true
            })
        }
        all += [
            Item(group: "Commands", label: "New Agent", keys: q.isEmpty ? ["⌘", "N"] : []) { workspace.newAgentShown = true },
            Item(group: "Commands", label: "Next Agent That Needs You", keys: ["⌘", "J"]) { workspace.nextNeedingYou(in: daemon.sessions) },
            Item(group: "Commands", label: "All Agents in the Folder", keys: ["⌘", "1"]) { workspace.selected = Workspace.overview },
            Item(group: "Commands", label: "Archived Sessions") { workspace.open(Workspace.archive) },
            Item(group: "Commands", label: "Open Folder…", keys: ["⌘", "O"]) { workspace.openFolder() },
        ]
        // The query-built ones always show; the rest only when they match.
        return all.filter { q.isEmpty || $0.label.contains("“") || Fuzzy.score(q, $0.label) != nil }
    }
}

/// Characters of the query, in order, anywhere in the text (case-insensitive). Runs and word starts score higher.
enum Fuzzy {
    static func score(_ query: String, _ text: String) -> Int? {
        let q = Array(query.lowercased()), t = Array(text.lowercased())
        var score = 0, ti = 0, run = 0
        for c in q where c != " " {
            var found = false
            while ti < t.count {
                defer { ti += 1 }
                if t[ti] == c {
                    let start = ti == 0 || "/._- ".contains(t[ti - 1])
                    run += 1
                    score += 1 + (start ? 8 : 0) + run * 2
                    found = true
                    break
                }
                run = 0
            }
            if !found { return nil }
        }
        return score - t.count / 8  // shorter wins a tie
    }
}
