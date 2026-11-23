// JournalTextEditor.swift
//
// The editor: the text view the user types into. It holds the journal's
// text and tells the session about each edit. It knows nothing about files
// or syncing.
//
// SwiftUI uses it like this:
//
//     JournalTextEditor(session: session)
//
// How it looks, the same on Mac, iPhone and iPad:
// - The text sits in a centered column at most 66 characters wide.
// - Half a screen of empty space follows the last line. So at the end of
//   the journal you write in the middle of the screen, not against its
//   bottom edge.
//
// How this file is laid out:
// - Shared: the SwiftUI wrapper, the look of the text (`Style`), and how
//   the session reads and replaces the text (`JournalEditor`).
// - Mac: `JournalTextView` as an NSTextView inside a scroll view.
// - iPhone and iPad: `JournalTextView` as a UITextView, which scrolls by
//   itself.
//
// There are two classes named `JournalTextView`, and each platform compiles
// only its own. Both provide the same five small members, marked "what the
// shared code needs", so the shared code works with either.

import SwiftUI

#if os(macOS)
import AppKit
private typealias PlatformFont = NSFont
#else
import UIKit
private typealias PlatformFont = UIFont
#endif

// MARK: - Shared

/// The SwiftUI view that shows the text view and connects it to the
/// session.
///
/// The connection is direct, not through SwiftUI state. The session reads
/// and replaces the text view's own text, so there is only one copy of the
/// text and nothing to fall out of step.
struct JournalTextEditor {
    let session: JournalSession
}

#if os(macOS)
extension JournalTextEditor: NSViewRepresentable {
    /// SwiftUI calls this once. The app quits when its window closes, so
    /// the view is never made a second time.
    func makeNSView(context: Context) -> JournalScrollView {
        let scrollView = JournalScrollView()
        Task { await session.start(with: scrollView.textView) }
        return scrollView
    }

    /// Nothing to do: no SwiftUI state drives the text view.
    func updateNSView(_ scrollView: JournalScrollView, context: Context) {}
}
#else
extension JournalTextEditor: UIViewRepresentable {
    /// iOS can rebuild the window, in which case SwiftUI calls this again.
    /// The session then hands the new view the text the old one had.
    func makeUIView(context: Context) -> JournalTextView {
        let textView = JournalTextView()
        Task { await session.start(with: textView) }
        return textView
    }

    /// Nothing to do: no SwiftUI state drives the text view.
    func updateUIView(_ textView: JournalTextView, context: Context) {}
}
#endif

/// How the text looks.
private enum Style {
    /// The column's width in characters. The figure is from The Elements
    /// of Typographic Style.
    static let charactersPerLine: CGFloat = 66

    static let font = PlatformFont.monospacedSystemFont(ofSize: 16, weight: .regular)

    static let attributes: [NSAttributedString.Key: Any] = {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = 7
        #if os(macOS)
        let color = NSColor.textColor
        #else
        let color = UIColor.label
        #endif
        return [.font: font, .foregroundColor: color, .paragraphStyle: paragraphStyle]
    }()

    /// The width of `charactersPerLine` characters. The font is
    /// monospaced, so any character gives the same width.
    static let columnWidth: CGFloat = {
        let characterWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        return (characterWidth * charactersPerLine).rounded(.up)
    }()

    /// The space to leave on each side of the text so that the column is
    /// centered in `width`. Never less than `minimum`, which is what
    /// applies when `width` is too narrow for the whole column.
    static func sideInset(in width: CGFloat, minimum: CGFloat, lineFragmentPadding: CGFloat) -> CGFloat {
        max(minimum, ((width - columnWidth) / 2 - lineFragmentPadding).rounded(.down))
    }
}

#if os(macOS)

// MARK: - Mac

/// The scroll view around the text view. It fills the window, so the
/// scroll bar is at the window's edge and scrolling works anywhere in the
/// window. The text view inside pads itself to center the text.
final class JournalScrollView: NSScrollView {
    let textView = JournalTextView()

    init() {
        super.init(frame: .zero)
        hasVerticalScroller = true
        scrollerStyle = .overlay
        // Otherwise the scroll view adds space at the top for the hidden
        // title bar. The text view has its own space at the top.
        automaticallyAdjustsContentInsets = false
        contentInsets = NSEdgeInsetsZero
        documentView = textView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    /// AppKit calls this on every resize. It passes the new visible size
    /// on to the text view.
    override func tile() {
        super.tile()
        textView.updateLayout(forViewport: contentView.bounds.size)
    }
}

/// A plain-text view that grows to fit its text, and stays scrolled to the
/// bottom as the text grows.
///
/// It uses TextKit 1, the older of Apple's two text layout systems
/// (`usingTextLayoutManager: false`). TextKit 1 lays out the whole text
/// exactly, so the view's height, and with it the position of the bottom,
/// is always right. TextKit 2 estimates the height of text that is off
/// screen.
final class JournalTextView: NSTextView {
    var onEdit: (() -> Void)?

