// JournalWindow.swift
//
// The app's one window. It shows the editor, and a notice along the bottom
// while the journal can't be opened.

import SwiftUI

struct JournalWindow: Scene {
    let editor: JournalTextEditor
    let session: JournalSession

    #if os(macOS)

    var body: some Scene {
        Window("Journ", id: "journal") {
            // The editor fills the whole window, including the space under
            // the hidden title bar. It centers its own column of text.
            content
                .ignoresSafeArea()
                .frame(minWidth: 210, minHeight: 160)
        }
        .windowStyle(.hiddenTitleBar)
        // Adds Find (⌘F and the rest) to the Edit menu, along with
        // Spelling, Substitutions and the like. SwiftUI leaves them out
        // otherwise, and without the menu items the text view's find bar
        // has no way to open.
        .commands { TextEditingCommands() }
    }

    #else

    var body: some Scene {
        WindowGroup {
            // Edge to edge, but clear of the status bar and the keyboard.
            content
                .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
        }
    }

    #endif

    /// The editor, with the notice over it while the journal can't be
    /// opened. The session keeps trying, so the notice goes by itself.
    private var content: some View {
        Hosted(view: editor)
            .overlay(alignment: .bottom) {
                if session.state == .error {
                    Text("Can’t open your journal. Still trying…")
                        .font(.callout)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .padding(24)
                }
            }
    }
}

/// Shows a view that already exists, made with AppKit or UIKit, in
/// SwiftUI. SwiftUI makes and throws away values of this struct freely,
/// but they all point at the same view.
///
/// On iPhone and iPad, iOS can rebuild the window, and the view is then
/// moved into the new one.
#if os(macOS)
private struct Hosted: NSViewRepresentable {
    let view: NSView
    func makeNSView(context: Context) -> NSView { view }
    func updateNSView(_ view: NSView, context: Context) {}
}
#else
private struct Hosted: UIViewRepresentable {
    let view: UIView
    func makeUIView(context: Context) -> UIView { view }
    func updateUIView(_ view: UIView, context: Context) {}
}
#endif
