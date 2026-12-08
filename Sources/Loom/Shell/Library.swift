import LoomKit
import Shuttle
import SwiftUI

/// The search tab: every session that mentions what's typed in the sidebar's field, archived ones too, by folder.
struct SearchView: View {
    let daemon: Daemon
    let workspace: Workspace

    var body: some View {
        let key = workspace.searchKey
        let answer = daemon.found.flatMap { $0.key == key ? $0.hits : nil }  // nil: still looking
        let groups = groups(answer ?? [])
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: Space.s8) {
                    Picker("Sessions", selection: Binding(get: { workspace.searchArchived }, set: { workspace.searchArchived = $0 })) {
                        Text("All").tag(Bool?.none)
                        Text("Active").tag(Bool?.some(false))
                        Text("Archived").tag(Bool?.some(true))
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .fixedSize()
                    Spacer(minLength: 0)
                    if answer != nil, !key.query.isEmpty { Text(results(groups)).loomText(.footnote) }
                }
                if key.query.isEmpty {
                    note("Type in the sidebar’s search field to look through every session, archived ones too.")
                } else if answer == nil {
                    ProgressView().controlSize(.small).frame(maxWidth: .infinity).accessibilityLabel("Searching")
                } else if groups.isEmpty {
                    note("Nothing in \(key.archived == nil ? "any session" : key.archived == true ? "the archive" : "active sessions") mentions “\(key.query)”.")
                }
                ForEach(groups, id: \.folder.id) { g in
                    TileGroup(title: g.folder.name) {
                        ForEach(g.rows, id: \.session.id) { row in
                            HitRow(session: row.session, hit: row.hit) { open(row.session) }
                        }
                    }
                }
            }
            .frame(width: 760)
            .padding(.vertical, Space.s12)
            .frame(maxWidth: .infinity)
            .padding(.top, 88)
        }
        .scrollIndicators(.never)
        .task(id: key) {
            guard !key.query.isEmpty, daemon.found?.key != key else { return }
            guard (try? await Task.sleep(for: .milliseconds(200))) != nil else { return }  // once typing pauses
            daemon.search(key)
        }
    }

    struct Row { let session: Session; let hit: SearchHit }
    struct Found { let folder: Folder; let rows: [Row] }

    private func groups(_ hits: [SearchHit]) -> [Found] {
        var rows: [Row] = []
        for hit in hits {
            if let s = daemon.sessions.first(where: { $0.id == hit.session }) { rows.append(Row(session: s, hit: hit)) }
        }
        return daemon.folders.compactMap { f in
            let mine = rows.filter { $0.session.folder == f.id }
            return mine.isEmpty ? nil : Found(folder: f, rows: mine)
        }
    }

    private func results(_ groups: [Found]) -> String {
        let n = groups.reduce(0) { $0 + $1.rows.count }
        return n == 1 ? "1 result" : "\(n) results"
    }

    /// An archived session comes back out of the archive when you open it.
    private func open(_ s: Session) {
        if s.archived {
            Task {
                if case .sessionChanged = await daemon.request(.updateSession(id: s.id, archived: false)) { workspace.open(s.id) }
            }
        } else {
            workspace.open(s.id)
        }
    }
}

private struct HitRow: View {
    let session: Session
    let hit: SearchHit
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            VStack(alignment: .leading, spacing: Space.s4) {
                HStack(alignment: .firstTextBaseline, spacing: Space.s8) {
                    Text(session.title).fontWeight(.semibold)
                    Text(meta).font(.system(size: 11)).foregroundStyle(.secondary)
                }
                .lineLimit(1)
                if !hit.hit.isEmpty { Text(snippet).lineSpacing(4).lineLimit(2) }
            }
            .loomText(.body)
            .padding(.horizontal, Space.s12)
            .padding(.vertical, Space.s8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .hoverFill(radius: Radius.md)
        .accessibilityLabel("\(session.title), \(meta)\(hit.hit.isEmpty ? "" : ": \(hit.before)\(hit.hit)\(hit.after)")")
    }

    private var meta: String {
        ([session.agent.name, Date(timeIntervalSince1970: TimeInterval(session.active)).loomDay] + (session.archived ? ["archived"] : [])).joined(separator: " · ")
    }

