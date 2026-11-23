// TextHelpers.swift
//
// The text logic for the journal. Nothing here touches files or views, so
// all of it can be tested on its own.
//
// What it offers:
// - `merge(base:local:remote:)`: a three-way merge. JournalSession uses it
//   when the editor and the file have both changed since they last agreed.
// - `union(_:_:)`: a two-way merge that never removes anything.
//   JournalStore uses it to fold another copy of the journal into it.
// - `change(from:to:)` and `remap(cursor:from:to:)`: the editor uses these
//   to show new text with as little disturbance as it can. The first finds
//   the part of the text that actually differs. The second works out where
//   the caret should end up.
// - `startingNewSection(_:)`: JournalSession uses this to start a new
//   section at the end of the journal when the user comes to the app.
//
// Words used in this file:
// - Base, local and remote: in a three-way merge, `base` is the text both
//   sides started from, `local` is what the editor has now, and `remote` is
//   what the file has now.
// - A line: text is compared a whole line at a time. A change within a
//   line counts as that line being removed and another added.
// - A word: a run of letters and digits, or any other single character,
//   such as a space or a newline. Only `merge` looks inside lines, and
//   only at lines both sides changed.
// - A match: a line, or a word, that two texts have in common, with its
//   position in each. Everything else is built on finding matches: see `matches`.
// - An anchor: a non-blank line that appears exactly once in each of two
//   texts, and so must be the same line in both.
//
// The rule throughout: nothing anyone wrote is lost. Where there is no
// telling which of two versions is wanted, both are kept.

import Foundation

enum TextHelpers {
    /// Three-way merge. `local` and `remote` each started as `base`, and
    /// the result has the changes made to both.
    ///
    /// Lines only one side changed are taken from that side. Where both
    /// sides changed the same lines, the words in them are merged the same
    /// way: words only one side changed are taken from that side. So two
    /// edits to different parts of one line both apply.
    ///
    /// Where both sides changed the same words, neither can be preferred,
    /// and the lines are kept in both versions:
    /// - A line either side deleted is dropped.
    /// - A line either side added is kept. `remote`'s go first, so what is
    ///   being typed here stays last.
    ///
    /// With an empty `base`, that comes to `remote` followed by `local`.
    ///
    /// Identical lines can't be told apart. If each side deletes a
    /// different one of two lines that are the same, both go.
    static func merge(base: String, local: String, remote: String) -> String {
        // If one side hasn't changed, the result is exactly the other side.
        // The line merge below would get the lines right, but it ends the
        // text the way `local` ends, which is wrong when `remote` is the
        // one to return.
        if remote == base { return local }
        if local == base || local == remote { return remote }
        let merged = mergeLines(base: lines(base), local: lines(local), remote: lines(remote))
        // The result ends the way `local` does, with or without a final
        // newline, so a caret at the end of the editor's text stays there.
        return text(merged, endingLike: local)
    }

    /// The three-way merge itself, on lists of lines. `merge` is this plus
    /// the splitting and joining. It isn't private so that the tests can
    /// call it directly.
    static func mergeLines(base: [String], local: [String], remote: [String]) -> [String] {
        mergeParts(base: base, local: local, remote: remote) { base, local, remote in
            // Both sides changed these lines. Merge them as words. The
            // newline that ends each line is a word too, so the merged
            // words join back into lines.
            let merged = try? mergeParts(base: words(base), local: words(local), remote: words(remote)) { _, _, _ in
                throw Clash()
            }
            return merged.map { lines($0.joined()) } ?? keepingBoth(base: Array(base), local: Array(local), remote: Array(remote))
        }
    }

    /// Thrown when both sides changed the same words.
    private struct Clash: Error {}

    /// A three-way merge of lists of parts: lines, or words. The parts that
    /// neither side changed divide the lists into stretches. Each stretch
    /// is taken from whichever side changed it. A stretch both sides
    /// changed, in different ways, is given to `clash` to settle.
    private static func mergeParts(
        base: [String], local: [String], remote: [String],
        clash: (_ base: ArraySlice<String>, _ local: ArraySlice<String>, _ remote: ArraySlice<String>) throws -> [String]
    ) rethrows -> [String] {
        // Where each part of `base` is in the other two, if it is there.
        // Both include the pair of ends, which closes the last stretch.
        let inLocal = Dictionary(uniqueKeysWithValues: matches(base, local))
        let inRemote = Dictionary(uniqueKeysWithValues: matches(base, remote))
        var merged: [String] = []
        var start = (base: 0, local: 0, remote: 0)
        for end in 0...base.count {
            // A stretch ends at a part that both sides still have.
            guard let localEnd = inLocal[end], let remoteEnd = inRemote[end] else { continue }
            let was = base[start.base..<end]
            let ours = local[start.local..<localEnd]
            let theirs = remote[start.remote..<remoteEnd]
            if ours == was {
                merged += theirs
            } else if theirs == was || theirs == ours {
                merged += ours
            } else {
                merged += try clash(was, ours, theirs)
            }
            if end < base.count { merged.append(base[end]) }
            start = (end + 1, localEnd + 1, remoteEnd + 1)
        }
        return merged
    }

