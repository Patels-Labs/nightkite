// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI

/// Agents: what needs you first (asks answered right here), then every folder's sessions. Tap one to open it.
public struct AgentsView: View {
    let remote: Remote
    let open: (Session) -> Void
    let newAgent: () -> Void
    /// Forgets this Mac, to pair again: offered while it can't be reached (it may have removed this iPhone).
    let pairAgain: (() -> Void)?
    @State private var following: Set<String> = []

    public init(remote: Remote, open: @escaping (Session) -> Void, newAgent: @escaping () -> Void, pairAgain: (() -> Void)? = nil) {
        self.remote = remote
        self.open = open
        self.newAgent = newAgent
        self.pairAgain = pairAgain
    }

    /// Chat sessions waiting on you: their asks are shown here, so their chats are followed.
    private var waiting: [Session] {
        remote.sessions.filter { $0.state == .needsYou && $0.chat && !$0.archived }.sorted { $0.active > $1.active }
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                header
                if case let .offline(why) = remote.link { offline(why) }
                ForEach(waiting) { s in
                    if let ask = remote.ask(in: s.id) {
                        let words = askWords(tool: ask.tool, arg: ask.arg, folder: remote.folder(s.folder)?.name)
                        AskCard(context: "\(s.title) · \(remote.name(of: s)) · \(remote.folder(s.folder)?.name ?? "")", title: ask.title, arg: words.arg) { allow in
                            await remote.answer(ask.request, allow: allow, in: s.id)
                        }
                        .transition(.opacity.combined(with: .scale(scale: 0.97)))
                    }
                }
                ForEach(remote.groups, id: \.folder.id) { g in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(g.folder.name.uppercased()).font(P.caption).foregroundStyle(P.secondary).padding(.horizontal, 16)
                        VStack(spacing: 0) {
                            ForEach(g.sessions) { s in row(s) }
                        }
                        .padding(.vertical, 4)
                        .card()
                    }
                }
                if remote.groups.isEmpty, case .online = remote.link { empty }
                Text("Screens stream only while you look at an agent. End-to-end encrypted.")
                    .font(P.foot)
                    .foregroundStyle(P.secondary)
                    .padding(.horizontal, 16)
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
            .animation(P.quick, value: waiting.map(\.id))
        }
        .background(P.ground)
        // On returning from a session too: leaving Agents for it unfollowed these.
        .onAppear { follow(waiting.map(\.id)) }
        .onChange(of: waiting.map(\.id)) { _, ids in follow(ids) }
        .onDisappear {
            for s in following { remote.unfollow(s) }
            following = []
        }
    }

    private func follow(_ ids: [String]) {
        let now = Set(ids)
        for s in now.subtracting(following) { remote.follow(s) }
        for s in following.subtracting(now) { remote.unfollow(s) }
        following = now
    }

    private var header: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Agents").font(P.title)
                Text(subtitle).font(P.sub).foregroundStyle(P.secondary)
            }
            Spacer(minLength: 0)
            Button(action: newAgent) {
                Image(systemName: "plus").font(.system(size: 18, weight: .semibold)).foregroundStyle(P.ink)
            }
            .buttonStyle(GlassCircle())
            .accessibilityLabel("New agent")
            .padding(.top, 4)
        }
        .padding(.top, 8)
    }

    private var subtitle: String {
        switch remote.link {
        case .connecting: "\(remote.macName) · connecting"
        case let .online(via): "\(remote.macName) · \(via)"
        case .offline: "\(remote.macName) · can’t reach it"
        }
    }

    private func row(_ s: Session) -> some View {
        Button { open(s) } label: {
            HStack(spacing: 12) {
                Glyph(state: s.state)
                VStack(alignment: .leading, spacing: 0) {
                    Text(s.title).font(P.body).lineLimit(1)
                    Text(remote.line(s)).font(P.sub).foregroundStyle(P.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(P.secondary)
            }
            .padding(.horizontal, 16)
            .frame(height: P.row)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(s.title), \(remote.line(s))")
    }

    private func offline(_ why: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Can’t reach \(remote.macName)").font(P.headline)
            Text(why).font(P.sub).foregroundStyle(P.secondary)
            Text("Trying again on its own.").font(P.foot).foregroundStyle(P.secondary)
            if let pairAgain {
                Button("Pair Again", action: pairAgain).buttonStyle(Capsule44()).padding(.top, 8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .card()
    }

    private var empty: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("No agents yet").font(P.headline)
            Text("Start one with +, in any folder open in Loom on your Mac.").font(P.sub).foregroundStyle(P.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .card()
    }
}
