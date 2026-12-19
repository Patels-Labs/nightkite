// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI

/// Agents, the first tab: asks first (answered right here), then what needs you, what's working, what's ready to
/// review, and what ended today. Tap one to open it; touch and hold for more.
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

    private var live: [Session] { remote.sessions.filter { !$0.archived }.sorted { $0.active > $1.active } }
    /// Chat sessions waiting on you: their asks are shown here, so their chats are followed.
    private var waiting: [Session] { live.filter { $0.state == .needsYou && $0.chat } }
    private var asks: [(session: Session, ask: (request: String, tool: String, title: String, arg: String))] {
        waiting.compactMap { s in remote.ask(in: s.id).map { (s, $0) } }
    }
    /// Waiting on you without an ask to show (a terminal's prompt, a question in its chat).
    private var needs: [Session] { live.filter { s in s.state == .needsYou && !asks.contains { $0.session.id == s.id } } }
    private var working: [Session] { live.filter { $0.state == .working || $0.state == .starting } }
    private var ready: [Session] { live.filter { $0.state == .idle } }
    /// Ended in the last day.
    private var earlier: [Session] {
        let since = UInt64(max(0, Date.now.timeIntervalSince1970 - 86_400))
        return Array(live.filter { $0.state == .ended && $0.active >= since }.prefix(5))
    }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                Header(title: "Agents", subtitle: subtitle, lock: isOnline) {
                    Button(action: newAgent) {
                        Image(systemName: "plus").font(.system(size: 18, weight: .semibold)).foregroundStyle(P.ink)
                    }
                    .buttonStyle(GlassCircle())
                    .accessibilityLabel("New agent")
                }
                if case let .offline(why) = remote.link { offline(why) }
                ForEach(asks, id: \.session.id) { s, ask in
                    let words = askWords(tool: ask.tool, arg: ask.arg, folder: remote.folder(s.folder)?.name)
                    AskCard(context: "\(s.title) · \(remote.folder(s.folder)?.name ?? remote.name(of: s))", title: ask.title, arg: words.arg) { allow in
                        await remote.answer(ask.request, allow: allow, in: s.id)
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
                }
                section("NEEDS YOU", needs)
                section("WORKING", working)
                section("READY TO REVIEW", ready)
                section("EARLIER TODAY", earlier)
                if live.isEmpty, case .online = remote.link { empty }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 24)
            .animation(P.quick, value: asks.map(\.session.id))
            .animation(P.smooth, value: live.map { "\($0.id)\($0.state)" })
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

    private var isOnline: Bool { if case .online = remote.link { true } else { false } }

    private var subtitle: String {
        switch remote.link {
        case .connecting: "\(remote.macName) · connecting"
        case let .online(via): "\(remote.macName) · \(via)"
        case .offline: "\(remote.macName) · can’t reach it"
        }
    }

    @ViewBuilder
    private func section(_ title: String, _ sessions: [Session]) -> some View {
        if !sessions.isEmpty {
            RowGroup(title) {
                ForEach(sessions) { s in
                    SessionRow(remote: remote, session: s, folder: true) { open(s) }
                }
            }
        }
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
            Text("Start one with +, in any folder open in Nightkite on your Mac.").font(P.sub).foregroundStyle(P.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .card()
    }
}

/// A tab's large title, the line under it, and its one action.
struct Header<Action: View>: View {
    let title: String
    var subtitle: String?
    /// A lock before the subtitle: the link to the Mac is up (and end-to-end encrypted).
    var lock = false
    @ViewBuilder var action: () -> Action

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(P.title).accessibilityAddTraits(.isHeader)
                if let subtitle {
                    HStack(spacing: 4) {
                        if lock { Image(systemName: "lock.fill").font(.system(size: 11, weight: .semibold)).accessibilityLabel("Encrypted") }
                        Text(subtitle)
                    }
                    .font(P.sub)
                    .foregroundStyle(P.secondary)
                }
            }
            Spacer(minLength: 0)
            action().padding(.top, 4)
        }
        .padding(.top, 8)
    }
}

extension Header where Action == EmptyView {
    init(title: String, subtitle: String? = nil) {
        self.init(title: title, subtitle: subtitle, action: { EmptyView() })
    }
}

/// A titled card of rows, as Settings groups them.
struct RowGroup<Content: View>: View {
    let title: String?
    var foot: String?
    @ViewBuilder var content: () -> Content

    init(_ title: String? = nil, foot: String? = nil, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self.foot = foot
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let title { Text(title).font(P.caption).foregroundStyle(P.secondary).padding(.horizontal, 16).accessibilityAddTraits(.isHeader) }
            VStack(spacing: 0) { content() }
                .padding(.vertical, 4)
                .card()
            if let foot { Text(foot).font(P.foot).foregroundStyle(P.secondary).padding(.horizontal, 16) }
        }
    }
}

/// One session: its state, its title, and where and what. Touch and hold to end it or switch how it shows.
struct SessionRow: View {
    let remote: Remote
    let session: Session
    /// Say which folder (on Agents and Search, not inside a folder).
    var folder = false
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                Glyph(state: session.state)
                VStack(alignment: .leading, spacing: 0) {
                    Text(session.title).font(P.body).foregroundStyle(.primary).lineLimit(1)
                    Text(line).font(P.sub).foregroundStyle(P.secondary).lineLimit(1)
                }
                Spacer(minLength: 0)
                Image(systemName: "chevron.right").font(.system(size: 13, weight: .semibold)).foregroundStyle(P.secondary)
            }
            .padding(.horizontal, 16)
            .frame(height: P.row)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button("Open", systemImage: "arrow.up.forward", action: open)
            if session.agent == .claude, session.state != .ended {
                Button(session.chat ? "Show as Terminal" : "Show as Chat", systemImage: session.chat ? "apple.terminal" : "bubble.left") {
                    Task { _ = await remote.setView(session.id, chat: !session.chat) }
                }
            }
            if session.state != .ended {
                Button("End Session", systemImage: "stop", role: .destructive) { Task { _ = await remote.end(session.id) } }
            }
        }
        .accessibilityLabel("\(session.title), \(line)")
    }

    /// "atlas-api · Claude Code · editing upload_test.rb": what it's doing in its own words while it works.
    private var line: String {
        var words = remote.line(session)
        if !session.detail.isEmpty, session.state == .working || session.state == .needsYou { words = "\(remote.name(of: session)) · \(session.detail)" }
        guard folder, let f = remote.folder(session.folder) else { return words }
        return "\(f.name) · \(words)"
    }
}
