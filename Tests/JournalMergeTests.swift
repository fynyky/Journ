// JournalMergeTests.swift
//
// Tests for JournalMerge. The property that matters throughout: no text
// that anyone wrote is lost.

import XCTest
@testable import JournSync

final class JournalMergeTests: XCTestCase {
    // MARK: Three-way

    func testOnlyOneSideChanged() {
        XCTAssertEqual(JournalMerge.merge(base: "a\n", local: "a\n", remote: "a\nb\n"), "a\nb\n")
        XCTAssertEqual(JournalMerge.merge(base: "a\n", local: "a\nb\n", remote: "a\n"), "a\nb\n")
    }

    /// The editor starts out empty, so the journal arriving is a remote
    /// change to an empty base. It goes first, on lines of its own.
    func testTextTypedBeforeTheJournalLoadsGoesAfterIt() {
        XCTAssertEqual(JournalMerge.merge(base: "", local: "typed", remote: "a\nb\n"), "a\nb\ntyped")
        XCTAssertEqual(JournalMerge.merge(base: "", local: "typed", remote: "a\nb"), "a\nb\ntyped")
        XCTAssertEqual(JournalMerge.merge(base: "", local: "typed\n", remote: "a\nb"), "a\nb\ntyped\n")
    }

    /// Both devices wrote at the end. The other device's entry goes first,
    /// and the text ends as the local one does, mid-line here.
    func testBothAppended() {
        XCTAssertEqual(JournalMerge.merge(base: "x\n", local: "x\nmac", remote: "x\nphone\n"), "x\nphone\nmac")
        XCTAssertEqual(JournalMerge.merge(base: "x", local: "x\nmac\n", remote: "x\nphone"), "x\nphone\nmac\n")
    }

    func testChangesInDifferentPlacesBothApply() {
        let base = "teh cat\n\nmonday"
        let mac = "teh cat\n\nmonday\n\ntuesday"
        let phone = "the cat\n\nmonday"
        XCTAssertEqual(JournalMerge.merge(base: base, local: mac, remote: phone), "the cat\n\nmonday\n\ntuesday")
    }

    func testDeletionOnOneSideSurvivesAnAdditionOnTheOther() {
        XCTAssertEqual(JournalMerge.merge(base: "a\nb\nc", local: "a\nc", remote: "a\nb\nc\nd"), "a\nc\nd")
    }

    /// Neither edit can be preferred, so both stay.
    func testSameLineEditedBothWaysKeepsBoth() {
        XCTAssertEqual(JournalMerge.merge(base: "a\nb\nc", local: "a\nb mac\nc", remote: "a\nb phone\nc"),
                       "a\nb phone\nb mac\nc")
    }

    /// One side moved a line to the end while the other added one there.
    func testMovedLineStaysMoved() {
        XCTAssertEqual(JournalMerge.merge(base: "a\nb\nc", local: "b\nc\na", remote: "a\nb\nc\nd"), "b\nc\nd\na")
    }

    func testSameAdditionOnBothSidesAppearsOnce() {
        XCTAssertEqual(JournalMerge.merge(base: "a\nz", local: "a\nb\nz\nmac", remote: "a\nb\nz\nphone"),
                       "a\nb\nz\nphone\nmac")
    }

    // MARK: Two-way

    func testUnionOfACopyThatIsAheadIsThatCopy() {
        XCTAssertEqual(JournalMerge.union("a\n", "a\n\nb\n"), "a\n\nb\n")
        XCTAssertEqual(JournalMerge.union("a\n\nb\n", "a\n"), "a\n\nb\n")
        XCTAssertEqual(JournalMerge.union("a", ""), "a")
        XCTAssertEqual(JournalMerge.union("", "a"), "a")
        // As when the journal is made from a copy: it keeps its last newline.
        XCTAssertEqual(JournalMerge.union("", "a\n"), "a\n")
    }

    /// The "---" repeats, so the line comparison can't match it, and would
    /// keep the journal's as well as both of the copy's.
    func testUnionOfACopyThatIsAheadRepeatsNothing() {
        XCTAssertEqual(JournalMerge.union("A\n---\nB\n", "A\nx\n---\n---\ny\nB\n"), "A\nx\n---\n---\ny\nB\n")
    }

