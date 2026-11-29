// JournalTextEditor.swift
//
// The editor: the view the user types into. It holds the journal's text
// and tells the session about each edit. It knows nothing about files or
// syncing.
//
// The app makes one editor, which lasts as long as the app does, and gives
// it to the session. The window shows it through a small SwiftUI bridge
// (see JournalWindow.swift).
//
// How it looks, the same on Mac, iPhone and iPad:
// - The text sits in a centered column at most 66 characters wide.
// - On iPhone and iPad the text follows the text size picked in Settings.
// - Half a screen of empty space follows the last line. So at the end of
//   the journal you write in the middle of the screen, not against its
//   bottom edge.
// - When it first appears, the caret is at the end of the text, ready to
//   write.
//
// How this file is laid out:
// - Shared: the look of the text (`Style`), and how the session reads and
//   replaces the text (`JournalSession.Editor`).
// - Mac: `JournalTextEditor` is a scroll view, with an NSTextView inside
//   that only this file sees.
// - iPhone and iPad: `JournalTextEditor` is a UITextView, which scrolls by
//   itself.
//
// There are two classes named `JournalTextEditor`, and each platform
// compiles only its own. Both provide the same six small members, marked
// "what the shared code needs", so the shared code works with either.

#if os(macOS)
import AppKit
private typealias PlatformFont = NSFont
#else
import UIKit
private typealias PlatformFont = UIFont
#endif

// MARK: - Shared

/// How the text looks.
///
/// On iPhone and iPad the font and line spacing follow the text size the
/// user picks in Settings, so these are worked out afresh each time they're
/// read. The Mac has no such setting, and always gets the standard size.
@MainActor
private enum Style {
    /// The column's width in characters. The figure is from The Elements
    /// of Typographic Style.
    static let charactersPerLine: CGFloat = 66

    /// The font and line spacing at the standard text size.
    private static let standardFont = PlatformFont.monospacedSystemFont(ofSize: 16, weight: .regular)
    private static let standardLineSpacing: CGFloat = 7

    #if os(macOS)
    static var font: NSFont { standardFont }
    static var lineSpacing: CGFloat { standardLineSpacing }
    #else
    /// Scales the standard values as body text scales. The text size is
    /// read from the app, which is where Settings puts it.
    private static var metrics: (UIFontMetrics, UITraitCollection) {
        let size = UIApplication.shared.preferredContentSizeCategory
        return (UIFontMetrics(forTextStyle: .body), UITraitCollection(preferredContentSizeCategory: size))
    }

    static var font: UIFont {
        let (metrics, traits) = metrics
        return metrics.scaledFont(for: standardFont, compatibleWith: traits)
    }

    static var lineSpacing: CGFloat {
        let (metrics, traits) = metrics
        return metrics.scaledValue(for: standardLineSpacing, compatibleWith: traits)
    }
    #endif

    static var attributes: [NSAttributedString.Key: Any] {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.lineSpacing = lineSpacing
        #if os(macOS)
        let color = NSColor.textColor
        #else
        let color = UIColor.label
        #endif
        return [.font: font, .foregroundColor: color, .paragraphStyle: paragraphStyle]
    }

    /// The width of `charactersPerLine` characters. The font is
    /// monospaced, so any character gives the same width.
    static var columnWidth: CGFloat {
        let characterWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        return (characterWidth * charactersPerLine).rounded(.up)
    }

    /// The space to leave on each side of the text so that the column is
    /// centered in `width`. Never less than `minimum`, which is what
    /// applies when `width` is too narrow for the whole column.
    static func sideInset(in width: CGFloat, minimum: CGFloat, lineFragmentPadding: CGFloat) -> CGFloat {
        max(minimum, ((width - columnWidth) / 2 - lineFragmentPadding).rounded(.down))
    }
}

#if os(macOS)

// MARK: - Mac

/// The editor on the Mac: a scroll view around the text view. It fills the
/// window, so the scroll bar is at the window's edge and scrolling works
/// anywhere in the window. The text view inside pads itself to center the
/// text.
final class JournalTextEditor: NSScrollView {
    var onEdit: (() -> Void)?

    private let textView = JournalTextView()

