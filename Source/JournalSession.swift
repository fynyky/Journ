// JournalSession.swift
//
// The session keeps the text in the editor and the text in the file the
// same. It sits between the two:
// - The editor is the text view the user types into. It holds the text
//   and tells the session about each edit.
// - The store (JournalStore) reads and writes the file. It also tells the
//   session when something else, such as another device, may have changed
//   the file.
//
// The session keeps no copy of the text. It asks the editor for it when it
// needs it. What it does keep is `base`: the text the file held the last
// time the session read it or saved to it. Until the file has first been
// read there is no `base`.
//
// Everything else rests on `base`:
// - The text is "dirty", meaning it has unsaved changes, when the editor's
//   text differs from `base`.
// - Every save tells the store to replace `base` with the new text. If the
//   file holds anything other than `base`, the store refuses. So a change
//   the session hasn't seen is never overwritten.
// - Comparing the editor's text and the file's text with `base` shows which
//   of them has changed. There are three cases:
//   1. Only the editor has changed: save its text to the file.
//   2. Only the file has changed: show the file's text in the editor.
//   3. Both have changed: merge the two and show the result. The merged
//      text is then unsaved, and is saved like any other edit.
//
// `refresh` is where the three cases are told apart. It is the only place
// the file's text comes into the session. The first read is different:
// with no `base` there is nothing to tell apart, and everything in the
// editor is new. See `refresh`.
//
// The session also starts a new section at the end of the journal when the
// user comes to the app, so that they can start writing straight away. What
// is already there is old content, and the new section goes after it:
// - When the app is opened, the old content is what the file holds.
//   Everything in the editor was typed while the file was being read, so it
//   is new, and goes in the new section.
// - When the user comes back after 30 minutes or more away, the old content
//   is everything in the editor.
// After less time away than that nothing is touched, so that switching
// between apps doesn't lose the user's place. Only these two add a rule:
// changes read from the file never do.
//
// What happens when:
// - Launch: the file is read, and the editor is given the file's text, a
//   new section, and anything typed while it loaded.
// - The user comes back to the app after 30 minutes or more away: a new
//   section is started after all the text.
// - The user types: the text is saved 1 second after they stop. Typing
//   that doesn't stop is saved every 10 seconds.
// - The store reports a possible change: the file is read, and the three
//   cases decide what to do.
// - The store refuses a save: the file changed before the session heard of
//   it. The file is read straight away, the three cases decide what to do,
//   and the save is tried again.
// - The file disappears, because it was deleted or moved on another device
//   for example: this is not taken for the journal being emptied. The text
//   is kept, and saved as a new file.
// - A save fails for any other reason: the text stays dirty, and the save
//   is tried again every 5 seconds.
// - The app quits: the app calls `save` so that the text is saved straight
//   away. If it can't be, because the journal hasn't been read yet or the
//   save fails, what was typed since the last save is lost.
// - The app goes into the background, on iPhone and iPad: the app calls
//   `save`, as for a quit. Text that can't be saved then is saved once the
//   app is back, unless iOS ends the app first. The store stops watching
//   the file by itself, and reports a possible change when the app is back.
//
// Threads: everything here runs on the main thread. A job that has to wait
// for the store pauses, which leaves the main thread free for typing.
// `enqueue` makes sure only one such job is under way at a time.

import Foundation
import Observation
import os

private let log = Logger(subsystem: "Journ", category: "Session")

extension JournalSession {
    /// What the session needs from the view that holds the text. In the
    /// app that is JournalTextEditor. The tests use a fake.
    @MainActor
    protocol Editor: AnyObject {
        /// The text as typed. Text that an input method is still composing,
        /// as when typing Chinese or Japanese, is left out until it is
        /// finished.
        var contents: String { get }

        /// Shows `text` in place of what was there. For text that didn't
        /// come from typing, such as a change from another device. Must
        /// not call `onEdit`.
        func replaceText(with text: String)

        /// The editor calls this after each edit the user makes.
        var onEdit: (() -> Void)? { get set }

        /// Puts the caret at the end of the text and scrolls there, ready
        /// for typing.
        func showEnd()
    }
}

@MainActor
@Observable
final class JournalSession {
    enum State {
        /// The journal hasn't been read yet.
        case loading
        /// The journal has been read, from iCloud or, if iCloud can't be
        /// used, from this device. Saving can happen from here on.
        case ready
        /// The journal couldn't be read. The session keeps trying.
        case error
    }

    /// How far launch has got. The window shows a notice while this is
    /// `.error`.
    private(set) var state = State.loading

    /// The journal as it stands in the editor, unsaved edits included.
    var text: String { editor.contents }

    /// Whether there are unsaved changes. This compares the whole text, so
    /// it is too slow to ask on every keystroke. Before the journal has
    /// been read, anything typed counts.
    var isDirty: Bool { fileIsGone || text != (base ?? "") }

    /// The view that holds the text.
    @ObservationIgnored let editor: Editor