    func testUnionEndsAsTheJournalDoes() {
        XCTAssertEqual(JournalMerge.union("a\n", "b"), "a\nb\n")
        XCTAssertEqual(JournalMerge.union("a", "b\n"), "a\nb")
    }

    /// As when a copy has been merged in but couldn't be removed, and so is
    /// merged in again later. Neither blank line is at an end, where it
    /// would be matched.
    func testUnionWithACopyAlreadyMergedInChangesNothing() {
        let merged = JournalMerge.union(JournalMerge.union("---", "\n"), "Gym.\n")
        XCTAssertEqual(merged, "---\n\nGym.\n")
        XCTAssertEqual(JournalMerge.union(merged, "\n"), merged)
        XCTAssertEqual(JournalMerge.union(merged, "Gym.\n"), merged)
    }

    func testUnionKeepsWhatEachCopyAdded() {
        XCTAssertEqual(JournalMerge.union("x\n\nfrom mac\n", "x\n\nfrom phone\n"), "x\n\nfrom mac\nfrom phone\n")
    }

    /// Without an ancestor there's no telling which spelling is newer.
    func testUnionKeepsBothFormsOfAnEditedLine() {
        XCTAssertEqual(JournalMerge.union("teh cat\n\nmonday\n\ntuesday", "the cat\n\nmonday"),
                       "teh cat\nthe cat\n\nmonday\n\ntuesday")
    }

    /// The blank lines are all the two have in common. Matching them would
    /// chop the passages into interleaved pieces.
    func testUnionOfUnrelatedTextsKeepsEachWhole() {
        XCTAssertEqual(JournalMerge.union("one\n\ntwo", "three\n\nfour"), "one\n\ntwo\nthree\n\nfour")
    }

    // MARK: Caret

    func testCaretStaysWithTheTextAroundIt() {
        // Text arriving before the caret pushes it along.
        XCTAssertEqual(JournalMerge.remap(cursor: 5, from: "hello", to: "monday\nhello"), 12)
        // Text arriving after it leaves it alone.
        XCTAssertEqual(JournalMerge.remap(cursor: 2, from: "hello", to: "hello\nmore"), 2)
        // Text arriving exactly at it goes before it.
        XCTAssertEqual(JournalMerge.remap(cursor: 5, from: "hello", to: "hello\nmore"), 10)
        // A caret in text that was removed lands where that text was.
        XCTAssertEqual(JournalMerge.remap(cursor: 4, from: "a\nbbbb\nc", to: "a\nc"), 2)
        // Never between the two halves of an emoji.
        XCTAssertEqual(JournalMerge.remap(cursor: 3, from: "abcd", to: "ab\u{1F600}"), 2)
    }

    /// One sync can change text both above and below the caret. In each of
    /// these it starts just after the "B".
    func testCaretStaysInItsLineWhenTextChangesOnBothSides() {
        XCTAssertEqual(JournalMerge.remap(cursor: 3, from: "A\nB\nC", to: "top\nA\nB\nC\nbottom"), 7)
        // Its line was altered: as far into what took the line's place.
        XCTAssertEqual(JournalMerge.remap(cursor: 3, from: "A\nB mac\nC", to: "top\nA\nB phone\nC"), 7)
        // Its line was removed: where the line was, now the start of "C".
        XCTAssertEqual(JournalMerge.remap(cursor: 3, from: "A\nB\nC", to: "top\nA\nC"), 6)
    }

    // MARK: New section

    func testNewSectionAddsARuleWithABlankLineEachSide() {
        XCTAssertEqual(JournalMerge.startingNewSection("monday"), "monday\n\n---\n\n")
        XCTAssertEqual(JournalMerge.startingNewSection("monday\n"), "monday\n\n---\n\n")
        XCTAssertEqual(JournalMerge.startingNewSection("monday\n\n\n \t\n"), "monday\n\n---\n\n")
        XCTAssertEqual(JournalMerge.startingNewSection("a\n\n---\n\nb"), "a\n\n---\n\nb\n\n---\n\n")
    }

