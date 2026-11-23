# Journ

A personal journal for Mac, iPhone and iPad. One long plain-text document
that you keep writing to the bottom of in a distraction-free editor.

## What it does

- **One document.** The journal is a single file, `Journal.md`. Opening the
  app puts the caret at the very end, ready to write.
- **Distraction-free.** A centred column of monospaced text 66 characters
  wide, on a plain background that follows light and dark mode. No toolbar.
  On the Mac the title bar is hidden and View > Enter Full Screen gives you
  the whole screen.
- **iCloud.** The journal lives in the app's iCloud Drive folder ("Journ")
  and syncs between your devices. If two devices write while out of touch,
  both pieces of writing are kept. Without iCloud, the journal is saved on
  the device, and merged into the iCloud journal the next time the app opens
  with iCloud available.

## Building it

You need a Mac with Xcode 16 or later (the app runs on macOS 14 and iOS 17
or later), and an Apple Developer account (iCloud needs one, including for
running on your own devices).

1. Open `Journ.xcodeproj`.
2. Select the **Journ** target > **Signing & Capabilities**.
3. Choose your **Team**.
4. Change the **Bundle Identifier** to one of your own, such as
   `com.yourname.Journ`.
5. In the **iCloud** capability, check that **iCloud Documents** is ticked and
   that the container `iCloud.<your bundle identifier>` is listed and ticked.
   If it is shown in red, click the refresh button, or add it with **+**.
6. Pick **My Mac**, an iPhone or an iPad as the destination and run.

The same target builds for all three. Use the same bundle identifier and
iCloud container everywhere so the devices share one journal.

The first time a container is used, iCloud can take a minute or two before
the "Journ" folder appears in iCloud Drive and on your other devices.

## Tests

The sync code doesn't depend on the rest of the app, so it can be tested from
Terminal. The tests cover the merge, and the session and store working on a
journal in temporary folders. iCloud itself isn't involved, so conflict
versions aren't covered. Some tests wait on real timers, so the suite takes
the better part of a minute.

```bash
swift test
```

## Where things are

| Path | What it is |
| --- | --- |
| `Source/JournApp.swift` | The entry point, and the app delegate that owns the editor and the session, starts the session at launch, and has it save before the app quits on the Mac or goes into the background on iPhone and iPad. |
| `Source/JournalWindow.swift` | The window: the editor, plus a notice when the journal can't be opened. |
| `Source/JournalTextEditor.swift` | The editor: the view the user types into, with a centred column and room below the last line. A scroll view around an NSTextView on the Mac, and a UITextView on iPhone and iPad, sharing their look and text handling. |
| `Source/JournalSession.swift` | The controller: keeps the text in the editor and the text in the file in step. Start here to see how syncing works. |
| `Source/JournalStore.swift` | The store: the journal as one text to read and write. It finds the file, in iCloud or on the device, folds in conflicting copies, and says when something has changed, except while the app is in the background. |
| `Source/TextHelpers.swift` | The text logic: combines texts that have drifted apart, for the session and the store alike, works out what to change on screen, and starts new sections. |
| `Tests/` | Tests for the text logic, the session and the store. |
| `Config/` | `Info.plist` additions, and entitlements for the Mac and for iPhone and iPad. |
