import AppKit
import LoomKit
import Shuttle
import SwiftUI

/// A note on a line of a changed file, for the agent that changed it.
struct ReviewNote: Equatable {
    let folder: UInt32
    let path: String
    /// The session whose change it's about: the file's last editor when noted.
    let session: String?
    /// The line's number in the file now ("+", " ") or before (“-”), its sign and text: what the agent is told.
    let line: Int
    let sign: Character
    let code: String
    var text: String
}

/// The review tab: a folder's changed files by the agent that changed them, and the chosen file's diff. Click a line
/// to note it; an agent's notes go to it with Send Notes, and Ask to Commit has it commit its files.
struct ReviewView: View {
    let daemon: Daemon
    let workspace: Workspace
    let folder: Folder
    @State private var chosen: String?

    struct Group {
        let session: Session?
        var files: [FileEntry]
    }

    var body: some View {
        let changed = (daemon.files[folder.id]?.tree.entries ?? []).filter { !$0.dir && $0.status != nil }
        let groups = groups(changed)
        HStack(alignment: .top, spacing: Space.s8) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if daemon.files[folder.id] == nil {
                        ProgressView().controlSize(.small).frame(maxWidth: .infinity).accessibilityLabel("Reading changes")
                    } else if changed.isEmpty {
                        Text("Nothing to review: no changes in \(folder.name) since its last commit, or it isn’t a git repository.")
                            .loomText(.footnote).lineSpacing(4).padding(.horizontal, Space.s12)
                    }
                    ForEach(groups, id: \.session?.id) { g in
                        GroupTile(group: g, daemon: daemon, workspace: workspace, folder: folder, chosen: $chosen)
                    }
                }
                .padding(.vertical, Space.s4)
            }
            .scrollIndicators(.never)
            .frame(width: 320)
            if let chosen, let entry = changed.first(where: { $0.path == chosen }) {
                DiffPane(daemon: daemon, workspace: workspace, folder: folder, entry: entry)
            } else {
                Spacer()
            }
        }
        .padding(EdgeInsets(top: 88, leading: Space.s8, bottom: Space.s8, trailing: Space.s8))
        .onAppear { daemon.watch(folder.id) }
        .onDisappear {
            daemon.unwatch(folder.id)
            daemon.showDiff(nil)
        }
        // The first changed file until you choose; another when the chosen one is committed away.
        .onChange(of: groups.flatMap { $0.files.map(\.path) }, initial: true) { _, paths in
            if chosen.map(paths.contains) != true { chosen = paths.first }
        }
        .task(id: chosen) { daemon.showDiff(chosen.map { .init(folder: folder.id, path: $0) }) }
    }

    /// Each file under the agent that changed it last, most recently active agent first; then the rest.
    private func groups(_ changed: [FileEntry]) -> [Group] {
        var by: [String: [FileEntry]] = [:], outside: [FileEntry] = []
        for f in changed {
            if let s = f.by.last, daemon.sessions.contains(where: { $0.id == s }) { by[s, default: []].append(f) } else { outside.append(f) }
        }
        let agents = daemon.sessions.filter { by[$0.id] != nil }.sorted { $0.active > $1.active }
        return agents.map { Group(session: $0, files: by[$0.id]!) } + (outside.isEmpty ? [] : [Group(session: nil, files: outside)])
    }
}

/// An agent's changed files, with what you can ask it.
private struct GroupTile: View {
    let group: ReviewView.Group
    let daemon: Daemon
    let workspace: Workspace
    let folder: Folder
    @Binding var chosen: String?
    @State private var failure: String?