    /// The text the file held the last time the session read it or saved
    /// to it. See the top of this file. Nil until the file has first been
    /// read. A missing file reads as empty.
    private var base: String?

    /// True when the file has disappeared while the session holds text
    /// from it. The text then counts as unsaved until a save has put it
    /// back, in a new file.
    ///
    /// `base` is left as it was, not emptied. If the file comes back with
    /// changes, they are merged against what the file last held. Against
    /// an empty `base`, every line here would look newly added, and the
    /// journal would end up with two of each line.
    private var fileIsGone = false

    private let store: JournalStore

    /// The most recently queued job, which the next job waits for. It
    /// stays here after it has finished, which does no harm: waiting for a
    /// finished job takes no time. See `enqueue`.
    private var lastJob: Task<Void, Never>?

    /// The countdown to the next save. Nil when no save is due. See
    /// `saveSoon`.
    private var saveTimer: Task<Void, Never>?

    /// The latest the save now due may be put off to. Nil when no save is
    /// due. See `saveSoon`.
    private var latestSave: ContinuousClock.Instant?

    /// When the user left the app. Nil while they are here.
    private var leftAt: Date?

    /// Tells the time. The tests pass their own, to make time go by.
    private let now: () -> Date

    init(editor: Editor, store: JournalStore = JournalStore(), now: @escaping () -> Date = Date.init) {
        self.editor = editor
        self.store = store
        self.now = now
        editor.onEdit = { [weak self] in self?.saveSoon() }
        store.onChange = { [weak self] in
            // The store reports a possible change: read the file. If the
            // read fails, nothing is lost. The next report leads to another
            // read, and so does the next save, which the store refuses if
            // the file has moved on.
            self?.enqueue { try? await self?.refresh() }
        }
    }

    // MARK: One job at a time

    /// Runs `job` once every job queued before it has completely
    /// finished. Returns the task that does so, for a caller that wants to
    /// wait for it.
    ///
    /// The session's jobs are opening, saving and refreshing. Each reads
    /// `base`, waits for the store, then updates `base`. While a job
    /// waits, the main thread is free, and another job could start and
    /// work from a `base` that is about to change. Queuing them means each
    /// job sees `base` and the text just as the one before left them.
    ///
    /// Swift has no ready-made queue for jobs that pause part-way through.
    /// This is a common way to make one: each new task starts by waiting
    /// for the task before it.
    @discardableResult
    private func enqueue(_ job: @escaping () async -> Void) -> Task<Void, Never> {
        let previous = lastJob
        let task = Task {
            await previous?.value
            await job()
        }
        lastJob = task
        return task
    }

    // MARK: Launch

    /// Reads the journal. The app calls this once, at launch. Returns once
    /// the journal has been read, which is retried every 5 seconds until it
    /// works. Nothing stops the retrying sooner, not even cancelling the
    /// task that called this. There is no separate step to open the file:
    /// the store finds it on the first read.
    func start() async {
        await enqueue { [self] in
            while base == nil {
                do {
                    // The store starts watching before it reads, so a
                    // change made after this read is one it will report.
                    try await refresh()
                } catch {
                    log.error("Journal could not be opened: \(error)")
                    state = .error
                    try? await Task.sleep(for: .seconds(5))
                }
            }
        }.value
    }

    // MARK: New sections

    /// How long the user must have been away for a new section to be
    /// started when they come back.
    static let timeAwayBeforeNewSection: TimeInterval = 30 * 60

    /// The app calls this when the user leaves it: when it is no longer the
    /// app in front on the Mac, or goes into the background on iPhone and
    /// iPad.
    func userLeft() {
        leftAt = now()
    }

    /// The app calls this when the user comes back to it. If they were
    /// away for long enough, everything in the editor is old content, and a
    /// new section is started after it, to be saved like any other edit.
    ///
    /// That holds before the journal has been read too. The editor then
    /// has only what was typed since the app was opened, and the section
    /// goes after that. When the journal is read, its text is older still,
    /// and goes above all of it, with a rule of its own: see `refresh`.
    func userReturned() {
        guard let leftAt else { return }
        self.leftAt = nil
        guard now().timeIntervalSince(leftAt) >= Self.timeAwayBeforeNewSection else { return }
        let text = editor.contents
        let newText = TextHelpers.startingNewSection(text)
        if newText != text {
            editor.replaceText(with: newText)
            saveSoon()
        }
        editor.showEnd()
    }

    // MARK: Saving

    /// How long the user can type without a pause before the text is
    /// saved anyway.
    static let longestUnsaved: Duration = .seconds(10)

