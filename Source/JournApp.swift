// JournApp.swift
//
// The app's entry point, and the app delegate, which owns the session.
//
// The delegate is also where the Mac app saves before it quits. iPhone and
// iPad apps don't quit in that sense. There, JournalWindow saves when the
// app goes into the background.

import SwiftUI

@main
struct JournApp: App {
    #if os(macOS)
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    #else
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    #endif

    /// One journal, one window.
    var body: some Scene {
        JournalWindow(session: delegate.session)
    }
}

#if os(macOS)

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let session = JournalSession()

    /// Closing the window quits the app, since there is only the one.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// Called when the app is asked to quit. If there is unsaved text, the
    /// quit is held until the save has been tried, and then allowed to go
    /// ahead.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard session.isDirty else { return .terminateNow }
        Task {
            await session.save()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }
}

#else

/// On iPhone and iPad the delegate has nothing to do but own the session.
@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    let session = JournalSession()
}

#endif