    /// The space above the first line.
    private static let topPadding: CGFloat = 48

    /// The smallest space on each side of the column, for narrow windows.
    private static let minimumSideInset: CGFloat = 24

    convenience init() {
        self.init(usingTextLayoutManager: false)
        isRichText = false
        allowsUndo = true
        usesFindBar = true
        isIncrementalSearchingEnabled = true
        font = Style.font
        typingAttributes = Style.attributes
        backgroundColor = .textBackgroundColor
        // Grows downward to fit the text, and follows the visible width so
        // that lines wrap.
        isVerticallyResizable = true
        isHorizontallyResizable = false
        autoresizingMask = [.width]
        maxSize = NSSize(
            width: CGFloat.greatestFiniteMagnitude,
            height: CGFloat.greatestFiniteMagnitude
        )
        textContainer?.widthTracksTextView = true
    }

    // `init()` above relies on the inherited `init(usingTextLayoutManager:)`.
    // Swift only lets a class inherit that if it overrides every designated
    // initializer, which is all the next two are for.
    override init(frame frameRect: NSRect, textContainer container: NSTextContainer?) {
        super.init(frame: frameRect, textContainer: container)
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // What the shared code needs, in AppKit's terms.

    fileprivate var plainText: String { string }

    fileprivate var composingRange: NSRange? { hasMarkedText() ? markedRange() : nil }

    fileprivate var selection: NSRange {
        get { selectedRange() }
        set { setSelectedRange(newValue) }
    }

    fileprivate func discardComposition() {
        guard hasMarkedText() else { return }
        inputContext?.discardMarkedText()
        unmarkText()
    }

    fileprivate func replace(_ range: NSRange, with text: NSAttributedString) {
        textStorage?.replaceCharacters(in: range, with: text)
    }

    /// AppKit calls this for the user's edits, undo and redo included. It
    /// isn't called for `replaceText(with:)`.
    override func didChangeText() {
        super.didChangeText()
        // Not while an input method is composing, as with Chinese or
        // Japanese input, or a dead key. This is called again once the
        // composition is finished.
        if !hasMarkedText() { onEdit?() }
    }

    /// Recomputes the space around the text for the visible size: a
    /// centered column, `topPadding` above, and half the visible height
    /// below.
    func updateLayout(forViewport viewportSize: NSSize) {
        guard viewportSize.width > 0 else { return }
        // At least as tall as what is visible, so a short journal can't
        // scroll. Set even if the inset below turns out unchanged, since
        // rounding can hide a resize of one point.
        minSize = NSSize(width: 0, height: viewportSize.height)

        let sideInset = Style.sideInset(
            in: viewportSize.width,
            minimum: Self.minimumSideInset,
            lineFragmentPadding: textContainer?.lineFragmentPadding ?? 0
        )
        let bottomPadding = (viewportSize.height / 2).rounded(.down)
        // AppKit applies the inset's height both above and below the text,
        // so this is the average of the two. `textContainerOrigin` then
        // moves the text up.
        let verticalInset = ((Self.topPadding + bottomPadding) / 2).rounded()
        let inset = NSSize(width: sideInset, height: verticalInset)
        guard textContainerInset != inset else { return }
        textContainerInset = inset
        // The text has rewrapped and the space around it has changed, so
        // the view is resized to match.
        sizeToFit()
    }

    /// Moves the text up so that only `topPadding` is above it, which
    /// leaves the rest of the vertical inset below. Without this, AppKit
    /// would put half of `textContainerInset.height` above the text and
    /// half below.
    override var textContainerOrigin: NSPoint {
        NSPoint(x: textContainerInset.width, y: Self.topPadding)
    }

    /// Puts the caret in the editor as soon as it is in a window.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        window?.makeFirstResponder(self)
    }

    /// Puts the caret at the end of the text and scrolls there, so that
    /// the last line is in the middle of the window.
    func showEnd() {
        window?.makeFirstResponder(self)
        selection = NSRange(location: (plainText as NSString).length, length: 0)
        scrollToEndOfDocument(nil)
    }

    /// AppKit calls this whenever the view resizes to fit its text: on
    /// typing, pasting and loading. If the view was scrolled to the bottom,
    /// this scrolls to the new bottom, so the last line stays in the middle
    /// of the window.
    ///
    /// Nothing needs doing when the view shrinks. The scroll view then
    /// moves to the new bottom by itself.
    override func setFrameSize(_ newSize: NSSize) {
        guard let clipView = enclosingScrollView?.contentView else {
            super.setFrameSize(newSize)
            return
        }
        // One point of slack, for rounding.
        let wasAtBottom = clipView.bounds.maxY >= frame.height - 1
        super.setFrameSize(newSize)
        guard wasAtBottom else { return }
        let bottomOffset = max(0, newSize.height - clipView.bounds.height).rounded()
        guard clipView.bounds.minY != bottomOffset else { return }
        clipView.scroll(to: NSPoint(x: 0, y: bottomOffset))
        enclosingScrollView?.reflectScrolledClipView(clipView)
    }
}

#else

// MARK: - iPhone and iPad

/// A plain-text view. A UITextView scrolls by itself, so there is no
/// separate scroll view as there is on the Mac.
final class JournalTextView: UITextView, UITextViewDelegate {
    var onEdit: (() -> Void)?