    /// Sets the text to be saved `delay` from now, in place of any save
    /// already due. Called on every edit, so with the default the text is
    /// saved once the user has stopped typing for 1 second. Every save
    /// reads and writes the whole journal, and saving at pauses keeps that
    /// from happening over and over while they type.
    ///
    /// A save can only be put off so far: it happens no later than
    /// `longestUnsaved` after it first became due. So typing that never
    /// pauses is still saved, every 10 seconds.
    private func saveSoon(within delay: Duration = .seconds(1)) {
        let now = ContinuousClock.now
        let latest = latestSave ?? now + Self.longestUnsaved
        latestSave = latest
        let due = min(now + delay, latest)
        saveTimer?.cancel()
        saveTimer = Task { [weak self] in
            try? await Task.sleep(until: due, clock: .continuous)
            // Cancelled if a later call set a new time, or if `save` was
            // called sooner for another reason.
            guard !Task.isCancelled, let self else { return }
            saveTimer = nil
            await save()
        }
    }

    /// Saves the text now, if it has unsaved changes, and returns once
    /// that is done. Called when a save falls due, and by the app when it
    /// quits or goes into the background.
    ///
    /// The save takes its turn behind any job already under way. See
    /// `enqueue`.
    ///
    /// The store only writes over `base`. If it refuses because the file
    /// holds something else, the file is read and merged straight away
    /// (see `refresh`) and the save is tried again, up to 3 times. So the
    /// text reaches the file even when the store isn't watching, or hasn't
    /// yet reported the other device's change.
    ///
    /// If the save fails for any other reason, it is tried again in 5
    /// seconds.
    func save() async {
        // This save replaces one that was due later.
        saveTimer?.cancel()
        saveTimer = nil
        latestSave = nil
        // Until the journal has been read there is nothing to save over,
        // and this would wait behind the first read, which may be retrying
        // for a long time. The first read sets off a save itself once it has worked.
        guard base != nil else { return }
        await enqueue { [self] in
            // More than one try, in case the file changes again between a
            // refusal and the next try.
            for _ in 1...3 {
                // The text is noted first, because the user can keep
                // typing while the store works.
                let snapshot = text
                guard let old = base, fileIsGone || snapshot != old else { return }
                do {
                    try await store.save(snapshot, replacing: old)
                    // The file now holds `snapshot`.
                    base = snapshot
                    fileIsGone = false
                    // More was typed while the store worked.
                    if isDirty { saveSoon() }
                    return
                } catch JournalStore.StoreError.changedOnDisk {
                    // Refused: the file holds something else. Read it and
                    // merge, then go round again. If the read fails, the
                    // next try is refused as this one was, and the save is
                    // left for the retry below.
                    try? await refresh()
                } catch {
                    log.error("Journal save failed: \(error)")
                    break
                }
            }
            // Not saved. Try again in 5 seconds.
            saveSoon(within: .seconds(5))
        }.value
    }

    // MARK: Changes from outside

    /// Reads the file and brings the editor and `base` up to date with it.
    /// This is the only place the file's text comes into the session.
    ///
    /// The first read, with no `base` yet, starts a new section. Every
    /// read after that goes by the three cases at the top of this file.
    ///
    /// Called at launch, when the store reports a possible change, and
    /// when the store refuses a save. The store also reports each of the
    /// session's own saves, about a second later. The read then finds
    /// nothing new.
    ///
    /// Throws if the file can't be read, having changed nothing.
    private func refresh() async throws {
        let onDisk = try await store.read()
        // The editor's text is taken now, after the read, because the user
        // can keep typing while the store reads.
        let local = text

        guard let old = base else {
            // The first read. Opening the app always starts a new section
            // after what the file holds. Everything in the editor was typed
            // while it was being read, so it is new, and goes in the new
            // section. A missing file is an empty journal.
            let onDisk = onDisk ?? ""
            base = onDisk
            editor.replaceText(with: TextHelpers.startingNewSection(onDisk) + local)
            // With nothing typed, the editor has just gone from empty to
            // the whole journal: show the end, ready to write. Otherwise
            // the caret is in what the user is typing, and `replaceText`
            // has kept it there.
            if local.isEmpty { editor.showEnd() }
            state = .ready
            // Anything typed, or a rule that was added, is unsaved.
            if isDirty { saveSoon() }
            return
        }

        guard let onDisk else {
            // There is no file. If there was one, it has been deleted or
            // moved. That isn't taken for the journal being emptied: the
            // text here may be the only copy left. It stays, counts as
            // unsaved, and is saved as a new file.
            //
            // With an empty `base` there never was a file, and there is
            // nothing to do.
            if !old.isEmpty, !fileIsGone {
                fileIsGone = true
                saveSoon()
            }
            return
        }

        base = onDisk
        fileIsGone = false
        // (has the editor changed?, has the file changed?)
        switch (local != old, onDisk != old) {
        case (_, false):
            // The file holds what it did. If the editor has changed, the
            // save for that is already due.
            break
        case (false, true):
            // Only the file has changed: show its text.
            editor.replaceText(with: onDisk)
        case (true, true):
            // Both have changed: show the two merged. The merged text is
            // unsaved, so a save is set off. If it comes to exactly what
            // the file holds, that save finds nothing to do.
            editor.replaceText(with: TextHelpers.merge(base: old, local: local, remote: onDisk))
            saveSoon()
        }
    }
}
