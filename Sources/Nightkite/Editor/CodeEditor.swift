// SPDX-License-Identifier: Apache-2.0
import AppKit
import NightKit
import SwiftUI

/// Code in the code font, 20 pt lines, numbered in a gutter, never wrapped, coloured by `nightd highlight` (as
/// rendering attributes: the text, its undo and its saved state are untouched). Lines an agent changed are marked
/// with a bar in the gutter. TextKit 2, so only what's on screen is laid out.
struct CodeEditor: NSViewRepresentable {
    @Binding var text: String
    /// 0-based lines the agent changed since you last looked.
    var marked: Set<Int>
    var editable = true
    var label = "Editor"
    /// The file's extension, which picks the grammar.
    var language = ""
    var cursor: (_ line: Int, _ column: Int) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        let tv = scroll.documentView as! NSTextView
        tv.font = Self.font
        tv.isRichText = false
        tv.allowsUndo = true
        tv.usesFindBar = true
        tv.isIncrementalSearchingEnabled = true
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.smartInsertDeleteEnabled = false
        tv.drawsBackground = false
        tv.textContainerInset = NSSize(width: Space.s8, height: Space.s12)
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = 20
        p.maximumLineHeight = 20
        tv.defaultParagraphStyle = p
        tv.typingAttributes = [.font: Self.font, .paragraphStyle: p, .foregroundColor: NSColor.labelColor]
        // No wrapping: long lines scroll sideways, like a terminal.
        tv.isHorizontallyResizable = true
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.string = text
        context.coordinator.shown = text
        tv.isEditable = editable
        tv.delegate = context.coordinator
        let gutter = Gutter(textView: tv)
        scroll.verticalRulerView = gutter
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        gutter.marked = marked
        context.coordinator.gutter = gutter
        context.coordinator.highlight(tv)
        tv.setAccessibilityLabel(label)
        // Take focus when the tab opens, not when a mode switch rebuilds it while you're typing elsewhere.
        DispatchQueue.main.async {
            guard let w = tv.window, w.firstResponder === w || w.firstResponder == nil else { return }
            w.makeFirstResponder(tv)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        let tv = scroll.documentView as! NSTextView
        if context.coordinator.shown != text {
            // Replaced from outside (reloaded from disk): keep the caret about where it was.
            let at = min(tv.selectedRange().location, (text as NSString).length)
            tv.string = text
            context.coordinator.shown = text
            tv.undoManager?.removeAllActions()  // its ranges were for the old text
            tv.setSelectedRange(NSRange(location: at, length: 0))
            context.coordinator.gutter?.reindex()
            context.coordinator.highlight(tv)
        }
        tv.isEditable = editable
        if context.coordinator.gutter?.marked != marked {
            context.coordinator.gutter?.marked = marked
            context.coordinator.gutter?.needsDisplay = true
        }
    }

    static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    @MainActor final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeEditor
        weak var gutter: Gutter?
        /// The text on screen, sharing its storage with the document's, so comparing them costs nothing: asking the text
        /// view for its string copies the file, and this is asked on every move of the caret.
        var shown = ""
        /// Bumped for every change, so only the reply for the text on screen is applied.
        private var rev = 0
        private var pending: DispatchWorkItem?
        init(_ parent: CodeEditor) { self.parent = parent }

        func textDidChange(_ note: Notification) {
            guard let tv = note.object as? NSTextView else { return }
            shown = tv.string
            shown.makeContiguousUTF8()
            parent.text = shown
            gutter?.reindex()
            highlight(tv, after: 0.15)
        }

