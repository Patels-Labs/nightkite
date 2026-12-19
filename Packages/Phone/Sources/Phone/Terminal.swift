// SPDX-License-Identifier: Apache-2.0
import Shuttle
import SwiftUI

/// A session as its terminal: the Mac's own terminal, drawn at the Mac's size and fitted to the phone's width
/// (pinch to zoom; the phone never resizes it, which would reflow it on the Mac). A key row adds what the iOS
/// keyboard lacks, and a "needs you" bar answers the agent's prompt with Return or Esc.
public struct TerminalPane: View {
    let remote: Remote
    let session: Session
    @State private var zoom: CGFloat = 1
    @GestureState private var pinch: CGFloat = 1
    @State private var ctrl = false
    @State private var alt = false
    @State private var typed = KeyInput.blank
    @State private var failure: String?
    @FocusState private var typing: Bool

    public init(remote: Remote, session: Session) {
        self.remote = remote
        self.session = session
    }

    public var body: some View {
        let grid = session.terminal.flatMap { remote.grids[$0] }
        GeometryReader { geo in
            ScrollView([.horizontal, .vertical]) {
                if let grid, grid.cols > 0 {
                    screen(grid, size: fit(grid, width: geo.size.width - 24) * zoom * pinch)
                        .padding(12)
                        .frame(minWidth: geo.size.width, minHeight: geo.size.height, alignment: .topLeading)
                } else {
                    VStack(spacing: 12) {
                        Text(session.terminal == nil ? "\(session.title) isn’t running." : "Waiting for the screen…").font(P.sub).foregroundStyle(P.secondary)
                        if session.state == .ended {
                            Button("Resume") { Task { failure = await remote.resume(session.id) } }.buttonStyle(Capsule44(prominent: true)).frame(width: 160)
                        }
                        if let failure { Text(failure).font(P.foot).foregroundStyle(P.removed) }
                    }
                    .padding(24)
                    .frame(width: geo.size.width)
                }
            }
            .scrollIndicators(.never)
            .simultaneousGesture(MagnifyGesture().updating($pinch) { v, s, _ in s = v.magnification }.onEnded { v in
                zoom = min(max(zoom * v.magnification, 1), 4)
            })
        }
        .background(P.terminal)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 8) {
                if let notice = remote.notice {
                    Text(notice).font(P.foot).foregroundStyle(P.removed).padding(.horizontal, 16).padding(.vertical, 10)
                        .glassEffect(.regular, in: Capsule())
                        .transition(.opacity)
                }
                if session.state == .needsYou { needsYou }
                keys
            }
            .animation(P.quick, value: remote.notice)
            .padding(.horizontal, 12)
            .padding(.bottom, 8)
        }
        .overlay { KeyInput(text: $typed, focus: $typing, submit: { send("\r") }, typed: type) }
        .onAppear { if let t = session.terminal { remote.watch(t) } }
        .onDisappear { if let t = session.terminal { remote.unwatch(t) } }
        .onChange(of: session.terminal) { old, new in
            if let old { remote.unwatch(old) }
            if let new { remote.watch(new) }
        }
    }

    /// The font size that fits all of the Mac's columns across the phone (monospaced: 0.6 em a column).
    private func fit(_ grid: Shuttle.Grid, width: CGFloat) -> CGFloat {
        min(max(width / (CGFloat(grid.cols) * 0.6), 5), 13)
    }

    private func screen(_ grid: Shuttle.Grid, size: CGFloat) -> some View {
        // Rows past the cursor that are blank are left out, so a short screen doesn't leave a tall empty one.
        let last = max(grid.cursor.row, (0..<grid.rows).last { !grid.text(row: $0).allSatisfy { $0 == " " || $0 == "\0" } } ?? 0)
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(0...last, id: \.self) { r in
                Line(grid: grid, r: r, size: size).equatable()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel((0...last).map { grid.text(row: $0) }.joined(separator: "\n"))
    }

    /// A row, drawn again only when its cells or the cursor on it change: most frames change a few.
    private struct Line: View, Equatable {
        let grid: Shuttle.Grid
        let r: Int
        let size: CGFloat

        private nonisolated var cells: ArraySlice<Cell> { grid.cells[r * grid.cols..<(r + 1) * grid.cols] }
        private nonisolated var cursor: Int? { grid.cursorVisible && grid.cursor.row == r ? grid.cursor.col : nil }
        nonisolated static func == (a: Line, b: Line) -> Bool {
            a.r == b.r && a.size == b.size && a.grid.cols == b.grid.cols && a.cursor == b.cursor && a.cells == b.cells
        }

        var body: some View {
            Text(TerminalPane.row(grid, r))
                .font(.system(size: size, design: .monospaced))
                .lineLimit(1)
                .fixedSize()
        }
    }

    /// One row as attributed runs: its colours (the program's slots, resolved like the Mac's), bold, the cursor.
    static func row(_ g: Shuttle.Grid, _ r: Int) -> AttributedString {
        var out = AttributedString()
        var run = "", runColor: Color?, runBold = false
        func flush() {
            guard !run.isEmpty else { return }
            var a = AttributedString(run)
            if let runColor { a.foregroundColor = runColor }
            if runBold { a.inlinePresentationIntent = .stronglyEmphasized }
            out += a
            run = ""
        }
        for c in 0..<g.cols {
            let cell = g.cells[r * g.cols + c]
            if cell.flags & Cell.Flag.wideSpacer != 0 { continue }
            let cursor = g.cursorVisible && g.cursor == (c, r)
            let color = cursor ? P.ink : color(cell)
            let bold = cell.flags & Cell.Flag.bold != 0
            if color != runColor || bold != runBold { flush(); runColor = color; runBold = bold }
            run.append(cursor ? "▍" : Character(Unicode.Scalar(cell.ch).map { $0 == "\0" ? " " : $0 } ?? " "))
        }
        flush()
        return out
    }

    private static func color(_ c: Cell) -> Color? {
        if c.flags & Cell.Flag.fgRGB != 0 { return Color(red: Double(c.fg.0) / 255, green: Double(c.fg.1) / 255, blue: Double(c.fg.2) / 255) }
        guard c.flags & Cell.Flag.fgIndexed != 0 else { return c.flags & Cell.Flag.dim != 0 ? P.secondary : nil }
        let i = Int(c.fg.0)
        let hues: [Color] = [.red, .green, .yellow, .blue, .purple, .cyan]
        switch i {
        case 0, 8: return P.secondary
        case 1...6: return hues[i - 1]
        case 9...14: return hues[i - 9]
        case 7, 15: return nil
        case 16..<232:
            let level: [Double] = [0, 95, 135, 175, 215, 255]
            let n = i - 16
            return Color(red: level[n / 36] / 255, green: level[n / 6 % 6] / 255, blue: level[n % 6] / 255)
        default:
            let v = Double(8 + (i - 232) * 10) / 255
            return Color(white: v)
        }
    }

    private var needsYou: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("\(remote.name(of: session)) needs you").font(P.headline)
                if !session.detail.isEmpty { Text(session.detail).font(P.foot).foregroundStyle(P.secondary).lineLimit(2) }
            }
            .padding(.horizontal, 4)
            HStack(spacing: 8) {
                Button("Deny") { send("\u{1b}") }.buttonStyle(Capsule44())
                Button("Allow") { send("\r") }.buttonStyle(Capsule44(prominent: true))
            }
        }
        .padding(12)
        .glassEffect(.regular, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .transition(.opacity.combined(with: .offset(y: 8)))
    }

    private var keys: some View {
        HStack(spacing: 4) {
            ScrollView(.horizontal) {
                HStack(spacing: 4) {
                    key("esc", label: "Escape") { press("\u{1b}") }
                    key("^C", label: "Control C") { press("\u{03}") }
                    key("tab", label: "Tab") { press("\t") }
                    latch("ctrl", label: "Control", on: $ctrl)
                    latch("⌥", label: "Option", on: $alt)
                    arrow("chevron.left", "Left arrow", "D")
                    arrow("chevron.up", "Up arrow", "A")
                    arrow("chevron.down", "Down arrow", "B")
                    arrow("chevron.right", "Right arrow", "C")
                }
            }
            .scrollIndicators(.never)
            Button { typing.toggle() } label: {
                Image(systemName: typing ? "keyboard.chevron.compact.down" : "keyboard").font(.system(size: 17)).foregroundStyle(.white)
                    .frame(width: P.target, height: P.target).background(P.ink, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(typing ? "Hide keyboard" : "Show keyboard")
        }
        .padding(.horizontal, 6)
        .frame(height: 56)
        .glassEffect(.regular, in: Capsule())
    }

    private func key(_ title: String, label: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title).font(P.monoSmall.weight(.medium)).frame(width: P.target, height: P.target).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func latch(_ title: String, label: String, on: Binding<Bool>) -> some View {
        Button { on.wrappedValue.toggle() } label: {
            Text(title).font(P.monoSmall.weight(.medium)).foregroundStyle(on.wrappedValue ? P.ink : .primary)
                .frame(width: P.target, height: P.target)
                .background(on.wrappedValue ? P.ink.opacity(0.18) : .clear, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityAddTraits(on.wrappedValue ? .isSelected : [])
    }

    private func arrow(_ symbol: String, _ label: String, _ code: String) -> some View {
        Button { press("\u{1b}[" + code) } label: {
            Image(systemName: symbol).font(.system(size: 15, weight: .medium)).frame(width: P.target, height: P.target).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    /// A key from the row: ⌥ still sends Esc first; either latch is used up by it.
    private func press(_ s: String) {
        send(alt ? "\u{1b}" + s : s)
        ctrl = false
        alt = false
    }

    /// What the keyboard typed, through the latches: Ctrl makes a control character, ⌥ sends Esc first. A newline
    /// (pasted or dictated) is Return, as in a terminal.
    private func type(_ s: String) {
        var out = ""
        for ch in s.replacingOccurrences(of: "\r\n", with: "\r").replacingOccurrences(of: "\n", with: "\r") {
            if ctrl, let a = ch.asciiValue, ch.isLetter || "@[\\]^_".contains(ch) {
                out.unicodeScalars.append(Unicode.Scalar(a & 0x1F))
                ctrl = false
            } else {
                out.append(ch)
            }
        }
        if alt { out = "\u{1b}" + out; alt = false }
        send(out)
    }

    private func send(_ s: String) {
        guard let t = session.terminal else { return }
        remote.input(Data(s.utf8), to: t)
    }
}

/// The keyboard, typing straight into the terminal ("live"). A hidden field keeps one invisible character so the
/// delete key always has something to delete; each change becomes keystrokes.
struct KeyInput: View {
    static let blank = "\u{200B}"
    @Binding var text: String
    var focus: FocusState<Bool>.Binding
    let submit: () -> Void
    let typed: (String) -> Void

    var body: some View {
        TextField("", text: $text)
            .focused(focus)
            .autocorrectionDisabled()
            #if os(iOS)
            .textInputAutocapitalization(.never)
            .keyboardType(.asciiCapable)
            #endif
            .onSubmit {
                submit()
                focus.wrappedValue = true
            }
            .onChange(of: text) { _, now in
                guard now != Self.blank else { return }
                if now.hasPrefix(Self.blank) {
                    typed(String(now.dropFirst()))
                } else {
                    typed(String(repeating: "\u{7f}", count: max(1, Self.blank.count - now.count)))
                }
                text = Self.blank
            }
            .frame(width: 1, height: 1)
            .opacity(0.01)
            .accessibilityHidden(true)
    }
}