    var body: some View {
        let notes = workspace.notes.filter { n in n.folder == folder.id && n.session == group.session?.id && group.files.contains { $0.path == n.path } }
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: Space.s8) {
                if let s = group.session { SessionGlyph(state: s.state) }
                Text(group.session?.title ?? "Changed outside an agent").loomText(.headline).lineLimit(1)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, Space.s12)
            VStack(spacing: 0) {
                ForEach(group.files, id: \.path) { f in row(f, notes: notes.count { $0.path == f.path }) }
            }
            .padding(Space.s4)
            .background(Surface.tile, in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
            if let s = group.session {
                HStack(spacing: Space.s8) {
                    if !notes.isEmpty {
                        Button(notes.count == 1 ? "Send 1 Note" : "Send \(notes.count) Notes") { send(s, notesText(notes), clearing: notes) }
                            .buttonStyle(QuietCapsuleButtonStyle.small)
                    }
                    Button("Ask to Commit") { send(s, commitText, clearing: []) }
                        .buttonStyle(QuietCapsuleButtonStyle.small)
                    if let failure { Text(failure).loomText(.footnote).foregroundStyle(.red).lineLimit(1) }
                }
                .disabled(!canAsk(s))
                .help(canAsk(s) ? "Tell \(s.title) in its chat" : s.chat ? "Once \(s.title) is done" : "Ask in its terminal: open it")
                .padding(.horizontal, Space.s8)
            }
        }
    }

    private func row(_ f: FileEntry, notes: Int) -> some View {
        let name = (f.path as NSString).lastPathComponent, dir = (f.path as NSString).deletingLastPathComponent
        let others = f.by.dropLast().compactMap { id in daemon.sessions.first { $0.id == id }?.title }
        return Button { chosen = f.path } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: Space.s8) {
                    Text(f.status ?? "").font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(f.status == "C" ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary)).frame(width: 12)
                    Text(name).fontWeight(.semibold).strikethrough(f.status == "D").lineLimit(1)
                    Text(dir).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
                    Spacer(minLength: 0)
                    if notes > 0 { Image(systemName: "text.bubble").foregroundStyle(.secondary).help(notes == 1 ? "1 note" : "\(notes) notes") }
                }
                // Two agents in one file: Loom doesn't stop it, but says so.
                if !others.isEmpty { Text("Also edited by \(others.joined(separator: ", "))").loomText(.footnote).padding(.leading, 20) }
            }
            .padding(.horizontal, Space.s8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(chosen == f.path ? Color.primary.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: Radius.md - 2, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .loomText(.body)
        .accessibilityLabel("\(f.path), \(FileTree.statusName(f.status ?? ""))\(others.isEmpty ? "" : ", also edited by \(others.joined(separator: ", "))")")
        .accessibilityAddTraits(chosen == f.path ? .isSelected : [])
    }

    /// A chat between turns takes it; a terminal's agent is asked in its terminal.
    private func canAsk(_ s: Session) -> Bool { s.chat && s.state == .idle }

    private var commitText: String {
        "Please commit your changes to these files, with a clear message:\n" + group.files.map { "- \($0.path)" }.joined(separator: "\n")
    }

    private func notesText(_ notes: [ReviewNote]) -> String {
        "Review notes on your changes:\n\n" + notes.map { n in
            "\(n.path):\(n.line)\(n.sign == "-" ? " (before your change)" : "") `\(String(n.sign))\(n.code.trimmingCharacters(in: .whitespaces))`\n\(n.text)"
        }.joined(separator: "\n\n")
    }

    private func send(_ s: Session, _ text: String, clearing: [ReviewNote]) {
        failure = nil
        Task {
            if case let .error(message) = await daemon.request(.chatSend(session: s.id, text: text)) {
                failure = message
            } else {
                workspace.notes.removeAll { clearing.contains($0) }
            }
        }
    }
}

/// One file's diff: hunks of numbered lines, added in green and removed in red. Click a line to note it.
struct DiffPane: View {
    let daemon: Daemon
    let workspace: Workspace
    let folder: Folder
    let entry: FileEntry
    /// The line being noted, by sign and number: they survive the diff being fetched again.
    @State private var noting: String?
    @State private var draft = ""

    struct Line {
        let sign: Character  // "@" for a hunk header
        let number: Int
        let text: String
    }

