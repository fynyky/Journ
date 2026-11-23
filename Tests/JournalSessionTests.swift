// JournalSessionTests.swift
//
// Tests for JournalSession and JournalStore together, on temporary folders:
// one standing in for the iCloud folder, one for the folder on this Mac.
// Another device is played by writing to the journal file directly, and the
// editor by `FakeEditor`.
//
// iCloud itself isn't involved, so conflict versions aren't covered. Several
// tests wait on real timers (the wait before a save, the retry after a
// failure, the second or so the store takes to hear of a change), which is
// why the suite takes the better part of a minute.

import XCTest
@testable import JournSync

/// Holds the text as the text view does in the app.
@MainActor
private final class FakeEditor: JournalSession.Editor {
    var contents = ""
    var onEdit: (() -> Void)?

    /// Each text it was given to show that wasn't what it had already.
    var shown: [String] = []

    /// How many times it was told to show the end of the text.
    var timesEndShown = 0

    func replaceText(with text: String) {
        if text != contents { shown.append(text) }
        contents = text
    }

    func showEnd() {
        timesEndShown += 1
    }
}

///
/// Opening the app starts a new section after a journal that doesn't end
/// with an empty one. That is tested under "New sections". Everywhere else
/// the journal a test launches on ends with a rule, `---`, so that launch
/// adds nothing and the test is left to what it is about.
@MainActor
final class JournalSessionTests: XCTestCase {
    /// The time the sessions are told it is. It stands still unless a test
    /// moves it on.
    private var now = Date()

    private var folder: URL!
    private var cloudFolder: URL { folder.appendingPathComponent("Cloud") }
    private var deviceFolder: URL { folder.appendingPathComponent("Device") }
    private var journal: URL { cloudFolder.appendingPathComponent("Journal.md") }
    private var deviceJournal: URL { deviceFolder.appendingPathComponent("Journal.md") }

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("JournTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cloudFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: deviceFolder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        try FileManager.default.removeItem(at: folder)
    }

    /// A session as a fresh launch would make it, not yet started. A test
    /// that has something to ask of the store passes its own.
    private func makeSession(iCloud: Bool = true, store: JournalStore? = nil) -> JournalSession {
        let store = store ?? JournalStore(deviceFolder: deviceFolder, cloudFolder: iCloud ? cloudFolder : nil)
        return JournalSession(editor: FakeEditor(), store: store, now: { [unowned self] in now })
    }

    /// The editor `makeSession` gave `session`.
    private func editor(of session: JournalSession) -> FakeEditor {
        session.editor as! FakeEditor
    }

    /// The user changes the editor's text to `text`.
    private func type(_ text: String, in session: JournalSession) {
        let editor = editor(of: session)
        editor.contents = text
        editor.onEdit?()
    }

    private func write(_ text: String, to file: URL? = nil) throws {
        try text.write(to: file ?? journal, atomically: true, encoding: .utf8)
    }

    private func text(of file: URL) -> String? {
        try? String(contentsOf: file, encoding: .utf8)
    }

