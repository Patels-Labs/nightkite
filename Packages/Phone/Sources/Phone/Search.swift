// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI

/// Search, the search tab: sessions by name, folder, agent and what they're doing, and the files agents changed.
/// ponytail: matches what the iPhone already has. Searching inside chats stays on the Mac: the core runs one search
/// at a time, so a device's would cancel the Mac's own. Make it per connection to offer it here.
public struct SearchView: View {
    let remote: Remote
    let query: String
    @Environment(\.go) private var go

    public init(remote: Remote, query: String) {
        self.remote = remote
        self.query = query
    }

    private var words: String { query.trimmingCharacters(in: .whitespaces) }

    private var sessions: [Session] {
        remote.sessions.filter { s in
            [s.title, s.detail, remote.name(of: s), remote.folder(s.folder)?.name ?? ""].contains { $0.localizedStandardContains(words) }
        }
        .sorted { ($0.archived ? 1 : 0, -Int($0.active)) < ($1.archived ? 1 : 0, -Int($1.active)) }
    }

    private var files: [(id: String, folder: UInt32, entry: FileEntry)] {
        remote.folders.flatMap { f in (remote.files[f.id]?.changed ?? []).filter { $0.path.localizedStandardContains(words) }.map { ("\(f.id)/\($0.path)", f.id, $0) } }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                #if !os(iOS)
                Header(title: "Search")  // on the iPhone the navigation bar has it, with the field in the tab bar
                #endif
                if words.isEmpty {
                    Text("Sessions by name, folder and what they’re doing, and the files agents changed. To search inside chats, use Search on your Mac.")
                        .font(P.sub).foregroundStyle(P.secondary).padding(.horizontal, 16)
                } else if sessions.isEmpty, files.isEmpty {
                    Text("Nothing matches “\(words)”.").font(P.sub).foregroundStyle(P.secondary).padding(.horizontal, 16)
                } else {
                    if !sessions.isEmpty {
                        RowGroup("SESSIONS · \(sessions.count)") {
                            ForEach(sessions.prefix(30)) { s in SessionRow(remote: remote, session: s, folder: true) { go(.session(s.id)) } }
                        }
                    }
                    if !files.isEmpty {
                        RowGroup("FILES CHANGED · \(files.count)") {
                            ForEach(files.prefix(30), id: \.id) { f in
                                Button { go(.diff(folder: f.folder, path: f.entry.path)) } label: { FileRow(remote: remote, entry: f.entry) }.buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
        }
        .background(P.ground)
        .watchingFiles(remote, remote.folders.map(\.id))
        .navigationTitle("Search")
    }
}