    init() {
        super.init(frame: .zero)
        hasVerticalScroller = true
        scrollerStyle = .overlay
        // Otherwise the scroll view adds space at the top for the hidden
        // title bar. The text view has its own space at the top.
        automaticallyAdjustsContentInsets = false
        contentInsets = NSEdgeInsetsZero
        // The find bar goes along the bottom. At the top it would sit under
        // the window's close, minimise and zoom buttons, which the hidden
        // title bar leaves over the content.
        findBarPosition = .belowContent
        documentView = textView
        textView.onEdit = { [weak self] in self?.onEdit?() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // What the shared code needs, in AppKit's terms.

    /// All the text on screen, including anything still being composed.
    fileprivate var displayedText: String { textView.string }

    fileprivate var composingRange: NSRange? {
        textView.hasMarkedText() ? textView.markedRange() : nil
    }

    fileprivate var selection: NSRange {
        get { textView.selectedRange() }
        set { textView.setSelectedRange(newValue) }
    }

    fileprivate func discardComposition() {
        guard textView.hasMarkedText() else { return }
        textView.inputContext?.discardMarkedText()
        textView.unmarkText()
    }

    fileprivate func replaceCharacters(in range: NSRange, with text: NSAttributedString) {
        textView.textStorage?.replaceCharacters(in: range, with: text)
    }

    fileprivate func clearUndoHistory() {
        textView.undoManager?.removeAllActions()
    }

    /// Puts the caret at the end of the text and scrolls there, so that
    /// the last line is in the middle of the window.
    func showEnd() {
        window?.makeFirstResponder(textView)
        selection = NSRange(location: (displayedText as NSString).length, length: 0)
        textView.scrollToEndOfDocument(nil)
    }

    /// AppKit calls this on every resize. It passes the new visible size
    /// on to the text view.
    override func tile() {
        super.tile()
        textView.updateLayout(forViewport: contentView.bounds.size)
    }

    /// Shows the end as soon as the editor is in a window. The journal may
    /// have been read before the window appeared, and then there was no
    /// window to show the end in.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { showEnd() }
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
private final class JournalTextView: NSTextView {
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

/// The editor on iPhone and iPad: a plain-text view. A UITextView scrolls
/// by itself, so there is no separate scroll view as there is on the Mac.
final class JournalTextEditor: UITextView, UITextViewDelegate {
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
        // The system find bar: ⌘F on a hardware keyboard, Find Selection in
        // the menu over selected text, and the window's find button.
        isFindInteractionEnabled = true
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (editor: JournalTextEditor, _) in
            editor.applyTextSize()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // What the shared code needs, in UIKit's terms.

    /// All the text on screen, including anything still being composed.
    fileprivate var displayedText: String { text }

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
            if NSMaxRange(newValue) == (displayedText as NSString).length {
                scrollRangeToVisible(newValue)
            }
        }
    }

    fileprivate func discardComposition() {
        unmarkText()
    }

    fileprivate func replaceCharacters(in range: NSRange, with text: NSAttributedString) {
        textStorage.replaceCharacters(in: range, with: text)
        // Replacing text can reset these, so they are set again.
        typingAttributes = Style.attributes
    }

    fileprivate func clearUndoHistory() {
        undoManager?.removeAllActions()
    }

    /// Brings up the keyboard, puts the caret at the end of the text and
    /// scrolls there. Setting `selection` does the scrolling.
    func showEnd() {
        becomeFirstResponder()
        selection = NSRange(location: (displayedText as NSString).length, length: 0)
    }

    /// UIKit calls this for the user's edits, undo and redo included. It
    /// isn't called for `replaceText(with:)`.
    func textViewDidChange(_ textView: UITextView) {
        // Not while an input method is composing, as with Chinese or
        // Japanese input. This is called again once the composition is
        // finished.
        if markedTextRange == nil { onEdit?() }
    }

    /// Restyles all the text for the text size picked in Settings, after
    /// the user changes it. The column's width changes with the font, so
    /// the space around the text is recomputed too.
    ///
    /// Restyling the text scrolls the view back to the top, so it then
    /// scrolls to the caret, which is where the user was writing.
    private func applyTextSize() {
        let attributes = Style.attributes
        textStorage.setAttributes(attributes, range: NSRange(location: 0, length: textStorage.length))
        typingAttributes = attributes
        setNeedsLayout()
        layoutIfNeeded()
        scrollRangeToVisible(selectedRange)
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

    /// Shows the end as soon as the editor is in a window. The journal may
    /// have been read before the window appeared, and then there was no
    /// window to show the end in. iOS can also rebuild the window after
    /// the app has been in the background, which shows the end again.
    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil { showEnd() }
    }
}

#endif

/// What the session uses. It is written once for both platforms, on top of
/// the six members that each `JournalTextEditor` provides.
extension JournalTextEditor: JournalSession.Editor {
    /// The text, leaving out anything an input method is still composing.
    var contents: String {
        guard let composing = composingRange else { return displayedText }
        return (displayedText as NSString).replacingCharacters(in: composing, with: "")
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
        let oldText = displayedText
        let oldSelection = selection
        let start = TextHelpers.remap(cursor: oldSelection.location, from: oldText, to: newText)
        // A plain caret is a selection that ends where it starts.
        let end = oldSelection.length == 0
            ? start
            : TextHelpers.remap(cursor: NSMaxRange(oldSelection), from: oldText, to: newText)

        let change = TextHelpers.change(from: oldText, to: newText)
        replaceCharacters(in: change.range, with: NSAttributedString(string: change.text, attributes: Style.attributes))
        clearUndoHistory()
        selection = NSRange(location: start, length: max(0, end - start))
    }
}
