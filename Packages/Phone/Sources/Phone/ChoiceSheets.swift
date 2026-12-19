// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI

/// Model and effort, as the Mac's popover has them: each model with what it's for, effort as a segmented control with
/// what it costs. What's offered comes from the agent. Choosing changes it at once; the sheet stays for the other.
public struct ModelSheet: View {
    let info: ChatInfo
    /// Asks the Mac; false if it refused.
    let choose: (_ model: String?, _ effort: String?) async -> Bool
    let done: () -> Void
    /// What you chose, shown at once: the Mac's answer comes a moment later (or after the turn), and showing only that
    /// would send the lens back to the old choice first.
    @State private var model: String
    @State private var effort: String

    public init(info: ChatInfo, choose: @escaping (_ model: String?, _ effort: String?) async -> Bool, done: @escaping () -> Void) {
        (self.info, self.choose, self.done) = (info, choose, done)
        (_model, _effort) = (State(initialValue: info.model), State(initialValue: info.effort))
    }

    public var body: some View {
        ChoiceSheet(title: "Model", done: done) {
            if !info.models.isEmpty {
                RowGroup {
                    ForEach(info.models) { m in
                        ChoiceRow(symbol: nil, title: m.name, detail: m.detail, chosen: m.id == model) { pick(model: m.id) }
                    }
                }
            }
            if !info.efforts.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("EFFORT").font(P.caption).foregroundStyle(P.secondary).padding(.horizontal, 16).accessibilityAddTraits(.isHeader)
                    // ponytail: six segments fit a Pro Max; a smaller iPhone would truncate "Medium". Rows if that bites.
                    Picker("Effort", selection: Binding(get: { effort }, set: { pick(effort: $0) })) {
                        ForEach(info.efforts) { e in Text(e.name).tag(e.id) }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    Text("Higher effort thinks longer and uses more of your plan’s limits.")
                        .font(P.foot).foregroundStyle(P.secondary).padding(.horizontal, 16)
                }
            }
        }
        // The Mac's word is final once it comes. (Another model can have other levels, with the same one chosen.)
        .onChange(of: info.model) { _, m in model = m }
        .onChange(of: info.effort) { _, e in effort = e }
        .onChange(of: info.efforts) { effort = info.effort }
    }

    private func pick(model m: String? = nil, effort e: String? = nil) {
        let before = (model, effort)
        if let m { model = m }
        if let e { effort = e }
        Task { if await !choose(m, e) { (model, effort) = before } }
    }
}

/// The permission mode, the same way: each mode with its symbol and what it will and won't do. Choosing closes it.
public struct ModeSheet: View {
    let modes: [ChatChoice]
    let chosen: String
    let pick: (String) -> Void
    let done: () -> Void

    public init(modes: [ChatChoice], chosen: String, pick: @escaping (String) -> Void, done: @escaping () -> Void) {
        (self.modes, self.chosen, self.pick, self.done) = (modes, chosen, pick, done)
    }

    public var body: some View {
        ChoiceSheet(title: "Permission Mode", done: done) {
            RowGroup {
                ForEach(modes) { m in
                    ChoiceRow(symbol: Self.symbol(m.id, m.name), title: m.name, detail: m.detail, chosen: m.id == chosen) { pick(m.id); done() }
                }
            }
        }
    }

    /// Each mode's symbol, by what it lets the agent do (the Mac's `ModePopover.symbol`): asking, editing freely,
    /// planning, deciding for itself, skipping permission.
    static func symbol(_ id: String, _ name: String) -> String {
        let key = (id + " " + name).lowercased()
        if key.contains("bypass") || key.contains("dontask") || key.contains("yolo") || key.contains("skip") { return "exclamationmark.shield.fill" }
        if key.contains("plan") { return "list.bullet.clipboard.fill" }
        if key.contains("accept") || id.lowercased().contains("edit") { return "square.and.pencil" }
        if key.contains("auto") { return "wand.and.sparkles" }
        return "hand.raised.fill"
    }
}

/// A sheet's frame, as the session's info sheet has it: a title and a close button, then cards on the ground.
private struct ChoiceSheet<Content: View>: View {
    let title: String
    let done: () -> Void
    @ViewBuilder var content: () -> Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 8) {
                    Text(title).font(.system(size: 20, weight: .semibold)).accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    Button(action: done) { Image(systemName: "xmark").font(.system(size: 16, weight: .semibold)).foregroundStyle(.primary) }
                        .buttonStyle(GlassCircle())
                        .accessibilityLabel("Done")
                }
                content()
            }
            .padding(16)
        }
        .background(P.ground)
    }
}

/// One choice: its symbol, name and a line on what it does, a check on the chosen one.
private struct ChoiceRow: View {
    let symbol: String?
    let title: String
    let detail: String
    let chosen: Bool
    let pick: () -> Void

    var body: some View {
        Button(action: pick) {
            HStack(spacing: 12) {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 17)).foregroundStyle(chosen ? P.ink : P.secondary).frame(width: 28)
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(P.body).foregroundStyle(.primary)
                    if !detail.isEmpty { Text(detail).font(P.foot).foregroundStyle(P.secondary).fixedSize(horizontal: false, vertical: true) }
                }
                Spacer(minLength: 8)
                if chosen { Image(systemName: "checkmark").font(.system(size: 15, weight: .semibold)).foregroundStyle(P.ink) }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .frame(minHeight: P.target)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(chosen ? .isSelected : [])
    }
}
