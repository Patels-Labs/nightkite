// SPDX-License-Identifier: Apache-2.0
import Foundation

/// GitHub's command line tool isn't there, or isn't signed in.
public enum GhNeed: String, Decodable, Sendable { case install, signIn }

/// A pull request, as a row of a list tells it (core/night-proto `Pull`).
public struct Pull: Decodable, Sendable, Equatable, Identifiable {
    public enum State: String, Decodable, Sendable { case open, draft, merged, closed }
    public enum Verdict: String, Decodable, Sendable { case approved, changes }
    public struct Checks: Decodable, Sendable, Equatable { public let passed, failed, running: Int }

    public let number: Int
    public let title: String
    public let author: String
    /// The branch it comes from; `owner:branch` from a fork.
    public let head: String
    public let base: String
    public let state: State
    @Missing public var fork: Bool
    /// When it last changed, or was merged, in Unix seconds.
    public let at: UInt64
    public let added, removed: Int
    public let checks: Checks?
    public let verdict: Verdict?
    @Missing public var conflicts: Bool
    public let merger: String?
    /// It waits on a review from you, or from a team of yours.
    @Missing public var asked: Bool
    public var id: Int { number }

    /// The list's sections, in order.
    public enum Group: String, CaseIterable, Sendable { case asked = "Needs your review", yours = "Yours", others = "Everyone else’s", merged = "Merged this week" }

    public func group(me: String) -> Group {
        state == .merged || state == .closed ? .merged : author == me ? .yours : asked ? .asked : .others
    }
}

public struct PullDetail: Decodable, Sendable, Equatable {
    public struct Commit: Decodable, Sendable, Equatable {
        public let hash, subject, author: String
        public let at: UInt64
    }

    public struct Check: Decodable, Sendable, Equatable {
        public enum State: String, Decodable, Sendable { case failed, running, passed, skipped }
        public let name: String
        public let state: State
        public let detail: String?
        public let secs: Int?
        public let url: String?
    }

    /// A comment, a review (`verdict`), or a thread on a line of the diff (`path`).
    public struct Comment: Decodable, Sendable, Equatable {
        public let author: String
        public let at: UInt64
        public let body: String
        public let verdict: Pull.Verdict?
        public let path: String?
        /// By its number after the change, or before it (`old`).
        public let line: Int?
        @Missing public var old: Bool
        /// The line has changed since, so it's no longer in the diff.
        @Missing public var outdated: Bool
        @Missing public var resolved: Bool
        public let replies: [Reply]?
        /// How many replies aren't here, in a long thread.
        public let more: Int?

        /// Whether it sits under this line of its file's diff.
        public func isOn(_ l: DiffLine) -> Bool { !outdated && l.number == line && (old ? l.sign == "-" : l.sign == "+" || l.sign == " ") }
    }

    public struct Reply: Decodable, Sendable, Equatable {
        public let author: String
        public let at: UInt64
        public let body: String
    }

    public let pull: Pull
    /// Its latest commit.
    public let hash: String
    public let opened: UInt64
    public let body: String
    /// How many it has; `log` holds the latest 100, oldest first.
    public let commits: Int
    public let log: [Commit]
    public let checks: [Check]
    public let comments: [Comment]
    /// How many older comments aren't here.
    public let earlier: Int
    /// They come after the rest, in a message of their own: nil until then.
    public var files: Files?

    public struct Files: Decodable, Sendable, Equatable {
        public let files: [ChangedFile]
        /// It changes more than these.
        public let truncated: Bool
        /// Why they can't be read.
        public let problem: String?
    }
}

/// A flag the wire leaves out when it's false.
@propertyWrapper public struct Missing: Decodable, Sendable, Equatable {
    public var wrappedValue: Bool
    public init(wrappedValue: Bool) { self.wrappedValue = wrappedValue }
    public init(from decoder: any Decoder) throws { wrappedValue = try decoder.singleValueContainer().decode(Bool.self) }
}

extension KeyedDecodingContainer {
    func decode(_: Missing.Type, forKey key: Key) throws -> Missing { try decodeIfPresent(Missing.self, forKey: key) ?? Missing(wrappedValue: false) }
}