    /// The last section is empty, so it will do. Nothing is changed, not
    /// even the blank space in it, except that a final newline is added if
    /// there is none.
    func testNewSectionIsNotAddedAfterAnEmptyOne() {
        for text in ["a\n\n---\n\n", "a\n---\n", "a\n\n--- \n\n \t\n\n", "a\n\n-----\n"] {
            XCTAssertEqual(JournalMerge.startingNewSection(text), text, text.debugDescription)
        }
        XCTAssertEqual(JournalMerge.startingNewSection("a\n\n---"), "a\n\n---\n")
    }

    /// The top of the journal starts a section without a rule.
    func testNewSectionIsNotAddedToAnEmptyJournal() {
        for text in ["", "\n\n", " \t\n", "---\n\n"] {
            XCTAssertEqual(JournalMerge.startingNewSection(text), text, text.debugDescription)
        }
    }

    /// Only a line of three or more hyphens, and nothing else, is a rule.
    func testNewSectionTellsARuleFromOtherLines() {
        for text in ["a\n--", "a\n--- b", "a\n- - -", "a\n***"] {
            XCTAssertEqual(JournalMerge.startingNewSection(text), text + "\n\n---\n\n", text.debugDescription)
        }
    }

    // MARK: What changed

    func testChangeIsTheOneStretchThatDiffers() {
        let added = JournalMerge.change(from: "a\nb\nc", to: "a\nb\nphone\nc")
        XCTAssertEqual(added.range, NSRange(location: 4, length: 0))
        XCTAssertEqual(added.text, "phone\n")

        let removed = JournalMerge.change(from: "a\nb\nc", to: "a\nc")
        XCTAssertEqual(removed.range, NSRange(location: 2, length: 2))
        XCTAssertEqual(removed.text, "")

        let none = JournalMerge.change(from: "a\nb", to: "a\nb")
        XCTAssertEqual(none.range.length, 0)
        XCTAssertEqual(none.text, "")
    }

    /// The two faces differ only in their second half, and the last pair
    /// only in their first. Either way the whole emoji is replaced.
    func testChangeNeverSplitsAnEmoji() {
        let secondHalf = JournalMerge.change(from: "ab\u{1F600}", to: "ab\u{1F601}")
        XCTAssertEqual(secondHalf.range, NSRange(location: 2, length: 2))
        XCTAssertEqual(secondHalf.text, "\u{1F601}")

        let firstHalf = JournalMerge.change(from: "\u{1F600}", to: "\u{1FA00}")
        XCTAssertEqual(firstHalf.range, NSRange(location: 0, length: 2))
        XCTAssertEqual(firstHalf.text, "\u{1FA00}")
    }

    /// Making the change to the old text gives the new text, exactly.
    func testFuzzChangeTurnsOldIntoNew() {
        var texts = Texts(seed: 4)
        let extras = ["", "\u{1F600}", "caf\u{E9} \u{1F601}", "e\u{301}"]
        for round in 0..<2000 {
            let lines = texts.lines() + [extras[round % extras.count]]
            let old = lines.joined(separator: "\n")
            let new = (round.isMultiple(of: 2) ? texts.edited(lines) : texts.lines()).joined(separator: "\n")
            let change = JournalMerge.change(from: old, to: new)
            XCTAssertEqual((old as NSString).replacingCharacters(in: change.range, with: change.text), new)
        }
    }

    // MARK: Line endings

    /// A Windows line ending is a single character to Swift, and must
    /// still count as ending in a newline.
    func testWindowsLineEndingsAreKept() {
        XCTAssertEqual(JournalMerge.merge(base: "a\r\n", local: "a\r\nb\r\n", remote: "a\r\nc\r\n"), "a\r\nc\r\nb\r\n")
        XCTAssertEqual(JournalMerge.merge(base: "a\r\n", local: "a\r\nb", remote: "a\r\nc\r\n"), "a\r\nc\r\nb")
        XCTAssertEqual(JournalMerge.union("a\r\n", "b\r\n"), "a\r\nb\r\n")
    }

