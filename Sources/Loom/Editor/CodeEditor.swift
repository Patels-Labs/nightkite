import AppKit
import LoomKit
import SwiftUI

/// Plain text in the code font, 20 pt lines, numbered in a gutter, never wrapped. Lines an agent changed are marked
/// with a bar in the gutter. TextKit 2, so only what's on screen is laid out.
/// ponytail: no highlighting yet (tree-sitter spans from loomd per the architecture); plain text until then.
struct CodeEditor: NSViewRepresentable {
    @Binding var text: String
    /// 0-based lines the agent changed since you last looked.
    var marked: Set<Int>
    var editable = true
    var label = "Editor"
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
        tv.isEditable = editable
        tv.delegate = context.coordinator
        let gutter = Gutter(textView: tv)
        scroll.verticalRulerView = gutter
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = true
        gutter.marked = marked
        context.coordinator.gutter = gutter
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
        if tv.string != text {
            // Replaced from outside (reloaded from disk): keep the caret about where it was.
            let at = min(tv.selectedRange().location, (text as NSString).length)
            tv.string = text
            tv.undoManager?.removeAllActions()  // its ranges were for the old text
            tv.setSelectedRange(NSRange(location: at, length: 0))
            context.coordinator.gutter?.reindex()
        }
        tv.isEditable = editable
        if context.coordinator.gutter?.marked != marked {
            context.coordinator.gutter?.marked = marked
            context.coordinator.gutter?.needsDisplay = true
        }
    }

    static let font = NSFont.monospacedSystemFont(ofSize: 12, weight: .regular)

    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: CodeEditor
        weak var gutter: Gutter?
        init(_ parent: CodeEditor) { self.parent = parent }

        func textDidChange(_ note: Notification) {
            guard let tv = note.object as? NSTextView else { return }
            parent.text = tv.string
            gutter?.reindex()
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
        let bar = NSColor.controlAccentColor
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
