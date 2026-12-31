// SPDX-License-Identifier: Apache-2.0
import AppKit
import NightKit
import Shuttle
import SwiftUI

/// The command palette (⌘K, or the keymap's quick open): one field for everything. Sessions, the folder's files and commands that match what you type; ↑↓ to choose,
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
        let chosen = min(chosen, max(items.count - 1, 0))  // the list can shrink under it
        ZStack(alignment: .top) {
            // Anywhere else closes it.
            Color.clear.contentShape(Rectangle()).onTapGesture(perform: close)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Space.s12) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary).accessibilityHidden(true)
                    TextField("Sessions, files and commands", text: $query)
                        .textFieldStyle(.plain)
                        .focused($focused)
                        .onSubmit { run(items, chosen) }
                        // On the field itself, or its editor takes them first.
                        .onKeyPress(.downArrow) { move(chosen, 1, items.count) }
                        .onKeyPress(.upArrow) { move(chosen, -1, items.count) }
                        .onKeyPress(.escape) { close(); return .handled }
                        .accessibilityLabel("Command palette")
                }
                .font(.system(size: 15))
                .padding(.horizontal, Space.s12)
                .frame(height: Height.h44)

                ScrollViewReader { scroll in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 0) {
                            ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                                if i == 0 || items[i - 1].group != item.group {
                                    Text(item.group).nightText(.headline).padding(EdgeInsets(top: Space.s12, leading: Space.s12, bottom: Space.s4, trailing: Space.s12))
                                }
                                row(item, on: i == chosen).id(i).onTapGesture { run(items, i) }.accessibilityAction { run(items, i) }
                            }
                        }
                    }
                    .scrollIndicators(.never)
                    .frame(maxHeight: 380)
                    .fixedSize(horizontal: false, vertical: true)
                    .onChange(of: chosen) { scroll.scrollTo(chosen) }
                }
                if items.isEmpty {
                    Text("Nothing matches “\(query)”").nightText(.footnote).padding(Space.s12)
                }
            }
            .padding(Space.s8)
            .frame(width: 560)
            .glassEffect(.regular, in: RoundedRectangle(cornerRadius: Radius.lgMax, style: .continuous))
            .padding(.top, 88)
            .accessibilityAddTraits(.isModal)
        }
        .nightText(.body)
        .onAppear { focused = true }
        .onChange(of: query) { self.chosen = 0 }
        // The keyboard stays in the field, so the row Return would run is said.
        .onChange(of: items.indices.contains(chosen) ? items[chosen].label : "") { _, now in announce(now.isEmpty ? "Nothing matches" : now) }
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

    private func move(_ from: Int, _ by: Int, _ count: Int) -> KeyPress.Result {
        guard count > 0 else { return .ignored }
        chosen = (from + by + count) % count
        return .handled
    }

    private func run(_ items: [Item], _ i: Int) {
        guard items.indices.contains(i) else { return }
        let item = items[i]
        close()
        item.run()
    }

    private func close() { workspace.paletteShown = false }

    /// With no folder there's nowhere to start one: open a folder first.
    private func newAgent(_ task: String?) {
        guard !daemon.folders.isEmpty else { return workspace.openFolder() }
        workspace.newAgentShown = true
        workspace.newAgentPrompt = task
    }

    // MARK: What matches

    private func items(_ query: String) -> [Item] {
        let q = query.trimmingCharacters(in: .whitespaces)
        // Files last: ↩ on a typed query shouldn't open some file in another app before "Search…".
        return sessions(q) + commands(q) + files(q)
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

    /// The folder in view's files, each opening in a tab.
    private func files(_ q: String) -> [Item] {
        guard !q.isEmpty, let folder = daemon.folders.first(where: { $0.id == workspace.folder }) ?? daemon.folders.first,
              let entries = daemon.files[folder.id]?.tree.entries else { return [] }
        let ranked = entries.lazy.filter { !$0.dir }.compactMap { e in Fuzzy.score(q, e.path).map { (e, $0) } }
        return Array(ranked).sorted { $0.1 > $1.1 }.prefix(6).map { e, _ in
            Item(group: "Files", label: e.path, detail: e.status.map(FileTree.statusName) ?? "") {
                workspace.openFile(folder.id, e.path)
            }
        }
    }

    private func commands(_ q: String) -> [Item] {
        func k(_ c: Keymap.Command) -> [String] { Shortcuts.shared.keys(c).caps }
        var all: [Item] = []
        if !q.isEmpty {
            all.append(Item(group: "Commands", label: "Search all sessions for “\(q)”", keys: k(.search)) {
                workspace.query = q
                workspace.open(Workspace.search)
            })
            all.append(Item(group: "Commands", label: "New Agent", detail: "with task “\(q)”", keys: k(.newAgent)) { newAgent(q) })
        } else {
            all.append(Item(group: "Commands", label: "New Agent", keys: k(.newAgent)) { newAgent(nil) })
        }
        all += [
            Item(group: "Commands", label: "Next Agent That Needs You", keys: k(.nextNeedingYou)) { workspace.nextNeedingYou(in: daemon.sessions) },
            Item(group: "Commands", label: "All Agents in the Folder", keys: ["⌘", "1"]) { workspace.showOverview(.agents) },
            Item(group: "Commands", label: "Commit History") { workspace.showOverview(.history) },
            Item(group: "Commands", label: "Pull Requests") { workspace.showOverview(.pulls) },
            Item(group: "Commands", label: "Review Changes", keys: k(.review)) { workspace.open(Workspace.review) },
            Item(group: "Commands", label: "Archived Sessions") { workspace.open(Workspace.archive) },
            Item(group: "Commands", label: "Open Folder…", keys: k(.openFolder)) { workspace.openFolder() },
        ]
        // The query-built ones always show; the rest only when they match.
        return all.filter { q.isEmpty || $0.label.contains("“") || Fuzzy.score(q, $0.label) != nil }
    }
}

/// Characters of the query, in order, anywhere in the text (case-insensitive). Runs and word starts score higher.
enum Fuzzy {
    static func score(_ query: String, _ text: String) -> Int? {
        var t = text.lowercased().unicodeScalars.makeIterator()
        var score = 0, run = 0, count = 0
        var prev: Unicode.Scalar = "/"  // the text's start counts as a word start
        for c in query.lowercased().unicodeScalars where c != " " {
            var found = false
            while let x = t.next() {
                count += 1
                defer { prev = x }
                if x == c {
                    run += 1
                    score += 1 + ("/._- ".unicodeScalars.contains(prev) ? 8 : 0) + run * 2
                    found = true
                    break
                }
                run = 0
            }
            if !found { return nil }
        }
        while t.next() != nil { count += 1 }
        return score - count / 8  // shorter wins a tie
    }
}