    /// The space above the first line.
    private static let topPadding: CGFloat = 24

    /// The smallest space on each side of the column, which is what an
    /// iPhone gets.
    private static let minimumSideInset: CGFloat = 16

    init() {
        super.init(frame: .zero, textContainer: nil)
        delegate = self
        typingAttributes = Style.attributes
        backgroundColor = .systemBackground
        alwaysBounceVertical = true
        keyboardDismissMode = .interactive
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // What the shared code needs, in UIKit's terms.

    fileprivate var plainText: String { text }

    fileprivate var composingRange: NSRange? {
        guard let marked = markedTextRange else { return nil }
        return NSRange(
            location: offset(from: beginningOfDocument, to: marked.start),
            length: offset(from: marked.start, to: marked.end)
        )
    }

    fileprivate var selection: NSRange {
        get { selectedRange }
        set {
            selectedRange = newValue
            // Keeps the end of the journal in view when the caret is there.
            if NSMaxRange(newValue) == (plainText as NSString).length {
                scrollRangeToVisible(newValue)
            }
        }
    }

    fileprivate func discardComposition() {
        unmarkText()
    }

    fileprivate func replace(_ range: NSRange, with text: NSAttributedString) {
        textStorage.replaceCharacters(in: range, with: text)
        // Replacing text can reset these, so they are set again.
        typingAttributes = Style.attributes
    }

    /// UIKit calls this for the user's edits, undo and redo included. It
    /// isn't called for `replaceText(with:)`.
    func textViewDidChange(_ textView: UITextView) {
        // Not while an input method is composing, as with Chinese or
        // Japanese input. This is called again once the composition is
        // finished.
        if markedTextRange == nil { onEdit?() }
    }

    /// Recomputes the space around the text for the view's size: a
    /// centered column, `topPadding` above, and half the view's height
    /// below.
    override func layoutSubviews() {
        super.layoutSubviews()
        let sideInset = Style.sideInset(
            in: bounds.width,
            minimum: Self.minimumSideInset,
            lineFragmentPadding: textContainer.lineFragmentPadding
        )
        let inset = UIEdgeInsets(
            top: Self.topPadding,
            left: sideInset,
            bottom: (bounds.height / 2).rounded(.down),
            right: sideInset
        )
        if textContainerInset != inset { textContainerInset = inset }
    }

    /// Puts the caret in the editor as soon as it is in a window.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { becomeFirstResponder() }
    }

    /// Brings up the keyboard, puts the caret at the end of the text and
    /// scrolls there. Setting `selection` does the scrolling.
    func showEnd() {
        becomeFirstResponder()
        selection = NSRange(location: (plainText as NSString).length, length: 0)
    }
}

#endif

/// What the session uses. It is written once for both platforms, on top of
/// the five members that each `JournalTextView` provides.
extension JournalTextView: JournalEditor {
    /// The text, leaving out anything an input method is still composing.
    var contents: String {
        guard let composing = composingRange else { return plainText }
        return (plainText as NSString).replacingCharacters(in: composing, with: "")
    }

    /// Changes the text to `newText`, keeping the caret or selection with
    /// the text around it.
    ///
    /// Only the stretch that differs is replaced. The rest stays laid out
    /// as it was, which in a long journal is nearly all of the work.
    ///
    /// The change can't be undone, and it clears the undo history, because
    /// earlier undo steps refer to positions that may no longer exist.
    ///
    /// The text is changed directly, so `onEdit` isn't called.
    func replaceText(with newText: String) {
        // With nothing to change, text being composed is left alone too.
        guard newText != contents else { return }
        // A change from outside replaces any text being composed.
        discardComposition()
        let oldText = plainText
        let oldSelection = selection
        let start = JournalMerge.remap(cursor: oldSelection.location, from: oldText, to: newText)
        // A plain caret is a selection that ends where it starts.
        let end = oldSelection.length == 0
            ? start
            : JournalMerge.remap(cursor: NSMaxRange(oldSelection), from: oldText, to: newText)

        let change = JournalMerge.change(from: oldText, to: newText)
        replace(change.range, with: NSAttributedString(string: change.text, attributes: Style.attributes))
        undoManager?.removeAllActions()
        selection = NSRange(location: start, length: max(0, end - start))
    }
}