    /// Waits for something that happens by itself, such as a save falling
    /// due. Gives up after fifteen seconds, leaving the assertion that
    /// follows to report what went wrong.
    private func wait(until condition: () -> Bool) async throws {
        for _ in 0..<300 where !condition() {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    // MARK: Launch

    func testLoadsTheJournal() async throws {
        try write("monday\n---\n")
        let session = makeSession()
        XCTAssertEqual(session.state, .loading)
        await session.start()
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(session.text, "monday\n---\n")
        XCTAssertFalse(session.isDirty)
    }

    func testTextTypedBeforeTheJournalLoadsIsAppendedAndSaved() async throws {
        try write("monday\n---\n")
        let session = makeSession()
        type("typed early", in: session)
        await session.start()
        XCTAssertEqual(session.text, "monday\n---\ntyped early")
        try await wait { text(of: journal) == "monday\n---\ntyped early" }
        XCTAssertEqual(text(of: journal), "monday\n---\ntyped early")
    }

    func testAnEmptyJournalIsNotCreatedUntilThereIsText() async throws {
        let session = makeSession()
        await session.start()
        await session.save()
        XCTAssertFalse(session.isDirty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: journal.path))
    }

    // MARK: Edits

    func testTypingIsSavedWithinAFewSeconds() async throws {
        let session = makeSession()
        await session.start()
        type("hello", in: session)
        XCTAssertTrue(session.isDirty)
        try await wait { text(of: journal) == "hello" && !session.isDirty }
        XCTAssertEqual(text(of: journal), "hello")
        XCTAssertFalse(session.isDirty)
    }

    /// As at a quit: a save that is asked for is done at once, without
    /// waiting to fall due.
    func testSaveAskedForIsDoneAtOnce() async throws {
        try write("monday\n---\n")
        let session = makeSession()
        await session.start()
        type("monday\n---\ntyped", in: session)
        await session.save()
        XCTAssertEqual(text(of: journal), "monday\n---\ntyped")
        XCTAssertFalse(session.isDirty)
    }

    /// A quit comes too soon after another device's change for the store
    /// to have said anything of it. The one save merges it all the same.
    func testSaveAskedForMergesAChangeTheSessionHasNotHeardOf() async throws {
        try write("monday\n---\n")
        let session = makeSession()
        await session.start()
        try write("monday\n---\nfrom phone\n")
        type("monday\n---\nfrom mac", in: session)
        await session.save()
        XCTAssertEqual(session.text, "monday\n---\nfrom phone\nfrom mac")
        XCTAssertEqual(text(of: journal), "monday\n---\nfrom phone\nfrom mac")
        XCTAssertFalse(session.isDirty)
    }

    /// Nothing is saved while the user is typing. The save comes a second
    /// after they stop.
    func testTypingIsSavedOnceItPauses() async throws {
        let session = makeSession()
        await session.start()
        // Three seconds of typing.
        for count in 1...20 {
            type(String(repeating: ".", count: count), in: session)
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertNil(text(of: journal))
        }
        try await wait { text(of: journal) != nil }
        XCTAssertEqual(text(of: journal), String(repeating: ".", count: 20))
    }

    /// Typing that never pauses is saved all the same, ten seconds in. And
    /// only then: the store hears of the save about a second afterwards,
    /// which must not set off another.
    func testTypingThatNeverPausesIsSavedAfterTenSeconds() async throws {
        let session = makeSession()
        await session.start()
        let clock = ContinuousClock()
        let started = clock.now
        var saves: [(text: String, at: ContinuousClock.Instant)] = []
        // Fourteen seconds or so of typing.
        for count in 1...90 {
            type(String(repeating: ".", count: count), in: session)
            try await Task.sleep(for: .milliseconds(150))
            if let saved = text(of: journal), saved != saves.last?.text {
                saves.append((saved, clock.now))
            }
        }
        XCTAssertEqual(saves.count, 1)
        if let save = saves.first {
            XCTAssertGreaterThan(started.duration(to: save.at), .seconds(9))
            XCTAssertLessThan(started.duration(to: save.at), .seconds(12))
        }
        try await wait { text(of: journal) == session.text }
        XCTAssertEqual(text(of: journal), String(repeating: ".", count: 90))
    }

    /// A save can be held up for as long as iCloud keeps the file, which is
    /// played here by holding it. The save writes the text as it was when
    /// the save began, and what was typed while it waited is saved next.
    func testTextTypedWhileASaveIsUnderWayIsKeptAndSavedNext() async throws {
        // No journal to begin with. One written just before the store
        // starts watching can still be reported, about a second later, and
        // the read that sets off would then be what waits for the file,
        // with the save behind it.
        let session = makeSession()
        await session.start()
        let held = expectation(description: "The file is held")
        let release = DispatchSemaphore(value: 0)
        let journal = journal
        Thread.detachNewThread {
            NSFileCoordinator().coordinate(writingItemAt: journal, options: [], error: nil) { _ in
                held.fulfill()
                release.wait()
            }
        }
        await fulfillment(of: [held], timeout: 5)
        type("one", in: session)
        let saving = Task { await session.save() }
        // Long enough for the save to get as far as waiting for the file.
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertNil(text(of: journal))
        type("one\ntwo", in: session)

        release.signal()
        await saving.value
        XCTAssertEqual(text(of: journal), "one")
        XCTAssertEqual(session.text, "one\ntwo")
        try await wait { text(of: journal) == "one\ntwo" }
        XCTAssertEqual(text(of: journal), "one\ntwo")
    }

    // MARK: Changes from another device

    func testChangeFromAnotherDeviceReplacesCleanText() async throws {
        try write("monday\n---\n")
        let session = makeSession()
        await session.start()
        try write("monday\n---\ntuesday\n")
        try await wait { session.text == "monday\n---\ntuesday\n" }
        XCTAssertEqual(session.text, "monday\n---\ntuesday\n")
        XCTAssertFalse(session.isDirty)
    }

    func testChangeFromAnotherDeviceMergesWithUnsavedTyping() async throws {
        try write("monday\n---\n")
        let session = makeSession()
        await session.start()
        try write("monday\n---\nfrom phone\n")
        type("monday\n---\nfrom mac", in: session)
        try await wait { text(of: journal) == "monday\n---\nfrom phone\nfrom mac" }
        XCTAssertEqual(session.text, "monday\n---\nfrom phone\nfrom mac")
        XCTAssertEqual(text(of: journal), "monday\n---\nfrom phone\nfrom mac")
    }

    /// The store refuses to write over a change the session hasn't merged.
    /// The session reads the file, merges and saves again. The store is
    /// kept from watching here, so the refusal is the only way the session
    /// can come to know of the change.
    func testSavingNeverOverwritesAChangeFromAnotherDevice() async throws {
        try write("monday\n---\n")
        let store = JournalStore(deviceFolder: deviceFolder, cloudFolder: cloudFolder)
        let session = makeSession(store: store)
        await session.start()
        await store.enterBackgroundForTesting()
        try write("monday\n---\nfrom phone\n")
        type("monday\n---\nfrom mac", in: session)
        try await wait { text(of: journal) == "monday\n---\nfrom phone\nfrom mac" }
        XCTAssertEqual(session.text, "monday\n---\nfrom phone\nfrom mac")
        XCTAssertEqual(text(of: journal), "monday\n---\nfrom phone\nfrom mac")
        XCTAssertFalse(session.isDirty)
    }

    /// As on a new device: the app is open before iCloud delivers the file.
    func testJournalArrivingLaterIsNoticed() async throws {
        let session = makeSession()
        await session.start()
        try write("monday\n")
        try await wait { session.text == "monday\n" }
        XCTAssertEqual(session.text, "monday\n")
    }

    /// As when the file is deleted or moved away on another device. That
    /// isn't the journal being emptied: the text stays and is written back.
    func testJournalThatDisappearsIsWrittenBack() async throws {
        try write("monday\ntuesday\n---\n")
        let session = makeSession()
        await session.start()
        try FileManager.default.removeItem(at: journal)
        try await wait { text(of: journal) == "monday\ntuesday\n---\n" && !session.isDirty }
        XCTAssertEqual(session.text, "monday\ntuesday\n---\n")
        XCTAssertEqual(text(of: journal), "monday\ntuesday\n---\n")
        XCTAssertFalse(session.isDirty)
    }

    /// As when iCloud is turned off and on again. What the file holds on
    /// its return is merged against what it last held, so only the changes
    /// are added, not every line a second time.
    func testJournalThatComesBackChangedIsMergedNotDoubled() async throws {
        try write("monday\n---\n")
        let session = makeSession()
        await session.start()
        try FileManager.default.removeItem(at: journal)
        try await wait { session.isDirty }
        type("monday\n---\nfrom mac", in: session)
        try write("monday\n---\nfrom phone\n")
        try await wait { text(of: journal) == "monday\n---\nfrom phone\nfrom mac" }
        XCTAssertEqual(session.text, "monday\n---\nfrom phone\nfrom mac")
        XCTAssertEqual(text(of: journal), "monday\n---\nfrom phone\nfrom mac")
    }

    // MARK: Conflicts

    func testDuplicateJournalIsMergedInSavedAndRemoved() async throws {
        try write("monday\n")
        try write("started on a new device\n---\n", to: cloudFolder.appendingPathComponent("Journal 2.md"))
        let session = makeSession()
        await session.start()
        try await wait { (try? FileManager.default.contentsOfDirectory(atPath: cloudFolder.path)) == ["Journal.md"] }
        XCTAssertEqual(session.text, "monday\nstarted on a new device\n---\n")
        XCTAssertEqual(text(of: journal), "monday\nstarted on a new device\n---\n")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: cloudFolder.path), ["Journal.md"])
    }

    func testJournalKeptOnThisMacIsMergedIntoTheICloudOne() async throws {
        try write("monday\n")
        try write("written without iCloud\n---\n", to: deviceJournal)
        let session = makeSession()
        await session.start()
        try await wait { !FileManager.default.fileExists(atPath: deviceJournal.path) }
        XCTAssertEqual(text(of: journal), "monday\nwritten without iCloud\n---\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: deviceJournal.path))
    }

    /// As when iCloud is turned on for a device that has been used without
    /// it, and iCloud has no journal yet. The one kept on this Mac becomes
    /// the iCloud journal.
    func testJournalKeptOnThisMacBecomesTheICloudOneIfThereIsNone() async throws {
        try write("written without iCloud\n---\n", to: deviceJournal)
        let session = makeSession()
        await session.start()
        XCTAssertEqual(session.text, "written without iCloud\n---\n")
        XCTAssertFalse(session.isDirty)
        XCTAssertEqual(text(of: journal), "written without iCloud\n---\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: deviceJournal.path))
    }

    /// Only when the journal is first found, though. If it goes missing
    /// later, the one on this Mac must not take its place: it would pass
    /// for the journal with everything else deleted. The text is put back
    /// first, and that one folded into it.
    func testJournalKeptOnThisMacIsNotTakenForOneThatHasGoneMissing() async throws {
        try write("monday\ntuesday\n---\n")
        let session = makeSession()
        await session.start()
        let editor = editor(of: session)
        editor.shown = []
        try write("old stray\n", to: deviceJournal)
        try FileManager.default.removeItem(at: journal)
        try await wait { session.text == "monday\ntuesday\n---\nold stray\n" }
        XCTAssertEqual(editor.shown, ["monday\ntuesday\n---\nold stray\n"])
        XCTAssertEqual(text(of: journal), "monday\ntuesday\n---\nold stray\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: deviceJournal.path))
    }

    func testConflictWhereBothChangedTheSameLineKeepsBoth() async throws {
        try write("monday\nwent for a walk\ntuesday\n---\n")
        try write("monday\nwent for a run\ntuesday\n---\n", to: cloudFolder.appendingPathComponent("Journal 2.md"))
        let session = makeSession()
        await session.start()
        try await wait { text(of: journal) == "monday\nwent for a walk\nwent for a run\ntuesday\n---\n" }
        XCTAssertEqual(text(of: journal), "monday\nwent for a walk\nwent for a run\ntuesday\n---\n")
    }

    /// The journal changes to the other device's text, with this device's
    /// kept beside it as a copy. The editor is shown the two combined, and
    /// never the other device's text alone, with this device's line gone.
    func testConflictReachesTheEditorAsOneChange() async throws {
        try write("monday\nfrom mac\n---\n")
        let session = makeSession()
        await session.start()
        let editor = editor(of: session)
        editor.shown = []
        try write("monday\nfrom mac\n---\n", to: cloudFolder.appendingPathComponent("Journal 2.md"))
        try write("monday\nfrom phone\n---\n")
        try await wait { session.text == "monday\nfrom phone\nfrom mac\n---\n" }
        XCTAssertEqual(editor.shown, ["monday\nfrom phone\nfrom mac\n---\n"])
        XCTAssertEqual(text(of: journal), "monday\nfrom phone\nfrom mac\n---\n")
    }

    /// A copy is folded into the file, not into the editor. So one that
    /// holds the old wording of a line being reworded, as the file does
    /// too, doesn't bring the old wording back.
    func testCopyDoesNotBringBackALineBeingReworded() async throws {
        let copy = cloudFolder.appendingPathComponent("Journal 2.md")
        try write("monday\nwent for a walk\n---\n")
        let store = JournalStore(deviceFolder: deviceFolder, cloudFolder: cloudFolder)
        let session = makeSession(store: store)
        await session.start()
        type("monday\nwent for a long walk\n---\n", in: session)
        try write("monday\nwent for a walk\n---\n", to: copy)
        // The copy is reported at once, not when the system gets round to
        // it, so that it is folded in before the typing is saved. Folded in
        // after that, it would add the old wording to the file.
        store.onChange?()
        try await wait {
            !FileManager.default.fileExists(atPath: copy.path) && text(of: journal) == "monday\nwent for a long walk\n---\n"
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertEqual(session.text, "monday\nwent for a long walk\n---\n")
        XCTAssertEqual(text(of: journal), "monday\nwent for a long walk\n---\n")
    }

    /// With the journal's file gone, a copy must not be made into the
    /// journal: it would pass for the journal with everything else deleted.
    /// The text is put back first, and the copy folded into that.
    func testCopyIsNotTakenForAJournalThatHasGoneMissing() async throws {
        try write("monday\ntuesday\n---\n")
        let session = makeSession()
        await session.start()
        try write("old stray\n", to: cloudFolder.appendingPathComponent("Journal 2.md"))
        try FileManager.default.removeItem(at: journal)
        try await wait { session.text == "monday\ntuesday\n---\nold stray\n" }
        XCTAssertEqual(session.text, "monday\ntuesday\n---\nold stray\n")
        XCTAssertEqual(text(of: journal), "monday\ntuesday\n---\nold stray\n")
    }

    /// Between being found and being removed, one copy gains a line and
    /// another turns up. Neither has been folded in, so both must stay.
    /// The store does the two steps as one, so this takes them separately.
    func testOnlyCopiesThatWereFoldedInAreRemoved() async throws {
        let merged = cloudFolder.appendingPathComponent("Journal 2.md")
        let changed = cloudFolder.appendingPathComponent("Journal 3.md")
        let arrived = cloudFolder.appendingPathComponent("Journal 4.md")
        try write("monday\n")
        let store = JournalStore(deviceFolder: deviceFolder, cloudFolder: cloudFolder)
        try write("two\n", to: merged)
        try write("three\n", to: changed)
        let copies = await store.copiesForTesting()
        XCTAssertEqual(Set(copies.map(\.text)), ["two\n", "three\n"])

        try write("three\nand more\n", to: changed)
        try write("four\n", to: arrived)
        try await store.removeCopiesForTesting(copies)
        XCTAssertFalse(FileManager.default.fileExists(atPath: merged.path))
        XCTAssertEqual(text(of: changed), "three\nand more\n")
        XCTAssertEqual(text(of: arrived), "four\n")
    }

    /// iCloud's duplicates have small numbers. A file like this one is more
    /// likely the user's own, and must not be folded in and removed.
    func testAFileTheUserNamedLikeTheJournalIsLeftAlone() async throws {
        let archive = cloudFolder.appendingPathComponent("Journal 2025.md")
        try write("monday\n---\n")
        try write("last year\n", to: archive)
        let session = makeSession()
        await session.start()
        XCTAssertEqual(session.text, "monday\n---\n")
        XCTAssertEqual(text(of: archive), "last year\n")
    }

    // MARK: New sections

    func testOpeningTheAppStartsANewSection() async throws {
        try write("monday\n")
        let session = makeSession()
        await session.start()
        XCTAssertEqual(session.text, "monday\n\n---\n\n")
        XCTAssertEqual(editor(of: session).timesEndShown, 1)
        try await wait { text(of: journal) == "monday\n\n---\n\n" }
        XCTAssertEqual(text(of: journal), "monday\n\n---\n\n")
    }

    /// The journal already ends with an empty section, so the end is shown
    /// and nothing is changed.
    func testOpeningTheAppOntoAnEmptySectionOnlyShowsTheEnd() async throws {
        try write("monday\n\n---\n")
        let session = makeSession()
        await session.start()
        XCTAssertEqual(session.text, "monday\n\n---\n")
        XCTAssertEqual(editor(of: session).timesEndShown, 1)
        XCTAssertFalse(session.isDirty)
    }

    /// What the file holds is the old content. Text typed while it loads
    /// is new, so it goes in the new section, under the rule. The caret
    /// stays in what is being typed: the end isn't shown.
    func testTextTypedBeforeTheJournalLoadsGoesInTheNewSection() async throws {
        try write("monday\n")
        let session = makeSession()
        type("typed early", in: session)
        await session.start()
        XCTAssertEqual(session.text, "monday\n\n---\n\ntyped early")
        XCTAssertEqual(editor(of: session).timesEndShown, 0)
        try await wait { text(of: journal) == "monday\n\n---\n\ntyped early" }
        XCTAssertEqual(text(of: journal), "monday\n\n---\n\ntyped early")
    }

    /// The same, onto a journal that already ends with an empty section.
    func testTextTypedBeforeTheJournalLoadsGetsNoSecondRule() async throws {
        try write("monday\n\n---\n\n")
        let session = makeSession()
        type("typed early", in: session)
        await session.start()
        XCTAssertEqual(session.text, "monday\n\n---\n\ntyped early")
    }

    func testComingBackSoonLeavesTheJournalAlone() async throws {
        try write("monday\n---\n")
        let session = makeSession()
        await session.start()
        type("monday\n---\ntuesday", in: session)
        session.userLeft()
        now += JournalSession.timeAwayBeforeNewSection - 1
        session.userReturned()
        XCTAssertEqual(session.text, "monday\n---\ntuesday")
        // Once, at launch.
        XCTAssertEqual(editor(of: session).timesEndShown, 1)
    }

    /// Everything in the editor is the old content, text not yet saved
    /// included. The new section goes after all of it.
    func testComingBackAfterLongAwayStartsANewSection() async throws {
        try write("monday\n---\n")
        let session = makeSession()
        await session.start()
        type("monday\n---\ntuesday", in: session)
        XCTAssertTrue(session.isDirty)
        session.userLeft()
        now += JournalSession.timeAwayBeforeNewSection
        session.userReturned()
        XCTAssertEqual(session.text, "monday\n---\ntuesday\n\n---\n\n")
        // At launch, and now.
        XCTAssertEqual(editor(of: session).timesEndShown, 2)
        try await wait { text(of: journal) == "monday\n---\ntuesday\n\n---\n\n" }
        XCTAssertEqual(text(of: journal), "monday\n---\ntuesday\n\n---\n\n")

        // Each time away counts once. Being told again that they are back
        // starts nothing more.
        type("monday\n---\ntuesday\n\n---\n\nwednesday", in: session)
        session.userReturned()
        XCTAssertEqual(session.text, "monday\n---\ntuesday\n\n---\n\nwednesday")
    }

    func testComingBackAfterLongAwayOntoAnEmptySectionOnlyShowsTheEnd() async throws {
        try write("monday\n---\n")
        let session = makeSession()
        await session.start()
        session.userLeft()
        now += JournalSession.timeAwayBeforeNewSection
        session.userReturned()
        XCTAssertEqual(session.text, "monday\n---\n")
        XCTAssertEqual(editor(of: session).timesEndShown, 2)
        XCTAssertFalse(session.isDirty)
    }

    /// The journal is slow to load. What was typed in the meantime is all
    /// the editor has, so after a long time away it is old content, and a
    /// new section goes after it. When the journal does load, its text is
    /// older still: it goes first, with a rule between it and what was
    /// typed.
    func testComingBackAfterLongAwayBeforeTheJournalLoads() async throws {
        try write("monday\n")
        let session = makeSession()
        let editor = editor(of: session)
        // The editor is connected, but the journal can't be read yet.
        try FileManager.default.removeItem(at: journal)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        let opening = Task { await session.start() }
        try await wait { session.state == .error }

        type("typed early", in: session)
        session.userLeft()
        now += JournalSession.timeAwayBeforeNewSection
        session.userReturned()
        XCTAssertEqual(session.text, "typed early\n\n---\n\n")
        XCTAssertEqual(editor.timesEndShown, 1)

        try FileManager.default.removeItem(at: journal)
        try write("monday\n")
        await opening.value
        XCTAssertEqual(session.text, "monday\n\n---\n\ntyped early\n\n---\n\n")
        try await wait { text(of: journal) == session.text }
        XCTAssertEqual(text(of: journal), "monday\n\n---\n\ntyped early\n\n---\n\n")
    }

    /// With nothing typed, there is no old content to put a rule after.
    func testComingBackAfterLongAwayBeforeTheJournalLoadsWithNothingTyped() async throws {
        try write("monday\n")
        let session = makeSession()
        try FileManager.default.removeItem(at: journal)
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        let opening = Task { await session.start() }
        try await wait { session.state == .error }

        session.userLeft()
        now += JournalSession.timeAwayBeforeNewSection
        session.userReturned()
        XCTAssertEqual(session.text, "")

        try FileManager.default.removeItem(at: journal)
        try write("monday\n")
        await opening.value
        XCTAssertEqual(session.text, "monday\n\n---\n\n")
    }

    /// The journal ends with a rule and no newline. What was typed while
    /// it loaded still starts on a line of its own.
    func testTextTypedBeforeTheJournalLoadsStartsOnItsOwnLine() async throws {
        try write("monday\n\n---")
        let session = makeSession()
        type("typed early", in: session)
        await session.start()
        XCTAssertEqual(session.text, "monday\n\n---\ntyped early")
    }

    // MARK: Background
    //
    // The tests run on a Mac, where the app never goes into the background,
    // so the store is told that it has. On iPhone and iPad it hears from
    // iOS, which no test here covers.

    /// In the background the store doesn't watch the file, as iOS wants,
    /// so a change made then is seen only once the app is back. Nothing
    /// asks the session to look: the store says something may have changed.
    func testChangeMadeWhileInTheBackgroundIsSeenOnReturn() async throws {
        try write("monday\n---\n")
        let store = JournalStore(deviceFolder: deviceFolder, cloudFolder: cloudFolder)
        let session = makeSession(store: store)
        await session.start()
        await store.enterBackgroundForTesting()
        try write("monday\n---\ntuesday\n")
        // Longer than the store takes to hear of a change when watching.
        try await Task.sleep(for: .seconds(2))
        XCTAssertEqual(session.text, "monday\n---\n")

        await store.enterForegroundForTesting()
        try await wait { session.text == "monday\n---\ntuesday\n" }
        XCTAssertEqual(session.text, "monday\n---\ntuesday\n")
    }

    /// Back from the background, the store watches as it did before. The
    /// change made while away has been seen by the time the next is made,
    /// so only by watching can the store come to know of that one.
    func testChangesAreSeenAgainAfterAReturnFromTheBackground() async throws {
        try write("monday\n---\n")
        let store = JournalStore(deviceFolder: deviceFolder, cloudFolder: cloudFolder)
        let session = makeSession(store: store)
        await session.start()
        await store.enterBackgroundForTesting()
        try write("monday\n---\ntuesday\n")
        await store.enterForegroundForTesting()
        try await wait { session.text == "monday\n---\ntuesday\n" }

        try write("monday\n---\ntuesday\nwednesday\n")
        try await wait { session.text == "monday\n---\ntuesday\nwednesday\n" }
        XCTAssertEqual(session.text, "monday\n---\ntuesday\nwednesday\n")
    }

    // MARK: Failures

    /// A folder stands in for a journal that exists but can't be read, like
    /// one that isn't downloaded while offline.
    func testJournalThatCannotBeOpenedIsLeftAloneAndOpeningIsRetried() async throws {
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        let session = makeSession()
        type("typed", in: session)
        let opening = Task { await session.start() }
        try await wait { session.state == .error }
        XCTAssertEqual(session.state, .error)
        // Comes straight back, rather than wait behind the opening.
        await session.save()
        XCTAssertEqual(session.text, "typed")
        XCTAssertTrue(session.isDirty)

        try FileManager.default.removeItem(at: journal)
        try write("monday\n---\n")
        await opening.value
        XCTAssertEqual(session.state, .ready)
        try await wait { text(of: journal) == "monday\n---\ntyped" }
        XCTAssertEqual(text(of: journal), "monday\n---\ntyped")
    }

    /// Nothing in the app cancels the task that starts the session, so the
    /// session makes no allowance for it. Opening is retried all the same.
    func testOpeningIsRetriedEvenIfTheTaskThatStartedItIsCancelled() async throws {
        try FileManager.default.createDirectory(at: journal, withIntermediateDirectories: false)
        let session = makeSession()
        let opening = Task { await session.start() }
        try await wait { session.state == .error }

        opening.cancel()
        try FileManager.default.removeItem(at: journal)
        try write("monday\n---\n")
        await opening.value
        XCTAssertEqual(session.state, .ready)
        XCTAssertEqual(session.text, "monday\n---\n")
    }

    func testJournalThatIsNotUTF8IsLeftAlone() async throws {
        let bytes = Data([0x63, 0x61, 0x66, 0xE9, 0x0A])  // "café\n" in Latin-1
        try bytes.write(to: journal)
        let session = makeSession()
        type("typed", in: session)
        Task { await session.start() }
        try await wait { session.state == .error }
        await session.save()
        XCTAssertEqual(session.state, .error)
        XCTAssertEqual(try Data(contentsOf: journal), bytes)
    }

    /// Nothing tells the store when the folder itself becomes writable
    /// again, so only the retry can get this one through.
    func testFailedSaveIsRetried() async throws {
        let session = makeSession()
        await session.start()
        let permissions = try FileManager.default.attributesOfItem(atPath: cloudFolder.path)[.posixPermissions]!
        try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: cloudFolder.path)
        type("typed", in: session)
        await session.save()
        try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: cloudFolder.path)
        XCTAssertTrue(session.isDirty)
        XCTAssertNil(text(of: journal))

        try await wait { text(of: journal) == "typed" && !session.isDirty }
        XCTAssertEqual(text(of: journal), "typed")
        XCTAssertFalse(session.isDirty)
    }

    func testWithoutICloudTheJournalIsKeptOnThisMac() async throws {
        // No iCloud folder is given, and a test process has no iCloud
        // container of its own to find.
        let session = makeSession(iCloud: false)
        await session.start()
        XCTAssertEqual(session.state, .ready)
        type("hello", in: session)
        try await wait { text(of: deviceJournal) == "hello" }
        XCTAssertEqual(text(of: deviceJournal), "hello")
    }
}