    var body: some View {
        let shown = daemon.shownDiff.flatMap { $0.key == .init(folder: folder.id, path: entry.path) ? $0 : nil }
        let lines = Self.parse(shown?.lines ?? [])
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: Space.s8) {
                Text(entry.path).font(.system(size: 12, weight: .semibold, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                let added = lines.count { $0.sign == "+" }, removed = lines.count { $0.sign == "-" }
                if shown != nil { Text("+\(added) −\(removed)").font(.system(size: 11, design: .monospaced)).foregroundStyle(Diff.added) }
                Spacer(minLength: 0)
                if entry.status != "D" {
                    Button("Open") { NSWorkspace.shared.open(URL(fileURLWithPath: folder.path).appending(path: entry.path)) }
                        .buttonStyle(QuietCapsuleButtonStyle.small)
                }
            }
            .padding(.leading, Space.s12)
            .padding(.trailing, Space.s4)
            .frame(height: 42)
            if shown == nil {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity).accessibilityLabel("Reading the diff")
            } else if lines.isEmpty, shown?.truncated != true {
                Text("No changes to show.").loomText(.footnote).padding(Space.s12).frame(maxHeight: .infinity, alignment: .top)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                            if line.sign == "@" {
                                Text(line.text).foregroundStyle(.secondary).lineLimit(1).padding(EdgeInsets(top: i == 0 ? 0 : Space.s8, leading: 56, bottom: 2, trailing: 0))
                            } else {
                                row(line)
                                notes(line)
                                if noting == Self.key(line) { editor(line) }
                            }
                        }
                        if shown?.truncated == true { Text("The rest of the diff is too long to show.").loomText(.footnote).padding(Space.s12) }
                    }
                    .font(.system(size: 12, design: .monospaced))
                    .padding(.bottom, Space.s8)
                }
                .scrollIndicators(.automatic)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .tileSurface()
        .onChange(of: entry.path) { noting = nil }
    }

    static func key(_ line: Line) -> String { "\(line.sign)\(line.number)" }

    private func note(_ line: Line) {
        noting = Self.key(line)
        draft = workspace.notes.first { matches($0, line) }?.text ?? ""
    }

    private func row(_ line: Line) -> some View {
        HStack(spacing: 0) {
            Text(line.sign == " " ? "\(line.number)" : "\(line.sign == "-" ? "−" : "+")\(line.number)")
                .foregroundStyle(.secondary).frame(width: 44, alignment: .trailing).padding(.trailing, Space.s12)
            Text(line.text).foregroundStyle(line.sign == "+" ? Diff.added : line.sign == "-" ? Diff.removed : .primary).lineLimit(1)
            Spacer(minLength: 0)
        }
        .frame(height: 20)
        .background(line.sign == "+" ? Diff.addedFill : line.sign == "-" ? Diff.removedFill : .clear)
        .contentShape(Rectangle())
        .onTapGesture { note(line) }
        .hoverFill(radius: 0)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(line.sign == "+" ? "Added" : line.sign == "-" ? "Removed" : "Line") \(line.number): \(line.text)")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(named: "Add Note") { note(line) }
    }

    private func notes(_ line: Line) -> some View {
        ForEach(workspace.notes.filter { matches($0, line) }, id: \.text) { n in
            HStack(alignment: .firstTextBaseline, spacing: Space.s8) {
                Image(systemName: "text.bubble").foregroundStyle(.secondary)
                Text(n.text).font(.system(size: 13)).lineSpacing(4).frame(maxWidth: .infinity, alignment: .leading)
                Button { workspace.notes.removeAll { $0 == n } } label: { Image(systemName: "xmark") }
                    .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel("Remove note")
            }
            .padding(Space.s8)
            .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
            .padding(EdgeInsets(top: Space.s4, leading: 56, bottom: Space.s4, trailing: Space.s12))
        }
    }

    private func editor(_ line: Line) -> some View {
        HStack(alignment: .bottom, spacing: Space.s8) {
            TextField("A note for the agent", text: $draft, axis: .vertical)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .lineLimit(1...6)
                .onSubmit { save(line) }
                .onKeyPress(.escape) { noting = nil; return .handled }
            Button("Cancel") { noting = nil }.buttonStyle(QuietCapsuleButtonStyle.small)
            Button("Save") { save(line) }.buttonStyle(ProminentButtonStyle()).controlSize(.small)
                .disabled(draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(Space.s8)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
        .padding(EdgeInsets(top: Space.s4, leading: 56, bottom: Space.s4, trailing: Space.s12))
    }

    private func matches(_ n: ReviewNote, _ line: Line) -> Bool {
        n.folder == folder.id && n.path == entry.path && n.session == entry.by.last && n.line == line.number && n.sign == line.sign
    }

    private func save(_ line: Line) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        workspace.notes.removeAll { matches($0, line) }
        if !text.isEmpty {
            workspace.notes.append(ReviewNote(folder: folder.id, path: entry.path, session: entry.by.last, line: line.number, sign: line.sign, code: line.text, text: text))
        }
        noting = nil
    }

    /// Numbers each line from its hunk's header: removed lines by the old file, the rest by the new.
    static func parse(_ diff: [String]) -> [Line] {
        var old = 0, new = 0
        return diff.map { raw in
            if raw.hasPrefix("@@") {
                // "@@ -12,5 +12,7 @@ context"
                let parts = raw.split(separator: " ")
                old = parts.count > 1 ? Int(parts[1].dropFirst().split(separator: ",")[0]) ?? 0 : 0
                new = parts.count > 2 ? Int(parts[2].dropFirst().split(separator: ",")[0]) ?? 0 : 0
                return Line(sign: "@", number: 0, text: raw)
            }
            let sign = raw.first ?? " "
            let text = String(raw.dropFirst())
            switch sign {
            // A hunk's header names the number of its first line.
            case "-": old += 1; return Line(sign: "-", number: old - 1, text: text)
            case "+": new += 1; return Line(sign: "+", number: new - 1, text: text)
            case " ": old += 1; new += 1; return Line(sign: " ", number: new - 1, text: text)
            default: return Line(sign: "@", number: 0, text: raw)  // "\ No newline at end of file", "Binary files … differ"
            }
        }
    }
}
