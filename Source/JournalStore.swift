// JournalStore.swift
//
// The store is the only part of the app that touches files. To the rest of
// the app the journal is one piece of text that can be read and saved. The
// store hides what is behind that: where the file is, iCloud, and the extra
// copies of the journal that iCloud can leave beside it.
//
// What it offers:
// - `read()`: the journal's text, or nil if there is no file yet.
// - `save(_:replacing:)`: writes new text, but only if the file still holds
//   the text the caller last saw.
// - `onChange`: called when something else, such as another device, may
//   have changed the file.
//
// The store remembers nothing about the text. Deciding what the text should
// be when the editor and the file differ is JournalSession's job.
//
// Words used in this file:
// - The journal: the file `Journal.md`. It is in the app's iCloud folder
//   or, when iCloud can't be used, in a folder on this device.
// - A copy: another file that holds journal text. See `Copy` for the three
//   kinds.
// - Folding in: adding a copy's lines to the journal, then deleting the
//   copy.
// - A turn with a file: the system lets one process use a file at a time.
//   The app and iCloud's sync process each ask for a turn before reading or
//   writing, so neither sees a half-written file. See `coordinate`.
// - Watching: being registered with the system to be told when a file
//   changes. See the Watching section.
// - Fetching: asking iCloud to download a newer version of a file as soon
//   as it has one. See the Fetching section.
//
// Threads:
// - File work can be slow, because a file may have to download first. None
//   of it runs on the main thread. It runs on `queue`, one piece at a time.
// - The system reports changes on a second queue, `presenterQueue`. So
//   does the fetching query.
// - `onChange` is called on the main thread.
//
// Rules the code keeps to:
// - A file that can't be read is an error, never an empty journal. If it
//   were taken for empty, the next save would wipe it.
// - A missing file is reported as missing, not as empty, for the same
//   reason.
// - A copy is folded into a journal that exists. It is not made into the
//   journal, with one exception: see `adoptDeviceJournal`.
// - When folding, the journal is written before the copy is deleted, so
//   being interrupted in between loses nothing.

import Foundation
#if canImport(UIKit)
import UIKit
#endif

final class JournalStore: NSObject, NSFilePresenter, @unchecked Sendable {
    enum StoreError: Error {
        /// Thrown by `save` when the file no longer holds the text the
        /// caller expected, so saving would overwrite someone else's
        /// change. Nothing was written. `read` gives what the file holds
        /// now.
        case changedOnDisk
    }

    /// A file other than `Journal.md` that holds journal text. There are
    /// three kinds:
    /// - A conflict version. iCloud keeps one when two devices each saved
    ///   the journal without having seen the other's save.
    /// - A numbered duplicate, such as "Journal 2.md". iCloud makes one
    ///   when two devices each created the journal.
    /// - The on-device journal: the one this app kept in a folder on this
    ///   device while iCloud couldn't be used.
    ///
    /// `read` folds every copy into the journal and then removes it.
    struct Copy {
        let text: String

        /// Where the copy came from, which decides how it is removed.
        fileprivate let source: Source

        fileprivate enum Source {
            case version(NSFileVersion)
            case file(URL)
        }
    }

    private static let fileName = "Journal.md"

    /// Called on the main thread when the journal may have changed. It is
    /// only a hint: it doesn't say what changed, and sometimes nothing did.
    /// Call `read` to find out.
    @MainActor var onChange: (() -> Void)?

    /// All file work runs here, off the main thread, one piece at a time.
    /// See `onQueue`.
    private let queue = DispatchQueue(label: "Journ.store", qos: .userInitiated, autoreleaseFrequency: .workItem)

    /// The system reports changes here. See the Watching section.
    ///
    /// It is separate from `queue` because file work can be stuck waiting
    /// for another process to finish with a file, and the system's calls
    /// must not wait behind that. The system requires an `OperationQueue`.
    private let presenterQueue: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()

    /// The folder for the on-device journal.
    private let deviceFolder: URL

    /// The iCloud folder, if one was passed in. Only tests pass one. The
    /// app leaves this nil, and `locateJournal` asks the system instead.
    private let cloudFolder: URL?

    /// Where `Journal.md` is. Nil until `locateJournal` has worked it out.
    private var journal: URL?

