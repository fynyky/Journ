// JournApp.swift
//
// The app's entry point, and the app delegate, which owns the editor and
// the session, and starts the session at launch.
//
// On both platforms the delegate tells the session when the user leaves
// the app and comes back.
//
// The delegate is also where the app has the session save before it can
// be stopped: before it quits on the Mac, and when it goes into the
// background on iPhone and iPad, which don't quit in that sense.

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
        JournalWindow(editor: delegate.editor, session: delegate.session)
    }
}

/// What the delegate does on every platform. What each platform adds is
/// in the extensions below.
@MainActor
final class AppDelegate: NSObject {
    let editor: JournalTextEditor
    let session: JournalSession

    override init() {
        editor = JournalTextEditor()
        session = JournalSession(editor: editor)
        super.init()
        watchForUserLeavingAndReturning()
        Task { [session] in await session.start() }
    }

    /// Has the session told when the user leaves the app and when they
    /// come back.
    ///
    /// What counts as leaving differs. On the Mac it is another app coming
    /// to the front. On iPhone and iPad it is the app going into the
    /// background, so a look at Notification Centre isn't leaving.
    private func watchForUserLeavingAndReturning() {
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
        #if !os(macOS)
        saveInBackground()
        #endif
    }

    @objc private func userReturned() {
        session.userReturned()
    }
}

#if os(macOS)

extension AppDelegate: NSApplicationDelegate {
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

extension AppDelegate: UIApplicationDelegate {
    /// Saves when the app goes into the background, which is when the user
    /// leaves it. iOS may suspend the app moments later, so this asks it
    /// for extra time to finish.
    ///
    /// If that time runs out before the save is done, the request is ended
    /// all the same. iOS ends an app that overruns, and that would lose
    /// unsaved text that being suspended would not.
    fileprivate func saveInBackground() {
        let application = UIApplication.shared
        var task = UIBackgroundTaskIdentifier.invalid
        func end() {
            guard task != .invalid else { return }
            application.endBackgroundTask(task)
            task = .invalid
        }
        task = application.beginBackgroundTask { @MainActor in end() }
        Task {
            await session.save()
            end()
        }
    }
}

#endif