    /// Settles lines that both sides changed and whose words clash: every
    /// line either side added is kept, and every line either side removed
    /// is dropped. A line the two sides edited differently is one that
    /// both removed and both added, so it is kept in both versions.
    private static func keepingBoth(base: [String], local: [String], remote: [String]) -> [String] {
        let ours = Changes(from: base, to: local)
        let theirs = Changes(from: base, to: remote)
        var merged: [String] = []
        // For each position in `base`: first the lines added just before
        // it, then the base line itself unless either side removed it. The
        // last time round is for lines added after the end of `base`.
        for index in 0...base.count {
            merged += theirs.added[index]
            // If both sides added the same lines here, they count once.
            if ours.added[index] != theirs.added[index] { merged += ours.added[index] }
            if index < base.count, !ours.removed.contains(index), !theirs.removed.contains(index) {
                merged.append(base[index])
            }
        }
        return merged
    }

    /// Two-way merge, for texts with no known common starting point. The
    /// result is `journal` plus every line of `other` that `journal` has no
    /// match for, each put in where `other` has it.
    ///
    /// Nothing is ever removed. Without a common starting point, a line
    /// missing from one text could have been deleted there or added in the
    /// other, and there is no telling which. So a line edited in one text
    /// appears in both versions, and a line moved in one appears in both
    /// places.
    static func union(_ journal: String, _ other: String) -> String {
        let journalLines = lines(journal)
        let otherLines = lines(other)
        // If one text already has every line of the other, in order, that
        // text is the answer. The first check makes folding the same copy
        // in twice harmless. The second returns a copy that is simply
        // further along as it is. The line comparison below could match
        // too few of its lines, and repeat some.
        if isSubsequence(otherLines, of: journalLines) { return journal }
        if isSubsequence(journalLines, of: otherLines) { return other }

        let changes = Changes(from: journalLines, to: otherLines)
        var merged: [String] = []
        for index in 0...journalLines.count {
            merged += changes.added[index]
            if index < journalLines.count { merged.append(journalLines[index]) }
        }
        return text(merged, endingLike: journal)
    }

    // MARK: On screen
    //
    // Positions and ranges here count UTF-16 units, because that is how
    // NSTextView and UITextView count them.

    /// Finds the one stretch in which `old` and `new` differ: the range of
    /// `old` to replace, and the text of `new` to put there. Everything
    /// before and after that stretch is the same in both.
    ///
    /// The editor replaces only that stretch, which leaves the rest of a
    /// long journal laid out as it was.
    static func change(from old: String, to new: String) -> (range: NSRange, text: String) {
        let old = Array(old.utf16)
        let new = Array(new.utf16)
        // How much the two have in common at the start, then at the end.
        // The second is capped so that the two never overlap.
        var prefix = zip(old, new).prefix { $0 == $1 }.count
        var suffix = min(zip(old.reversed(), new.reversed()).prefix { $0 == $1 }.count,
                         min(old.count, new.count) - prefix)
        // An emoji, like some other characters, takes two units, called a
        // surrogate pair. The stretch mustn't start or end between the
        // two: half a pair isn't text. So it is widened to take in both.
        if prefix > 0, UTF16.isLeadSurrogate(old[prefix - 1]) { prefix -= 1 }
        if suffix > 0, UTF16.isTrailSurrogate(old[old.count - suffix]) { suffix -= 1 }
        let text = String(decoding: new[prefix..<(new.count - suffix)], as: UTF16.self)
        return (NSRange(location: prefix, length: old.count - suffix - prefix), text)
    }