    /// The query that fetching runs, held here so that it keeps running.
    /// Nil when the journal isn't in iCloud. See the Fetching section.
    private var cloudQuery: NSMetadataQuery?

    /// Whether the app is in the background, where the store doesn't
    /// watch. Only ever true on iPhone and iPad. See the Watching section.
    private var inBackground = false

    /// The app uses the defaults. Tests pass temporary folders.
    init(
        deviceFolder: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0],
        cloudFolder: URL? = nil
    ) {
        self.deviceFolder = deviceFolder
        self.cloudFolder = cloudFolder
        super.init()
        // On iPhone and iPad, hear when the app goes into the background
        // and when it comes back. See the Watching section.
        #if canImport(UIKit)
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(appDidEnterBackground),
                           name: UIApplication.didEnterBackgroundNotification, object: nil)
        center.addObserver(self, selector: #selector(appWillEnterForeground),
                           name: UIApplication.willEnterForegroundNotification, object: nil)
        #endif
    }

    // MARK: Reading and saving

    /// Returns the journal's text, or nil if there is no `Journal.md`.
    /// Throws if the file is there but can't be read.
    ///
    /// Before returning, folds in any copies (see `Copy`), so the text that
    /// comes back is all of the journal there is:
    /// 1. Every line a copy has that the journal lacks is added. Nothing is
    ///    removed, because there is no telling whether a line missing from
    ///    one of them was deleted there or added in the other.
    /// 2. The journal is written.
    /// 3. The copies are deleted.
    ///
    /// If there is no `Journal.md`, the copies are left alone and nil is
    /// returned. They are not made into a journal. To a caller that had
    /// already read the journal, a journal made from copies would look like
    /// the old one with most of its text deleted.
    func read() async throws -> String? {
        try await onQueue {
            let journal = try self.locateJournal()
            guard let onDisk = try self.coordinate(.reading, journal, Self.contents) else { return nil }
            let copies = self.findCopies(of: journal)
            guard !copies.isEmpty else { return onDisk }

            do {
                // The journal is read again here, in the same turn as the
                // write, in case it changed since the read above.
                let folded = try self.coordinate(.writing, journal) { url -> String? in
                    // Nil if the journal has gone missing since the read
                    // above.
                    guard let current = try Self.contents(of: url) else { return nil }
                    let merged = copies.map(\.text).reduce(current, TextHelpers.union)
                    if merged != current {
                        try Data(merged.utf8).write(to: url, options: .atomic)
                    }
                    return merged
                }
                guard let folded else { return nil }
                // A copy that can't be removed is folded in again next
                // time, which adds nothing new.
                try? self.removeCopies(copies, of: journal)
                return folded
            } catch {
                // Folding failed. The journal is returned as it was read,
                // and the copies are still there for next time.
                return onDisk
            }
        }
    }

    /// Writes `text` to the journal, but only if the file still holds
    /// `expected`: the text the caller last read or saved. If the file
    /// holds anything else, writes nothing and throws `changedOnDisk`. This
    /// is what stops a change from another device being overwritten.
    ///
    /// If there is no file, one is created.
    ///
    /// The check and the write happen in one turn with the file, so nothing
    /// can change it in between.
    func save(_ text: String, replacing expected: String) async throws {
        try await onQueue {
            try self.coordinate(.writing, self.locateJournal()) { url in
                if let onDisk = try Self.contents(of: url), onDisk != expected {
                    throw StoreError.changedOnDisk
                }
                try Data(text.utf8).write(to: url, options: .atomic)
            }
        }
    }

    // MARK: Finding the journal
    //
    // There is no separate step to open the journal. The first `read` or
    // `save` works out where it is.

    /// Returns where `Journal.md` is: in the app's iCloud folder or, if
    /// iCloud is signed out or turned off for this app, in a folder on this
    /// device. Decided on the first call and not changed after that.
    ///
    /// The first call also starts the watching, unless the app is in the
    /// background. That happens before anything is read, so a change made
    /// after the first read is always reported. If the journal is in
    /// iCloud, it starts the fetching too.
    ///
    /// Must be called on `queue`.
    private func locateJournal() throws -> URL {
        if let journal { return journal }
        // The system gives no iCloud folder when iCloud can't be used.
        // Asking can take a while the first time. It is only asked when no
        // folder was passed in, so only the real iCloud folder is fetched
        // for.
        let systemCloudFolder = cloudFolder == nil
            ? FileManager.default.url(forUbiquityContainerIdentifier: nil)?.appendingPathComponent("Documents")
            : nil
        let folder = cloudFolder ?? systemCloudFolder ?? deviceFolder
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let journal = folder.appendingPathComponent(Self.fileName)
        adoptDeviceJournal(as: journal)
        self.journal = journal
        if !inBackground { NSFileCoordinator.addFilePresenter(self) }
        if systemCloudFolder != nil { startFetching() }
        return journal
    }

    /// Where the on-device journal is, or would be.
    private var deviceJournal: URL { deviceFolder.appendingPathComponent(Self.fileName) }

    /// Copies the on-device journal into iCloud to be the journal, if the
    /// journal is in iCloud and iCloud has no `Journal.md` yet. This is
    /// what happens the first time the app runs with iCloud after having
    /// been used without it.
    ///
    /// The on-device file is not deleted here. `read` then finds it as a
    /// copy that adds nothing new, and removes it.
    ///
    /// This is the one place a copy is made into the journal. It is safe
    /// only because it runs once, from `locateJournal`, before anything has
    /// been read. See `read` for why it would not be safe later.
    ///
    /// If iCloud did have a journal that hadn't reached this device yet,
    /// iCloud keeps both files, and the other one turns up as a copy to
    /// fold in.
    ///
    /// Failing here is not an error. The on-device journal stays where it
    /// is, and is folded in once iCloud has a journal.
    private func adoptDeviceJournal(as journal: URL) {
        guard deviceJournal != journal,
              let text = try? coordinate(.reading, deviceJournal, Self.contents),
              !text.isEmpty else { return }
        try? coordinate(.writing, journal) { url in
            // Checked in the same turn as the write, in case a journal has
            // just arrived.
            guard try Self.contents(of: url) == nil else { return }
            try Data(text.utf8).write(to: url, options: .atomic)
        }
    }

    // MARK: Copies

    /// Finds the copies there are now and reads each one. See `Copy` for
    /// the three kinds. A copy that can't be read yet, because it hasn't
    /// downloaded for example, is left out and found again next time.
    ///
    /// Each kind is sorted, so that copies are always folded in the same
    /// order and their lines end up in the same places.
    private func findCopies(of journal: URL) -> [Copy] {
        func text(at url: URL) -> String? {
            try? coordinate(.reading, url, Self.contents)
        }

        // Conflict versions of the journal.
        let versions = (NSFileVersion.unresolvedConflictVersionsOfItem(at: journal) ?? [])
            .sorted { $0.url.path < $1.url.path }

        // Numbered duplicates beside the journal. iCloud's have one or two
        // digits. A longer number, as in "Journal 2025.md", is more likely
        // a file the user made, and is left alone.
        let folder = journal.deletingLastPathComponent()
        var files = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.lastPathComponent.wholeMatch(of: #/Journal \d{1,2}\.md/#) != nil }
            .sorted { $0.path < $1.path }

        // The on-device journal, when the journal itself is in iCloud.
        if deviceJournal != journal { files.append(deviceJournal) }

        return versions.compactMap { version in
            text(at: version.url).map { Copy(text: $0, source: .version(version)) }
        } + files.compactMap { file in
            text(at: file).map { Copy(text: $0, source: .file(file)) }
        }
    }

    /// Deletes copies that `read` has just folded in.
    ///
    /// A file is deleted only if it still holds the text that was folded
    /// in. One that has changed since it was read is left where it is, to
    /// be folded in again.
    private func removeCopies(_ copies: [Copy], of journal: URL) throws {
        for copy in copies {
            switch copy.source {
            case .version(let version):
                // A conflict version belongs to the journal, so it is
                // removed during a turn with the journal. It never changes,
                // so there is nothing to check first.
                try coordinate(.writing, journal) { _ in
                    version.isResolved = true
                    try version.remove()
                }
            case .file(let file):
                try coordinate(.writing, file) { url in
                    guard try Self.contents(of: url) == copy.text else { return }
                    try FileManager.default.removeItem(at: url)
                }
            }
        }
    }

    // MARK: Watching
    //
    // The system can tell an app when a file changes. An object that wants
    // to be told registers as a "file presenter". The store is one: that is
    // what `NSFilePresenter` in its declaration means, and the first four
    // members below are what that protocol asks for.
    //
    // Nothing in this file calls those four, or puts work on
    // `presenterQueue`. The system does, once the store has registered.
    //
    // The store registers in `locateJournal`. On iPhone and iPad it
    // unregisters while the app is in the background, as Apple advises.
    // Before the system lets another process use a file, it checks in with
    // the file's presenters, and an app that is suspended can't answer,
    // which holds the other process up. A change made in the meantime is
    // never reported, so when the app comes back the store calls `onChange`
    // once to make up for it.

    /// What the store watches: the folder the journal is in, not the
    /// journal itself. A presenter for a file that doesn't exist yet is
    /// never told when it appears, which is what happens on a new device.
    /// Watching the folder also reports numbered duplicates arriving.
    var presentedItemURL: URL? { journal?.deletingLastPathComponent() }

    /// The queue the system calls the next two functions on.
    var presentedItemOperationQueue: OperationQueue { presenterQueue }

    /// Called by the system when a file in the folder changes.
    func presentedSubitemDidChange(at url: URL) {
        // Saving passes through temporary files, which have other
        // extensions. Those are ignored.
        if url.pathExtension == "md" { somethingChanged() }
    }

    /// Called by the system when a file in the folder gains a conflict
    /// version.
    func presentedSubitem(at url: URL, didGain version: NSFileVersion) {
        somethingChanged()
    }

    /// Passes the hint on to `onChange`, on the main thread.
    ///
    /// The system also reports the store's own saves, about a second after
    /// each. The read that follows then finds nothing new.
    private func somethingChanged() {
        Task { @MainActor in self.onChange?() }
    }

    /// Records that the app has gone into the background and stops
    /// watching. Must be called on `queue`.
    private func enterBackground() {
        guard !inBackground else { return }
        inBackground = true
        // Until the journal has been located, the store isn't registered.
        // `locateJournal` registers it then, unless the app is in the
        // background.
        guard journal != nil else { return }
        NSFileCoordinator.removeFilePresenter(self)
    }

    /// Records that the app has come back, starts watching again and
    /// reports a possible change made while it was away. Does nothing when
    /// iOS reports the foreground transition at launch. Must be called on
    /// `queue`.
    private func enterForeground() {
        guard inBackground else { return }
        inBackground = false
        guard journal != nil else { return }
        NSFileCoordinator.addFilePresenter(self)
        somethingChanged()
    }

    #if canImport(UIKit)

    // iOS calls these two on the main thread. Each puts its work on `queue`
    // straight away, so the two are handled in the order they happened,
    // even if the queue is still busy with earlier file work.

    @objc private func appDidEnterBackground() {
        queue.async { self.enterBackground() }
    }

    @objc private func appWillEnterForeground() {
        queue.async { self.enterForeground() }
    }

    #endif

    // MARK: Fetching
    //
    // Watching reports a change only once the changed file is on this
    // device. Left to itself, iCloud can take a long time to download a
    // newer version, most of all on iPhone and iPad. But it knows that a
    // newer version exists well before that, and a metadata query is how
    // an app asks it. The store keeps one running, and tells iCloud to
    // download whatever it reports as out of date. When the download
    // lands, the watching reports it as it would any other change.
    //
    // The query is never stopped. While the app is in the background it
    // reports nothing, and it catches up when the app comes back.

    /// Starts the query. Called once, from `locateJournal`, and only when
    /// the journal is in the app's own iCloud folder. A test's stand-in
    /// folder isn't in iCloud, so there is nothing to ask iCloud about.
    private func startFetching() {
        let query = NSMetadataQuery()
        query.searchScopes = [NSMetadataQueryUbiquitousDocumentsScope]
        // The journal and its numbered duplicates.
        query.predicate = NSPredicate(format: "%K LIKE '*.md'", NSMetadataItemFSNameKey)
        // The query reports here, like the watching does.
        query.operationQueue = presenterQueue
        let center = NotificationCenter.default
        // The first report lists every file. Later ones come when any of
        // them changes.
        for name in [Notification.Name.NSMetadataQueryDidFinishGathering, .NSMetadataQueryDidUpdate] {
            center.addObserver(self, selector: #selector(fetchNewerVersions), name: name, object: query)
        }
        cloudQuery = query
        // A query has to be started on the main thread.
        DispatchQueue.main.async { query.start() }
    }

    /// Called by the query, on `presenterQueue`. Tells iCloud to download
    /// every file it has a newer version of.
    ///
    /// The query also reports while a download is under way, so a file can
    /// be asked for more than once. Asking again does nothing.
    @objc private func fetchNewerVersions(_ report: Notification) {
        guard let query = report.object as? NSMetadataQuery else { return }
        // The results must not change while they are being gone through.
        query.disableUpdates()
        defer { query.enableUpdates() }
        for case let item as NSMetadataItem in query.results {
            let status = item.value(forAttribute: NSMetadataUbiquitousItemDownloadingStatusKey) as? String
            guard status != NSMetadataUbiquitousItemDownloadingStatusCurrent,
                  let url = item.value(forAttribute: NSMetadataItemURLKey) as? URL else { continue }
            try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        }
    }

    // MARK: For tests
    //
    // Nothing in the app calls these. They let a test step into the middle
    // of something the store normally does in one go.

    /// The first half of folding: finds the copies there are now.
    func copiesForTesting() async -> [Copy] {
        (try? await onQueue { try self.findCopies(of: self.locateJournal()) }) ?? []
    }

    /// The second half of folding: removes copies. A test calls the two
    /// halves separately so that it can change a copy, or add another, in
    /// between.
    func removeCopiesForTesting(_ copies: [Copy]) async throws {
        try await onQueue { try self.removeCopies(copies, of: self.locateJournal()) }
    }

    /// Tells the store the app has gone into the background. The tests run
    /// on a Mac, where that never happens by itself.
    func enterBackgroundForTesting() async {
        try? await onQueue { self.enterBackground() }
    }

    /// Tells the store the app has come back from the background.
    func enterForegroundForTesting() async {
        try? await onQueue { self.enterForeground() }
    }

    // MARK: The queue and turns with files
    //
    // Two different kinds of taking turns, one inside the other:
    // - `onQueue` is about threads inside the app. It moves work off the
    //   main thread onto `queue`.
    // - `coordinate` is about other processes. It waits until nothing else
    //   on the device, iCloud's sync included, is using a file.
    //
    // `coordinate` can wait a long time, so it is only ever called from
    // work that is already running on `queue`.

    /// Runs `work` on `queue` and pauses the caller until it has finished.
    /// Returns what `work` returned, or throws what it threw.
    private func onQueue<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { continuation.resume(with: Result(catching: work)) }
        }
    }

    private enum Access {
        case reading, writing
    }

    /// Asks the system for a turn with the file at `url`, waits for it,
    /// runs `work`, then gives the file back. If the file is in iCloud and
    /// hasn't been downloaded, waits for the download too.
    ///
    /// The calling thread does nothing else while it waits. Must be called
    /// on `queue`.
    private func coordinate<T>(_ access: Access, _ url: URL, _ work: (URL) throws -> T) throws -> T {
        var result: Result<T, Error>?
        func run(_ url: URL) {
            result = Result { try work(url) }
        }
        // Naming the store as the presenter tells the system not to report
        // the store's own access back to it.
        let coordinator = NSFileCoordinator(filePresenter: self)
        var failure: NSError?
        switch access {
        case .reading:
            coordinator.coordinate(readingItemAt: url, options: [], error: &failure, byAccessor: run)
        case .writing:
            coordinator.coordinate(writingItemAt: url, options: [], error: &failure, byAccessor: run)
        }
        // `result` is nil if the system never gave a turn. `failure` then
        // says why.
        guard let result else { throw failure ?? CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    /// Returns the text of the file at `url`, or nil if there is no such
    /// file. Throws for any other failure, including text that isn't UTF-8.
    private static func contents(of url: URL) throws -> String? {
        do {
            return try String(contentsOf: url, encoding: .utf8)
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        }
    }
}
