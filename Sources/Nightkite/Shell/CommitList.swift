// SPDX-License-Identifier: Apache-2.0
import AppKit
import NightKit
import Shuttle
import SwiftUI

/// History's rows. A table that reuses its rows, each drawn in one go: as SwiftUI views they took 26 ms a frame to
/// scroll fast through a long history, and a 120 Hz screen leaves 8.
struct CommitList: NSViewRepresentable {
    let graph: CommitGraph
    /// Changes when the commits do.
    let tips: String
    let more: Bool
    let chosen: Int?
    /// Only so that it draws again when the accent is picked.
    let accent: String
    let choose: (Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let table = context.coordinator.table, scroll = NSScrollView()
        scroll.documentView = table
        scroll.drawsBackground = false
        scroll.automaticallyAdjustsContentInsets = false  // the title bar is well above
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(table, selector: #selector(Table.scrolled), name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) { context.coordinator.show(self) }

    @MainActor final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let table = Table()
        private var list: CommitList
        /// What the chosen merge brought in.
        private var brought: Set<Int> = []
        private var shown = false

        init(_ list: CommitList) {
            self.list = list
            super.init()
            let column = NSTableColumn()
            column.resizingMask = .autoresizingMask
            table.addTableColumn(column)
            table.headerView = nil
            table.style = .plain
            table.backgroundColor = .clear
            table.selectionHighlightStyle = .none  // the rows draw it
            table.intercellSpacing = .zero
            table.rowHeight = CommitCell.height
            table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
            table.setAccessibilityLabel("Commits")
            table.dataSource = self
            table.delegate = self
        }

        func show(_ new: CommitList) {
            let old = list, first = !shown
            (list, shown) = (new, true)
            if first || old.chosen != new.chosen || old.tips != new.tips { brought = new.chosen.map { new.graph.brought(by: $0).rows } ?? [] }
            if first || old.tips != new.tips || old.more != new.more {
                table.reloadData()
            } else if old.chosen != new.chosen || old.accent != new.accent {
                table.enumerateAvailableRowViews { row, i in (row.view(atColumn: 0) as? CommitCell)?.show(self.look(i), redraw: old.accent != new.accent) }
            }
            if table.selectedRow != new.chosen ?? -1 {
                table.selectRowIndexes(new.chosen.map { [$0] } ?? [], byExtendingSelection: false)
            }
            guard let row = new.chosen, first || old.chosen != row, first || old.tips == new.tips else { return }
            // Only as far as it takes, and once the list has its size: before that, that would be all the way.
            if table.visibleRect.height > 2 * CommitCell.height { return table.scrollRowToVisible(row) }
            DispatchQueue.main.async { [table] in
                table.window?.layoutIfNeeded()
                table.scrollRowToVisible(row)
            }
        }

        private func look(_ row: Int) -> CommitCell.Look {
            .init(graph: list.graph, tips: list.tips, row: row, chosen: row == list.chosen, brought: brought.contains(row), lighting: !brought.isEmpty,
                  lit: list.graph.crossing[row].filter { i in
                      let e = list.graph.edges[i]
                      return brought.contains(e.child) || e.child == list.chosen && e.merged && !brought.isEmpty
                  })
        }

        func numberOfRows(in _: NSTableView) -> Int { list.graph.commits.count + (list.more ? 1 : 0) }

        func tableView(_ table: NSTableView, viewFor _: NSTableColumn?, row: Int) -> NSView? {
            guard list.graph.commits.indices.contains(row) else {
                let end = NSTextField(labelWithString: "Older commits aren’t shown: these are the latest \(list.graph.commits.count.formatted()).")
                end.font = .systemFont(ofSize: NightFont.footnote.size)
                end.textColor = .secondaryLabelColor
                end.alignment = .center
                return end
            }
            let cell = table.makeView(withIdentifier: CommitCell.id, owner: nil) as? CommitCell ?? CommitCell()
            cell.choose = { [weak self] in self?.list.choose($0) }
            cell.hovering = row == self.table.hovered
            cell.show(look(row), fresh: true)
            return cell
        }

        func tableView(_: NSTableView, shouldSelectRow row: Int) -> Bool { list.graph.commits.indices.contains(row) }

        func tableViewSelectionDidChange(_: Notification) {
            if table.selectedRow >= 0, table.selectedRow != list.chosen { list.choose(table.selectedRow) }
        }
    }

    /// Leaves the keys to `HistoryView`, and follows the pointer, also as rows pass under it.
    final class Table: NSTableView {
        private(set) var hovered = -1

        override var acceptsFirstResponder: Bool { false }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            trackingAreas.filter { $0.owner === self && $0.options.contains(.mouseMoved) }.forEach(removeTrackingArea)
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self))
        }

        override func mouseMoved(with event: NSEvent) { hover(row(at: convert(event.locationInWindow, from: nil))) }
        override func mouseExited(with event: NSEvent) { hover(-1) }

        @objc func scrolled() {
            guard hovered >= 0, let window else { return }
            hover(row(at: convert(window.mouseLocationOutsideOfEventStream, from: nil)))
        }

        private func hover(_ row: Int) {
            guard row != hovered else { return }
            let old = hovered
            hovered = row
            for r in [old, row] where r >= 0 { cell(r)?.hovering = r == row }
        }

        private func cell(_ row: Int) -> CommitCell? {
            row >= 0 && row < numberOfRows ? view(atColumn: 0, row: row, makeIfNecessary: false) as? CommitCell : nil
        }

        /// Its own, as the table's would outline the row it's for.
        override func menu(for event: NSEvent) -> NSMenu? { cell(row(at: convert(event.locationInWindow, from: nil)))?.menu() }
    }
}