    /// Where a caret at `cursor` in `old` should be once the text is `new`,
    /// so that it stays with the text around it.
    ///
    /// - A caret at the very end stays at the very end, so typing carries
    ///   on after whatever arrived.
    /// - Any other caret keeps its place within its line, wherever that
    ///   line now is. Text may have changed both above and below it.
    /// - If its line is gone or changed, it lands where that line was.
    static func remap(cursor: Int, from old: String, to new: String) -> Int {
        guard cursor < old.utf16.count else { return new.utf16.count }
        let units = Array(new.utf16)
        let oldLines = lines(old)
        let newLines = lines(new)
        let oldStarts = starts(of: oldLines)
        // Capped at the length of the text. `starts` allows for a newline
        // after every line, and the last line may not have one.
        let newStarts = starts(of: newLines).map { min($0, units.count) }
        // The caret's line is the last one to start at or before it.
        let line = oldStarts.lastIndex { $0 <= cursor }!
        let pairs = matches(oldLines, newLines)

        var position: Int
        if let pair = pairs.first(where: { $0.0 == line }) {
            // Its line is unchanged: the same distance into it.
            position = newStarts[pair.1] + cursor - oldStarts[line]
        } else {
            // Its line has no match. The line is part of a run of unmatched
            // lines that lies between two matched ones. The caret keeps its
            // distance into that run, but goes no further than the end of
            // the run that took its place.
            let before = pairs.last { $0.0 < line }
            let after = pairs.first { $0.0 > line }!
            let oldRunStart = oldStarts[(before?.0 ?? -1) + 1]
            let newRunStart = newStarts[(before?.1 ?? -1) + 1]
            var newRunEnd = newStarts[after.1]
            // The end of the run's last line, not the start of the next.
            if newRunEnd > newRunStart, units[newRunEnd - 1] == UInt16(UInt8(ascii: "\n")) { newRunEnd -= 1 }
            position = min(newRunStart + cursor - oldRunStart, newRunEnd)
        }
        // Not between the two halves of a surrogate pair. See `change`.
        if position > 0, position < units.count, UTF16.isTrailSurrogate(units[position]) { position -= 1 }
        return position
    }

    /// `text` with a new section started at its end, for the user to write
    /// in. Sections are divided by Markdown rules: lines of three or more
    /// hyphens.
    ///
    /// A rule is added, with a blank line above it and one below it to
    /// write on. Without the one above, Markdown would read the line before
    /// the rule as a heading. Blank lines and spaces that were at the end
    /// of `text` are replaced, not added to.
    ///
    /// If the last section is empty, it will do as the new one, and `text`
    /// is kept as it is, given a final newline if it has none. Spaces, tabs
    /// and blank lines count as empty. The top of the journal starts a
    /// section without a rule, so a journal with nothing in it gets none.
    ///
    /// Either way the result is empty or ends with a newline, so text
    /// added after it starts on a line of its own.
    static func startingNewSection(_ text: String) -> String {
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
        let lastRule = lines.lastIndex { line in
            let marks = line.trimmingCharacters(in: .whitespaces)
            return marks.count >= 3 && marks.allSatisfy { $0 == "-" }
        }
        let lastSection = lines[(lastRule.map { $0 + 1 } ?? 0)...]
        guard lastSection.contains(where: { !$0.allSatisfy(\.isWhitespace) }) else {
            return text.isEmpty || text.last!.isNewline ? text : text + "\n"
        }
        var written = Substring(text)
        while written.last?.isWhitespace == true { written.removeLast() }
        return written + "\n\n---\n\n"
    }

    /// The position at which each line starts, and one more entry at the
    /// end: the position just after the last line and its newline.
    private static func starts(of lines: [String]) -> [Int] {
        var starts = [0]
        for line in lines {
            starts.append(starts.last! + line.utf16.count + 1)
        }
        return starts
    }

    // MARK: Lines

    /// Splits text into lines. A newline at the very end finishes the last
    /// line. It doesn't start an empty one. So "a\n" and "a" are both one
    /// line, and "" is no lines.
    private static func lines(_ text: String) -> [String] {
        // Text that comes from a text view is an NSString underneath, and
        // about ten times slower to split and compare. This turns it into
        // a native Swift string once. It costs nothing when the text is
        // native already.
        var text = text
        text.makeContiguousUTF8()
        var lines = text.components(separatedBy: "\n")
        if lines.last == "" { lines.removeLast() }
        return lines
    }

    /// Splits lines into words. A word is a run of letters and digits, or
    /// any other single character. Each line's words are followed by a
    /// newline, so joining all the words gives the lines back.
    private static func words(_ lines: ArraySlice<String>) -> [String] {
        var words: [String] = []
        var inWord = false
        for character in lines.map({ $0 + "\n" }).joined() {
            let continuesWord = inWord && (character.isLetter || character.isNumber)
            if continuesWord { words[words.count - 1].append(character) } else { words.append(String(character)) }
            inWord = character.isLetter || character.isNumber
        }
        return words
    }

