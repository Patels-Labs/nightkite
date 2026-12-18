// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI

/// Where a tab can go: a session, a folder, a changed file's diff.
public enum Route: Hashable {
    case session(String)
    case folder(UInt32)
    case diff(folder: UInt32, path: String)
}

extension EnvironmentValues {
    /// Goes somewhere in the tab it's called from.
    @Entry var go: (Route) -> Void = { _ in }
}

#if os(iOS)
/// The app, once paired: the system's glass tab bar with Agents, Folders and Mac, and Search apart. Each tab keeps
/// its own place; a session, folder or diff opens in the tab you were in.
public struct LoomTabs: View {
    let remote: Remote
    let forget: () -> Void

    enum Tab: Hashable { case agents, folders, mac, search }
    /// A New Agent sheet, perhaps for one folder.
    struct NewAgent: Identifiable { let id = UUID(); var folder: UInt32? }

    @State private var tab = Tab.agents
    @State private var paths: [Tab: [Route]] = [:]
    @State private var newAgent: NewAgent?
    @State private var query = ""

    public init(remote: Remote, forget: @escaping () -> Void) {
        self.remote = remote
        self.forget = forget
    }

    public var body: some View {
        TabView(selection: $tab) {
            SwiftUI.Tab("Agents", systemImage: "bubble.left.and.text.bubble.right", value: Tab.agents) {
                stack(.agents) {
                    AgentsView(remote: remote, open: { go(.session($0.id), in: .agents) }, newAgent: { newAgent = NewAgent() }, pairAgain: forget)
                        .toolbar(.hidden, for: .navigationBar)
                }
            }
            SwiftUI.Tab("Folders", systemImage: "folder", value: Tab.folders) {
                stack(.folders) { FoldersView(remote: remote).toolbar(.hidden, for: .navigationBar) }
            }
            SwiftUI.Tab("Mac", systemImage: "laptopcomputer", value: Tab.mac) {
                stack(.mac) { MacView(remote: remote, forget: forget).toolbar(.hidden, for: .navigationBar) }
            }
            SwiftUI.Tab(value: Tab.search, role: .search) {
                stack(.search) { SearchView(remote: remote, query: query) }
                    .searchable(text: $query, prompt: "Sessions, folders, files")
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .sheet(item: $newAgent) { ask in
            NewAgentSheet(remote: remote, folder: ask.folder, started: { s in
                newAgent = nil
                go(.session(s.id), in: tab)
            }, cancel: { newAgent = nil })
            .presentationDetents([.large])
        }
    }

    private func go(_ route: Route, in tab: Tab) { paths[tab, default: []].append(route) }

    private func stack(_ t: Tab, @ViewBuilder root: () -> some View) -> some View {
        NavigationStack(path: Binding(get: { paths[t] ?? [] }, set: { paths[t] = $0 })) {
            root()
                .navigationDestination(for: Route.self) { route in
                    switch route {
                    case let .session(id): SessionView(remote: remote, id: id)
                    case let .folder(id): FolderView(remote: remote, id: id, newAgent: { newAgent = NewAgent(folder: $0) })
                    case let .diff(folder, path): DiffView(remote: remote, folder: folder, path: path)
                    }
                }
        }
        .environment(\.go) { go($0, in: t) }
    }
}
#endif
