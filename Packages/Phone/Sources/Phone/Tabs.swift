// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI

/// Where a tab can go: a session, a folder, a changed file's diff.
public enum Route: Hashable {
    case session(String)
    case folder(UInt32)
    case diff(folder: UInt32, path: String)
}

/// Goes somewhere in the tab it's called from: `go(.folder(id))`.
struct Go: Equatable {
    let to: (Route) -> Void
    func callAsFunction(_ route: Route) { to(route) }
    /// ponytail: always equal, so views reading it never redraw for it; the closures only reach stable @State.
    static func == (_: Go, _: Go) -> Bool { true }
}

extension EnvironmentValues {
    @Entry var go = Go { _ in }
}

#if os(iOS)
/// The app, once paired: the system's glass tab bar with Agents, Folders and Mac, and Search apart. A folder opens in
/// its tab; a session or a diff opens over the tabs, so the tab bar goes and comes back with the push itself rather
/// than being hidden and shown again around it.
public struct NightkiteTabs: View {
    let remote: Remote
    let forget: () -> Void

    enum Tab: Hashable { case agents, folders, mac, search }
    /// A New Agent sheet, perhaps for one folder.
    struct NewAgent: Identifiable { let id = UUID(); var folder: UInt32? }

    @State private var tab = Tab.agents
    /// Sessions and diffs, over the tabs.
    @State private var path: [Route] = []
    /// Folders, in the tab they were opened from.
    @State private var paths: [Tab: [Route]] = [:]
    @State private var newAgent: NewAgent?
    /// The session just started, opened once its sheet has gone (pushing while it slides away fights it).
    @State private var opening: String?
    @State private var query = ""

    public init(remote: Remote, forget: @escaping () -> Void) {
        self.remote = remote
        self.forget = forget
    }

    public var body: some View {
        NavigationStack(path: $path) {
            TabView(selection: $tab) {
                SwiftUI.Tab("Agents", systemImage: "bubble.left.and.text.bubble.right", value: Tab.agents) {
                    AgentsView(remote: remote, open: { go(.session($0.id)) }, newAgent: { newAgent = NewAgent() }, pairAgain: forget)
                }
                SwiftUI.Tab("Folders", systemImage: "folder", value: Tab.folders) {
                    stack(.folders) { FoldersView(remote: remote).toolbar(.hidden, for: .navigationBar) }
                }
                SwiftUI.Tab("Mac", systemImage: "laptopcomputer", value: Tab.mac) {
                    MacView(remote: remote, forget: forget)
                }
                SwiftUI.Tab(value: Tab.search, role: .search) {
                    stack(.search) { SearchView(remote: remote, query: query) }
                        .searchable(text: $query, prompt: "Sessions, folders, files")
                }
            }
            .tabBarMinimizeBehavior(.onScrollDown)
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: Route.self) { destination($0) }
        }
        .environment(\.go, Go { go($0) })
        .sheet(item: $newAgent, onDismiss: {
            if let id = opening { opening = nil; go(.session(id)) }
        }) { ask in
            NewAgentSheet(remote: remote, folder: ask.folder, started: { s in
                opening = s.id
                newAgent = nil
            }, cancel: { newAgent = nil })
            .presentationDetents([.large])
        }
    }

    /// Sessions and diffs over the tabs; a folder in its tab when there's one to go to.
    private func go(_ route: Route, in t: Tab? = nil) {
        if case .folder = route, let t { paths[t, default: []].append(route) } else { path.append(route) }
    }

    @ViewBuilder private func destination(_ route: Route) -> some View {
        switch route {
        case let .session(id): SessionView(remote: remote, id: id)
        case let .folder(id): FolderView(remote: remote, id: id, newAgent: { newAgent = NewAgent(folder: $0) })
        case let .diff(folder, path): DiffView(remote: remote, folder: folder, path: path)
        }
    }

    /// A tab's own stack, for the folders it opens.
    private func stack(_ t: Tab, @ViewBuilder root: () -> some View) -> some View {
        NavigationStack(path: Binding(get: { paths[t] ?? [] }, set: { paths[t] = $0 })) {
            root().navigationDestination(for: Route.self) { destination($0) }
        }
        .environment(\.go, Go { go($0, in: t) })
    }
}
#endif