    /// The words around the match, quiet; the match itself in ink on paper.
    private var snippet: AttributedString {
        var before = AttributedString(hit.before), match = AttributedString(hit.hit), after = AttributedString(hit.after)
        before.foregroundColor = .secondary
        after.foregroundColor = .secondary
        match.backgroundColor = Ink.ink.color.opacity(0.12)
        return before + match + after
    }
}

/// The archive tab: sessions out of the way after a week without activity, by the month they were last active.
struct ArchiveView: View {
    let daemon: Daemon
    let workspace: Workspace
    @State private var deleting: Session?

    var body: some View {
        let months = months
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if months.isEmpty { note("No archived sessions.") }
                ForEach(months, id: \.title) { m in
                    TileGroup(title: m.title) {
                        ForEach(m.sessions) { s in row(s) }
                    }
                }
                note("Sessions move here after 7 days without activity, and stay searchable. Loom never deletes a session unless you do.")
            }
            .frame(width: 760)
            .padding(.vertical, Space.s12)
            .frame(maxWidth: .infinity)
            .padding(.top, 88)
        }
        .scrollIndicators(.never)
        .confirmationDialog("Delete “\(deleting?.title ?? "")”?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                            presenting: deleting) { s in
            Button("Delete", role: .destructive) { Task { await daemon.request(.deleteSession(id: s.id)) } }
        } message: { _ in
            Text("Loom forgets the session. The agent’s own saved conversation stays where the agent keeps it.")
        }
    }

    private func row(_ s: Session) -> some View {
        HStack(spacing: Space.s8) {
            SessionGlyph(state: s.state)
            VStack(alignment: .leading, spacing: 0) {
                Text(s.title)
                Text(meta(s)).font(.system(size: 11)).foregroundStyle(.secondary)
            }
            .lineLimit(1)
            Spacer(minLength: 0)
            Button("Restore") {
                Task {
                    if case .sessionChanged = await daemon.request(.updateSession(id: s.id, archived: false)) { workspace.open(s.id) }
                }
            }
            .buttonStyle(QuietCapsuleButtonStyle.small)
            .accessibilityLabel("Restore \(s.title)")
            Button("Delete…") { deleting = s }
                .buttonStyle(QuietCapsuleButtonStyle.small)
                .accessibilityLabel("Delete \(s.title)")
        }
        .loomText(.body)
        .padding(.leading, Space.s12)
        .padding(.trailing, Space.s8)
        .frame(height: 42)
    }

    private func meta(_ s: Session) -> String {
        let folder = daemon.folders.first { $0.id == s.folder }?.name
        return [folder, s.agent.name, "last active " + Date(timeIntervalSince1970: TimeInterval(s.active)).loomDay].compactMap { $0 }.joined(separator: " · ")
    }

    private var months: [(title: String, sessions: [Session])] {
        let archived = daemon.sessions.filter(\.archived).sorted { $0.active > $1.active }
        var out: [(title: String, sessions: [Session])] = []
        for s in archived {
            let date = Date(timeIntervalSince1970: TimeInterval(s.active))
            let sameYear = Calendar.current.isDate(date, equalTo: .now, toGranularity: .year)
            let title = date.formatted(sameYear ? .dateTime.month(.wide) : .dateTime.month(.wide).year())
            if out.last?.title == title { out[out.count - 1].sessions.append(s) } else { out.append((title, [s])) }
        }
        return out
    }
}

/// A heading over a tile of rows.
private struct TileGroup<Content: View>: View {
    let title: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).loomText(.headline).padding(.horizontal, Space.s12)
            VStack(spacing: 0) { content }
                .padding(.vertical, Space.s4)
                .background(Surface.tile, in: RoundedRectangle(cornerRadius: Radius.md, style: .continuous))
        }
    }
}

@MainActor private func note(_ text: String) -> some View {
    Text(text).loomText(.footnote).lineSpacing(4).padding(.horizontal, Space.s12)
}

extension Date {
    /// "today", "yesterday", "Nov 30".
    var loomDay: String {
        if Calendar.current.isDateInToday(self) { return "today" }
        if Calendar.current.isDateInYesterday(self) { return "yesterday" }
        return formatted(.dateTime.month(.abbreviated).day())
    }
}