        /// Colours the text once it has been still for `after` seconds.
        func highlight(_ tv: NSTextView, after: TimeInterval = 0) {
            rev += 1
            pending?.cancel()
            let rev = rev, language = parent.language
            let work = DispatchWorkItem { [weak self, weak tv] in
                guard let tv else { return }
                guard let self else { return }
                Highlighter.shared.spans(from: self, ext: language, text: tv.string) { [weak self] spans in
                    guard let self, self.rev == rev else { return }
                    Self.apply(spans ?? [], to: tv)  // none (too big, or the highlighter failed): plain, not stale colours
                }
            }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + after, execute: work)
        }

        /// Walks the spans in order, each location from the last, so a long file costs one pass.
        /// ponytail: one rendering attribute per span on the main thread; files near the 2 MB cap take a beat.
        private static func apply(_ spans: [Highlighter.Span], to tv: NSTextView) {
            guard let tlm = tv.textLayoutManager, let tcm = tlm.textContentManager else { return }
            let doc = tlm.documentRange, length = (tv.string as NSString).length
            tlm.removeRenderingAttribute(.foregroundColor, for: doc)
            var at = doc.location, offset = 0
            for s in spans where NSMaxRange(s.range) <= length && s.range.location >= offset {
                guard let kind = Syntax(rawValue: s.kind),
                      let start = tcm.location(at, offsetBy: s.range.location - offset),
                      let end = tcm.location(start, offsetBy: s.range.length),
                      let range = NSTextRange(location: start, end: end) else { continue }
                tlm.addRenderingAttribute(.foregroundColor, value: kind.color, for: range)
                (at, offset) = (end, NSMaxRange(s.range))
            }
        }

        /// After the edit that moved it has been indexed (selection changes come first), and outside SwiftUI's update.
        func textViewDidChangeSelection(_ note: Notification) {
            guard let tv = note.object as? NSTextView else { return }
            DispatchQueue.main.async { [weak self, weak tv] in
                guard let self, let tv, let g = self.gutter else { return }
                let at = tv.selectedRange().location
                let line = g.line(at: at)
                self.parent.cursor(line + 1, at - g.starts[line] + 1)
            }
        }
    }
}

/// Line numbers beside the text, and a bar on lines an agent changed.
final class Gutter: NSRulerView {
    private weak var textView: NSTextView?
    /// Where each line starts, in UTF-16 offsets.
    private(set) var starts: [Int] = [0]
    var marked: Set<Int> = []

    init(textView: NSTextView) {
        self.textView = textView
        super.init(scrollView: textView.enclosingScrollView, orientation: .verticalRuler)
        clientView = textView
        ruleThickness = 52
        reindex()
        NotificationCenter.default.addObserver(self, selector: #selector(redraw), name: NSView.boundsDidChangeNotification, object: textView.enclosingScrollView?.contentView)
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func redraw() { needsDisplay = true }

    func reindex() {
        guard let s = textView?.string as NSString? else { return }
        var out = [0], i = 0
        while i < s.length {
            let r = s.range(of: "\n", options: .literal, range: NSRange(location: i, length: s.length - i))
            if r.location == NSNotFound { break }
            out.append(r.location + 1)
            i = r.location + 1
        }
        starts = out
        needsDisplay = true
    }

    /// The 0-based line holding UTF-16 offset `at`.
    func line(at: Int) -> Int {
        var lo = 0, hi = starts.count - 1
        while lo < hi {
            let mid = (lo + hi + 1) / 2
            if starts[mid] <= at { lo = mid } else { hi = mid - 1 }
        }
        return lo
    }

    /// Numbers only: no ruler background or edge line, so the gutter is part of the tile.
    override func draw(_ dirtyRect: NSRect) { drawHashMarksAndLabels(in: dirtyRect) }

    override func drawHashMarksAndLabels(in rect: NSRect) {
        guard let tv = textView, let tlm = tv.textLayoutManager, let content = tlm.textContentManager else { return }
        let visible = tv.visibleRect
        let attrs: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular), .foregroundColor: NSColor.secondaryLabelColor]
        let bar = Ink.ink.nsColor()
        let top = tlm.textLayoutFragment(for: CGPoint(x: 0, y: visible.minY))?.rangeInElement.location ?? tlm.documentRange.location
        var lastLine = -1
        tlm.enumerateTextLayoutFragments(from: top, options: [.ensuresLayout]) { frag in
            let frame = frag.layoutFragmentFrame
            if frame.minY > visible.maxY { return false }
            let offset = content.offset(from: tlm.documentRange.location, to: frag.rangeInElement.location)
            let line = self.line(at: offset)
            let y = frame.minY + tv.textContainerInset.height - visible.minY
            if line != lastLine {
                let n = "\(line + 1)" as NSString
                let size = n.size(withAttributes: attrs)
                n.draw(at: NSPoint(x: ruleThickness - 16 - size.width, y: y + (20 - size.height) / 2), withAttributes: attrs)
                if self.marked.contains(line) {
                    bar.setFill()
                    NSRect(x: 0, y: y, width: 4, height: frame.height).fill()
                }
                lastLine = line
            }
            return true
        }
    }
}