/// A commit's row: its piece of the graph, its branches and tags, what it says, who made it and when.
final class CommitCell: NSView {
    struct Look {
        let graph: CommitGraph
        let tips: String
        let row: Int
        let chosen: Bool
        /// The chosen merge brought it in.
        let brought: Bool
        /// The chosen merge brought something in, so what it didn't bring steps back.
        let lighting: Bool
        /// The lines through this row that the chosen merge brought in.
        let lit: [Int]
        var commit: Commit { graph.commits[row] }

        func same(_ o: Look) -> Bool { tips == o.tips && row == o.row && chosen == o.chosen && brought == o.brought && lighting == o.lighting && lit == o.lit }
    }

    static let id = NSUserInterfaceItemIdentifier("commit")
    static let height: CGFloat = 32
    private static let bend: CGFloat = 28
    /// ponytail: lanes past the tenth share its place, so a repository with hundreds of open branches keeps its words on
    /// screen; scroll the graph sideways if people need to tell those apart.
    private static let most = 10

    var choose: (Int) -> Void = { _ in }
    var hovering = false { didSet { if hovering != oldValue { fade(.snap) } } }
    private var look: Look?

    init() {
        super.init(frame: .zero)
        identifier = Self.id
        wantsLayer = true
        clipsToBounds = true
        layerContentsRedrawPolicy = .duringViewResize
    }

    @available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    /// `fresh`: it's a row coming into view, so nothing fades.
    func show(_ new: Look, fresh: Bool = false, redraw: Bool = false) {
        if let look, look.same(new), !redraw, !fresh { return }
        look = new
        if fresh {
            layer?.removeAllAnimations()
            needsDisplay = true
            tips()
        } else {
            fade(.quick)
        }
    }

    /// Cross-fades to how it now looks.
    private func fade(_ motion: Motion) {
        needsDisplay = true
        guard window != nil else { return }
        let t = CATransition()
        t.type = .fade
        t.duration = motion.spec.duration
        layer?.add(t, forKey: "fade")
    }