    // MARK: Fuzz

    /// Random texts from a small vocabulary with a fixed seed, so lines
    /// repeat and overlap a lot and runs are repeatable.
    private struct Texts {
        var seed: UInt64
        private let words = ["alpha", "beta", "gamma", "delta", "a", "al", "---", "", "", "beta two", "- item", "# head"]

        /// Linear congruential generator.
        private mutating func next(_ bound: Int) -> Int {
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            return Int((seed >> 33) % UInt64(bound))
        }

        mutating func lines() -> [String] {
            (0..<next(12)).map { _ in words[next(words.count)] }
        }

        /// `lines` with a few lines dropped and a few put in.
        mutating func edited(_ lines: [String]) -> [String] {
            var lines = lines
            for _ in 0..<next(4) {
                if !lines.isEmpty, next(2) == 0 {
                    lines.remove(at: next(lines.count))
                } else {
                    lines.insert(words[next(words.count)], at: next(lines.count + 1))
                }
            }
            return lines
        }
    }

    /// Blank lines aside, since whether a text's last line is blank depends
    /// on how its final newline is read.
    private func solid(_ lines: [String]) -> [String] {
        lines.filter { !$0.isEmpty }
    }

    /// Whether `part` can be made from `whole` by leaving lines out.
    private func isSubsequence(_ part: [String], of whole: [String]) -> Bool {
        var remaining = part[...]
        for line in whole where line == remaining.first {
            remaining.removeFirst()
        }
        return remaining.isEmpty
    }

    /// When only one side changed, the merge is that side, exactly. This
    /// goes through the line comparison rather than the shortcuts in the
    /// string version, so it checks that comparing and re-applying is sound.
    func testFuzzOneSidedChangeIsReproducedExactly() {
        var texts = Texts(seed: 1)
        for _ in 0..<2000 {
            let base = texts.lines()
            let changed = [texts.lines(), texts.edited(base)]
            for side in changed {
                XCTAssertEqual(JournalMerge.mergeLines(base: base, local: side, remote: base), side)
                XCTAssertEqual(JournalMerge.mergeLines(base: base, local: base, remote: side), side)
            }
        }
    }

    /// Every line either side wrote is in the result, and nothing is there
    /// that neither side has.
    func testFuzzThreeWayKeepsEverythingAdded() {
        var texts = Texts(seed: 2)
        for _ in 0..<2000 {
            let base = texts.lines()
            let local = texts.edited(base)
            let remote = texts.edited(base)
            let merged = JournalMerge.mergeLines(base: base, local: local, remote: remote)
            let context = "base \(base) local \(local) remote \(remote) merged \(merged)"
            for line in Set(local + remote).subtracting(base) {
                XCTAssertTrue(merged.contains(line), "lost \(line.debugDescription): \(context)")
            }
            XCTAssertTrue(Set(merged).isSubset(of: Set(local + remote)), context)
            XCTAssertLessThanOrEqual(merged.count, local.count + remote.count, context)
        }
    }

    /// Both copies survive whole and in order, and merging a copy in a
    /// second time changes nothing.
    func testFuzzUnionContainsBothCopies() {
        var texts = Texts(seed: 3)
        for round in 0..<2000 {
            let one = texts.lines()
            let two = round.isMultiple(of: 2) ? texts.lines() : texts.edited(one)
            let journal = one.joined(separator: "\n")
            let other = two.joined(separator: "\n")
            let merged = JournalMerge.union(journal, other)
            let mergedLines = solid(merged.components(separatedBy: "\n"))
            let context = "journal \(journal.debugDescription) other \(other.debugDescription) merged \(merged.debugDescription)"
            XCTAssertTrue(isSubsequence(solid(one), of: mergedLines), context)
            XCTAssertTrue(isSubsequence(solid(two), of: mergedLines), context)
            XCTAssertLessThanOrEqual(mergedLines.count, solid(one).count + solid(two).count, context)
            XCTAssertEqual(JournalMerge.union(journal, journal), journal)
            XCTAssertEqual(JournalMerge.union(merged, other), merged, context)
        }
    }
}
