// JournApp.swift
//
// The app's entry point, and the app delegate, which owns the session.
//
// On both platforms the delegate tells the session when the user leaves
// the app and comes back.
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

    override init() {
        super.init()
        watchForUserLeavingAndReturning()
    }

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

@MainActor
final class AppDelegate: NSObject, UIApplicationDelegate {
    let session = JournalSession()

    override init() {
        super.init()
        watchForUserLeavingAndReturning()
    }
}

#endif

extension AppDelegate {
    /// Has the session told when the user leaves the app and when they
    /// come back.
    ///
    /// What counts as leaving differs. On the Mac it is another app coming
    /// to the front. On iPhone and iPad it is the app going into the
    /// background, so a look at Notification Centre isn't leaving.
    fileprivate func watchForUserLeavingAndReturning() {
        #if os(macOS)
        let left = NSApplication.didResignActiveNotification
        let returned = NSApplication.didBecomeActiveNotification
        #else
        let left = UIApplication.didEnterBackgroundNotification
        let returned = UIApplication.willEnterForegroundNotification
        #endif
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(userLeft), name: left, object: nil)
        center.addObserver(self, selector: #selector(userReturned), name: returned, object: nil)
    }

    @objc private func userLeft() {
        session.userLeft()
    }

    @objc private func userReturned() {
        session.userReturned()
    }
}