    override var isFlipped: Bool { true }
    override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); needsDisplay = true }

    // MARK: Drawing

    /// The colours branches take turns with, after the main branch's, which is the accent: the Mac's own, so they suit both
    /// appearances. Without the accent's, and without red and pink, which say something was removed.
    private static func color(_ i: Int) -> NSColor {
        guard i > 0 else { return Ink.ink.nsColor() }
        let accent = Ink.choices.first { $0.id == Ink.current }?.color
        let all: [NSColor] = [.systemOrange, .systemPurple, .systemGreen, .systemTeal, .systemBlue].filter { $0 != accent }
        return all[(i - 1) % CommitGraph.hues]
    }

    private static func x(_ lane: Int) -> CGFloat { 14 + 18 * CGFloat(min(lane, most - 1)) }

    private static func text(_ s: String, _ size: CGFloat, _ weight: NSFont.Weight = .regular, _ color: NSColor = .labelColor, mono: Bool = false, digits: Bool = false,
                             cut: NSLineBreakMode = .byTruncatingTail, align: NSTextAlignment = .left) -> NSAttributedString {
        let p = NSMutableParagraphStyle()
        (p.lineBreakMode, p.alignment) = (cut, align)
        let font: NSFont = mono ? .monospacedSystemFont(ofSize: size, weight: weight) : digits ? .monospacedDigitSystemFont(ofSize: size, weight: weight) : .systemFont(ofSize: size, weight: weight)
        return NSAttributedString(string: s, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: p])
    }

    private func put(_ s: NSAttributedString, x: CGFloat, width: CGFloat) {
        guard width > 0 else { return }
        let h = ceil(s.size().height)
        s.draw(with: NSRect(x: x, y: ((Self.height - h) / 2).rounded(), width: width, height: h), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    /// Where the tags go, and the words after them.
    private func tags(_ look: Look) -> (tags: [(ref: GitRef, text: NSAttributedString, box: NSRect)], more: (text: NSAttributedString, box: NSRect)?, words: CGFloat) {
        let refs = look.commit.shownRefs
        var x = max(64, Self.x(look.graph.width - 1) + 14)
        let tags = refs.prefix(3).map { ref in
            let text = Self.text(ref.name, 11, ref.head ? .semibold : .regular, mono: true, cut: .byTruncatingMiddle)
            let box = NSRect(x: x, y: 6, width: min(200, ceil(text.size().width) + 29), height: 20)
            x = box.maxX + Space.s8
            return (ref, text, box)
        }
        guard refs.count > 3 else { return (tags, nil, x) }
        let more = Self.text("+\(refs.count - 3)", NightFont.footnote.size, .regular, .secondaryLabelColor)
        let box = NSRect(x: x, y: 6, width: ceil(more.size().width) + 1, height: 20)
        return (tags, (more, box), box.maxX + Space.s8)
    }

    /// Whole names, for the tags that are cut short or left out.
    private func tips() {
        removeAllToolTips()
        guard let look, !look.commit.refs.isEmpty else { return }
        let t = tags(look)
        for tag in t.tags { addToolTip(tag.box, owner: (tag.ref.head ? "\(tag.ref.name), checked out" : tag.ref.name) as NSString, userData: nil) }
        if let more = t.more { addToolTip(more.box, owner: look.commit.shownRefs.dropFirst(3).map(\.name).joined(separator: ", ") as NSString, userData: nil) }
    }

    override func draw(_: NSRect) {
        guard let look else { return }
        let c = look.commit
        if look.chosen || hovering {
            NSColor.labelColor.withAlphaComponent((look.chosen ? 0.1 : 0) + (hovering ? 0.06 : 0)).setFill()
            NSBezierPath(cgPath: RoundedRectangle(cornerRadius: Radius.smMax, style: .continuous).path(in: bounds).cgPath).fill()
        }
        lines(look)

        let t = tags(look)
        for (ref, text, box) in t.tags {
            // A branch has its line's colour; a tag has none.
            let color = ref.kind == .tag ? NSColor.labelColor : Self.color(look.graph.colors[look.row])
            color.withAlphaComponent(ref.kind == .tag ? 0.08 : 0.16).setFill()
            NSBezierPath(roundedRect: box, xRadius: 10, yRadius: 10).fill()
            if let glyph = NSImage(systemSymbolName: ref.kind == .tag ? "tag" : "arrow.triangle.branch", accessibilityDescription: nil)?
                .withSymbolConfiguration(.init(pointSize: 9, weight: .regular).applying(.init(paletteColors: [ref.kind == .tag ? .secondaryLabelColor : color]))) {
                glyph.draw(in: NSRect(x: box.minX + 11.5 - glyph.size.width / 2, y: box.midY - glyph.size.height / 2, width: glyph.size.width, height: glyph.size.height),
                           from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            put(text, x: box.minX + 21, width: box.width - 28)
        }
        if let more = t.more { put(more.text, x: more.box.minX, width: more.box.width) }

        let when = bounds.width - Space.s12 - 64, who = when - Space.s8 - 96, small = NightFont.footnote.size
        put(Self.text(c.subject, NightFont.body.size, look.chosen ? .semibold : .regular), x: t.words, width: who - Space.s8 - t.words)
        put(Self.text(c.author, small, .regular, .secondaryLabelColor), x: who, width: 96)
        put(Self.text(Date(timeIntervalSince1970: TimeInterval(c.at)).nightAgo, small, .regular, .secondaryLabelColor, digits: true, align: .right), x: when, width: 64)
    }

    private func lines(_ look: Look) {
        let g = look.graph, lit = Set(look.lit), back: CGFloat = look.lighting ? 0.7 : 1
        var paths = [NSBezierPath?](repeating: nil, count: CommitGraph.hues + 1), through: Set<CGFloat> = []
        for i in g.crossing[look.row] where !lit.contains(i) {
            let e = g.edges[i], p = paths[e.color] ?? NSBezierPath()
            piece(of: e, look, into: p, &through)
            paths[e.color] = p
        }
        for (i, p) in paths.enumerated() {
            guard let p else { continue }
            Self.color(i).withAlphaComponent(back).setStroke()
            p.lineWidth = 2
            p.stroke()
        }
        for i in look.lit {
            let p = NSBezierPath()
            var alone: Set<CGFloat> = []
            piece(of: g.edges[i], look, into: p, &alone)
            Self.color(g.edges[i].color).setStroke()
            p.lineWidth = 3.5
            p.stroke()
        }
        let color = Self.color(g.colors[look.row]).withAlphaComponent(look.brought || look.chosen ? 1 : back)
        let at = NSPoint(x: Self.x(g.lanes[look.row]), y: Self.height / 2)
        func dot(_ r: CGFloat) -> NSBezierPath { NSBezierPath(ovalIn: NSRect(x: at.x - r, y: at.y - r, width: 2 * r, height: 2 * r)) }
        if look.commit.parents.count > 1 {  // a merge is a ring
            let ring = dot(4)
            Surface.contentNS.setFill()
            ring.fill()
            ring.lineWidth = 2
            color.setStroke()
            ring.stroke()
        } else {
            color.setFill()
            dot(4).fill()
        }
    }

    /// The part of a line that this row shows. A line leaves its commit, bends into its lane, and bends again into its
    /// parent's; only this row's piece is drawn, as a line can be thousands of rows long.
    private func piece(of e: CommitGraph.Edge, _ look: Look, into p: NSBezierPath, _ through: inout Set<CGFloat>) {
        func curve(_ x0: CGFloat, _ y0: CGFloat, _ x1: CGFloat, _ y1: CGFloat) {
            guard y1 > 0, y0 < Self.height else { return }
            p.move(to: NSPoint(x: x0, y: y0))
            p.curve(to: NSPoint(x: x1, y: y1), controlPoint1: NSPoint(x: x0, y: (y0 + y1) / 2), controlPoint2: NSPoint(x: x1, y: (y0 + y1) / 2))
        }
        var top = CGFloat(e.child - look.row) * Self.height + Self.height / 2
        // A line to a commit older than the list runs off its end.
        var bottom = e.parent.map { CGFloat($0 - look.row) * Self.height + Self.height / 2 } ?? CGFloat(look.graph.commits.count - look.row) * Self.height
        let (from, run, to) = (Self.x(e.from), Self.x(e.run), Self.x(e.to))
        if from != run, run != to, bottom - top < 2 * Self.bend { return curve(from, top, to, bottom) }  // no room for two bends
        if from != run {
            curve(from, top, run, min(top + Self.bend, bottom))
            top += Self.bend
        }
        if run != to {
            curve(run, bottom - Self.bend, to, bottom)
            bottom -= Self.bend
        }
        (top, bottom) = (max(top, 0), min(bottom, Self.height))
        guard top < bottom else { return }
        if top == 0, bottom == Self.height, !through.insert(run).inserted { return }  // lines that share a lane are drawn once
        p.move(to: NSPoint(x: run, y: top))
        p.line(to: NSPoint(x: run, y: bottom))
    }

    // MARK: The menu and VoiceOver

    func menu() -> NSMenu {
        let menu = NSMenu()
        for (title, action) in [("Copy Commit Hash", #selector(copyHash)), ("Copy Message", #selector(copyMessage))] { menu.addItem(withTitle: title, action: action, keyEquivalent: "").target = self }
        return menu
    }

    @objc private func copyHash() { copy(look?.commit.hash) }
    @objc private func copyMessage() { copy(look?.commit.subject) }
    private func copy(_ text: String?) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text ?? "", forType: .string)
    }

    override func isAccessibilityElement() -> Bool { false }  // the table makes one of it
    override func accessibilityRole() -> NSAccessibility.Role? { .cell }
    override func isAccessibilitySelected() -> Bool { look?.chosen == true }
    override func accessibilityPerformPress() -> Bool {
        guard let look else { return false }
        choose(look.row)
        return true
    }

    override func accessibilityLabel() -> String? {
        guard let look else { return nil }
        let c = look.commit
        return ([c.subject, c.parents.count > 1 ? "merge" : nil, c.author, Date(timeIntervalSince1970: TimeInterval(c.at)).nightAgo]
            + c.shownRefs.map { "\($0.kind == .tag ? "tag" : "branch") \($0.name)\($0.head ? ", checked out" : "")" }
            + [look.brought ? "brought in by the chosen merge" : nil]).compactMap { $0 }.joined(separator: ", ")
    }
}