    /// Joins lines back into text, with a newline after each. The final
    /// newline is then taken off unless `model` ends with one, so that the
    /// result ends the way `model` does. A blank last line is the
    /// exception: it keeps its newline, because without it the blank line
    /// wouldn't be there at all.
    ///
    /// The newline is looked for, and taken off, as a Unicode scalar and
    /// not as a character. To Swift a Windows line ending, "\r\n", is a
    /// single character, and isn't equal to "\n".
    private static func text(_ lines: [String], endingLike model: String) -> String {
        var joined = lines.map { $0 + "\n" }.joined()
        if model.unicodeScalars.last != "\n", lines.last != "", !joined.isEmpty {
            joined.unicodeScalars.removeLast()
        }
        return joined
    }

    // MARK: Comparing

    /// Whether every line of `part` appears in `whole`, in the same order,
    /// with or without other lines in between.
    private static func isSubsequence(_ part: [String], of whole: [String]) -> Bool {
        var remaining = part[...]
        for line in whole where line == remaining.first {
            remaining.removeFirst()
        }
        return remaining.isEmpty
    }

    /// The difference between two lists of lines: what was removed from the
    /// old list, and what was added to it.
    private struct Changes {
        /// The positions, in the old list, of the lines that aren't in the
        /// new one.
        var removed = Set<Int>()
        /// The lines that are only in the new list, grouped by where they
        /// go. `added[i]` holds the lines to put just before old line `i`.
        /// The last entry, `added[old.count]`, holds the lines that go
        /// after all the old ones.
        var added: [[String]]

        init(from old: [String], to new: [String]) {
            added = Array(repeating: [], count: old.count + 1)
            var oldStart = 0
            var newStart = 0
            // Between one match and the next, every old line was removed
            // and every new line was added.
            for (oldMatch, newMatch) in TextHelpers.matches(old, new) {
                removed.formUnion(oldStart..<oldMatch)
                added[oldMatch] = Array(new[newStart..<newMatch])
                oldStart = oldMatch + 1
                newStart = newMatch + 1
            }
        }
    }

    /// Finds the lines `a` and `b` have in common. It does as well for
    /// lists of words. Returns them as pairs of
    /// positions, one in `a` and one in `b`, in the order they occur. The
    /// last pair is always the two ends, `(a.count, b.count)`, which
    /// callers use as a final boundary.
    ///
    /// It works in two steps:
    /// 1. Anchors are matched first. An anchor is a non-blank line that
    ///    appears exactly once in each text, so it must be the same line
    ///    in both.
    /// 2. Between one anchor and the next, lines are matched for as long
    ///    as they agree, counting forward from the first anchor and back
    ///    from the second.
    ///
    /// Nothing else is matched, and that is deliberate. A line that
    /// repeats, such as a blank one, can't tie together two passages that
    /// have nothing else in common. It also keeps the work quick however
    /// much the texts differ, unless thousands of lines have changed
    /// places.
    private static func matches(_ a: [String], _ b: [String]) -> [(Int, Int)] {
        let countInA = Dictionary(a.map { ($0, 1) }, uniquingKeysWith: +)
        let countInB = Dictionary(b.map { ($0, 1) }, uniquingKeysWith: +)
        func isAnchor(_ line: String) -> Bool {
            countInA[line] == 1 && countInB[line] == 1 && !line.allSatisfy(\.isWhitespace)
        }
        // Anchors that the two texts have in a different order can't all
        // be matches. The standard diff finds the fewest to leave out.
        var moved = Set<String>()
        for case .remove(_, let line, _) in b.filter(isAnchor).difference(from: a.filter(isAnchor)) {
            moved.insert(line)
        }
        func anchorPositions(in lines: [String]) -> [Int] {
            lines.indices.filter { isAnchor(lines[$0]) && !moved.contains(lines[$0]) }
        }

        var matches: [(Int, Int)] = []
        var startA = 0
        var startB = 0
        let ends = [(a.count, b.count)]
        for (endA, endB) in zip(anchorPositions(in: a), anchorPositions(in: b)) + ends {
            let betweenA = a[startA..<endA]
            let betweenB = b[startB..<endB]
            let forward = zip(betweenA, betweenB).prefix { $0 == $1 }.count
            let backward = zip(betweenA.dropFirst(forward).reversed(), betweenB.dropFirst(forward).reversed())
                .prefix { $0 == $1 }.count
            matches += (0..<forward).map { (startA + $0, startB + $0) }
            matches += (0..<backward).map { (endA - backward + $0, endB - backward + $0) }
            matches.append((endA, endB))
            startA = endA + 1
            startB = endB + 1
        }
        return matches
    }
}
