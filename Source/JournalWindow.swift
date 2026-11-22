// JournalWindow.swift
//
// The app's one window. It shows the editor, and a notice along the bottom
// while the journal can't be opened.
//
// On iPhone and iPad it also has the session save when the app goes into
// the background.

import SwiftUI

struct JournalWindow: Scene {
    let session: JournalSession

    #if os(macOS)

    var body: some Scene {
        Window("Journ", id: "journal") {
            // The editor fills the whole window, including the space under
            // the hidden title bar. It centers its own column of text.
            editor
                .ignoresSafeArea()
                .frame(minWidth: 210, minHeight: 160)
        }
        .windowStyle(.hiddenTitleBar)
    }

    #else

    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            // Edge to edge, but clear of the status bar and the keyboard.
            editor
                .ignoresSafeArea(.container, edges: [.horizontal, .bottom])
        }
        .onChange(of: scenePhase) {
            if scenePhase == .background { saveInBackground() }
        }
    }

    /// Saves when the app goes into the background. iOS may suspend the
    /// app moments later, so this asks it for extra time to finish.
    ///
    /// If that time runs out before the save is done, the request is ended
    /// all the same. iOS ends an app that overruns, and that would lose
    /// unsaved text that being suspended would not.
    private func saveInBackground() {
        let application = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        func end() {
            guard task != .invalid else { return }
            application.endBackgroundTask(task)
            task = .invalid
        }
        task = application.beginBackgroundTask(expirationHandler: end)
        Task {
            await session.save()
            end()
        }
    }

    #endif

    /// The editor, with the notice over it while the journal can't be
    /// opened. The session keeps trying, so the notice goes by itself.
    private var editor: some View {
        JournalTextEditor(session: session)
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
