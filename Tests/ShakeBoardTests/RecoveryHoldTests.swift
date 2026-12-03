//
//  RecoveryHoldTests.swift
//  Recovery hold, retention gates, launch ordering, and dangling references.
//  Every test uses an isolated temporary directory and a private fake pasteboard.
//

import Darwin
import XCTest
@testable import ShakeBoard

@MainActor
final class RecoveryHoldTests: XCTestCase {
    private enum TestError: Error { case injected }

    private var tmp: URL!
    private var pasteboard: FakePasteboard!
    private var previousPasteboard: PasteboardAccess!
    private var now = Date(timeIntervalSince1970: 1_900_000_000)

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardRecoveryHold-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        pasteboard = FakePasteboard()
        previousPasteboard = ClipboardWriter.pasteboard
        ClipboardWriter.pasteboard = pasteboard
    }

    override func tearDownWithError() throws {
        ClipboardWriter.pasteboard = previousPasteboard
        try? FileManager.default.removeItem(at: tmp)
    }

    private func base(_ name: String) throws -> URL {
        let url = tmp.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func capture(_ text: String, at date: Date? = nil) -> CapturedClipboard {
        let snapshot = RawSnapshot(changeCount: 1, allTypes: [ClipTypes.plainText],
                                   items: [[RawRep(type: ClipTypes.plainText, data: Data(text.utf8))]])
        return CapturedClipboard(snapshot: snapshot, sourceBundleID: "com.apple.TextEdit",
                                 sourceAppName: "TextEdit", capturedAt: date ?? now)
    }

    @discardableResult
    private func ingest(_ store: ClipStore, _ text: String, at date: Date? = nil,
                        file: StaticString = #filePath, line: UInt = #line) -> Clip {
        let done = expectation(description: "ingest \(text)")
        var result: Clip?
        store.ingest(capture(text, at: date)) { clip, _ in
            result = clip
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        store.flush()
        return try! XCTUnwrap(result, file: file, line: line)
    }

    private func makeStack(store: ClipStore, base: URL) -> PasteStack {
        let stack = PasteStack(store: store, baseDir: base)
        stack.advanceDelay = 0
        stack.pasteboard = { [unowned self] in self.pasteboard }
        stack.isTrusted = { true }
        return stack
    }

    private func validHoldData(_ names: [String]) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "version": 1,
            "created": "2030-03-17T17:46:40Z",
            "setAside": names,
        ], options: [.sortedKeys])
    }

    private func writeHold(_ names: [String], at base: URL) throws -> Data {
        let data = try validHoldData(names)
        let url = base.appendingPathComponent(RecoveryHold.fileName)
        try data.write(to: url, options: .atomic)
        XCTAssertEqual(chmod(url.path, 0o600), 0)
        return data
    }

    private struct Graph {
        let clips: ClipStore
        let pinboards: PinboardStore
        let stack: PasteStack
        let a: Clip
        let b: Clip
        let c: Clip
        let boardID: UUID
        let stackID: UUID
    }

    private func seedGraph(at base: URL, archiveStack: Bool = false) -> Graph {
        let clips = ClipStore(baseDir: base, clock: { [unowned self] in self.now })
        clips.load()
        let a = ingest(clips, "A", at: now.addingTimeInterval(-30))
        let b = ingest(clips, "B", at: now.addingTimeInterval(-20))
        let c = ingest(clips, "C", at: now.addingTimeInterval(-10))

        let pinboards = PinboardStore(baseDir: base, clock: { [unowned self] in self.now })
        pinboards.load()
        let boardID = pinboards.defaultBoardID!
        XCTAssertTrue(pinboards.add([a.id, b.id], to: boardID))

        let stack = makeStack(store: clips, base: base)
        stack.load()
        let stackID = stack.newStack(name: "Recovery", clips: [b.id, c.id])
        if archiveStack { stack.archive(stackID) }
        clips.flush()
        return Graph(clips: clips, pinboards: pinboards, stack: stack, a: a, b: b, c: c,
                     boardID: boardID, stackID: stackID)
    }

    private func launchObjects(at base: URL, holdIO: RecoveryHoldIO = .live,
                               fileOperations: ClipStore.FileOperations = .live)
        -> (RecoveryHold, PinboardStore, PasteStack, ClipStore) {
        let clips = ClipStore(baseDir: base, clock: { [unowned self] in self.now },
                              fileOperations: fileOperations)
        let boards = PinboardStore(baseDir: base, clock: { [unowned self] in self.now })
        let stack = makeStack(store: clips, base: base)
        return (RecoveryHold(baseDir: base, io: holdIO), boards, stack, clips)
    }

    // MARK: A. RecoveryHold persistence and fail-closed behavior

    func testMissingHoldFileIsNotHeld() throws {
        let base = try base("missing")
        let hold = RecoveryHold(baseDir: base)
        hold.load()
        XCTAssertFalse(hold.isHeld)
        XCTAssertTrue(hold.setAsideNames.isEmpty)
        XCTAssertNil(hold.failClosed)
    }

    func testPlacePersistsPrivateRegularFileAndSurvivesRestart() throws {
        let base = try base("place")
        let hold = RecoveryHold(baseDir: base)
        XCTAssertTrue(hold.place("Clips-quarantine-1"))
        XCTAssertTrue(hold.isHeld)
        XCTAssertEqual(hold.setAsideNames, ["Clips-quarantine-1"])

        let url = base.appendingPathComponent(RecoveryHold.fileName)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        if let attributes = try? FileManager.default.attributesOfItem(atPath: url.path) {
            XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeRegular)
            XCTAssertEqual(((attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1) & 0o777, 0o600)
        }
        if let data = try? Data(contentsOf: url),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            XCTAssertEqual(json["version"] as? Int, 1)
            XCTAssertEqual(json["setAside"] as? [String], ["Clips-quarantine-1"])
        }

        let restarted = RecoveryHold(baseDir: base)
        restarted.load()
        XCTAssertTrue(restarted.isHeld)
        XCTAssertEqual(restarted.setAsideNames, ["Clips-quarantine-1"])
    }

    func testPlaceMergesIdempotentlyRejectsUnsafeNamesAndCapsAtFifty() throws {
        let base = try base("merge")
        let hold = RecoveryHold(baseDir: base)
        XCTAssertTrue(hold.place("Clips-quarantine-1"))
        XCTAssertTrue(hold.place("Clips-quarantine-2"))
        XCTAssertTrue(hold.place("Clips-quarantine-1"))
        XCTAssertFalse(hold.place(""))
        XCTAssertFalse(hold.place("bad/name"))
        XCTAssertFalse(hold.place("bad\0name"))
        XCTAssertFalse(hold.place(String(repeating: "x", count: 201)))
        for index in 3...60 { _ = hold.place("Clips-quarantine-\(index)") }
        XCTAssertEqual(Array(hold.setAsideNames.prefix(2)), ["Clips-quarantine-1", "Clips-quarantine-2"])
        XCTAssertEqual(Set(hold.setAsideNames).count, hold.setAsideNames.count)
        XCTAssertEqual(hold.setAsideNames.count, 50)
        XCTAssertEqual(hold.setAsideNames.last, "Clips-quarantine-50")
    }

    func testLiveReadRejectsNonPrivateHoldWithoutChangingItAndAcceptsPrivateMode() throws {
        let base = try base("hold-permissions")
        let url = base.appendingPathComponent(RecoveryHold.fileName)
        let bytes = try validHoldData(["Clips-quarantine-1"])
        try bytes.write(to: url, options: .atomic)
        XCTAssertEqual(chmod(url.path, 0o644), 0)

        let exposed = RecoveryHold(baseDir: base)
        exposed.load()

        XCTAssertEqual(exposed.failClosed, .unreadable)
        XCTAssertTrue(exposed.isHeld)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        let exposedMode = try XCTUnwrap(
            FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)
        XCTAssertEqual(exposedMode.intValue & 0o777, 0o644)

        XCTAssertEqual(chmod(url.path, 0o600), 0)
        let privateHold = RecoveryHold(baseDir: base)
        privateHold.load()
        XCTAssertNil(privateHold.failClosed)
        XCTAssertTrue(privateHold.isHeld)
        XCTAssertEqual(privateHold.setAsideNames, ["Clips-quarantine-1"])
    }

    func testSymlinkIsUnreadableAndPlaceNeverWritesThroughIt() throws {
        let base = try base("symlink")
        let target = tmp.appendingPathComponent("hold-target-\(UUID().uuidString).json")
        let targetBytes = try validHoldData(["Clips-quarantine-external"])
        try targetBytes.write(to: target)
        let link = base.appendingPathComponent(RecoveryHold.fileName)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let hold = RecoveryHold(baseDir: base)
        hold.load()
        XCTAssertEqual(hold.failClosed, .unreadable)
        XCTAssertTrue(hold.isHeld)
        XCTAssertFalse(hold.place("Clips-quarantine-new"))
        XCTAssertEqual(try Data(contentsOf: target), targetBytes)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: link.path), target.path)
    }

    func testCorruptAndFutureFilesFailClosedWithoutChangingBytes() throws {
        for (label, bytes) in [
            ("corrupt", Data("not json".utf8)),
            ("future", try JSONSerialization.data(withJSONObject: [
                "version": 99, "created": "2030-03-17T17:46:40Z", "setAside": ["Clips-quarantine-1"],
            ], options: [.sortedKeys])),
        ] {
            let base = try base(label)
            let url = base.appendingPathComponent(RecoveryHold.fileName)
            try bytes.write(to: url)
            let hold = RecoveryHold(baseDir: base)
            hold.load()
            XCTAssertEqual(hold.failClosed, .unreadable)
            XCTAssertTrue(hold.isHeld)
            XCTAssertEqual(try Data(contentsOf: url), bytes)
        }
    }

    func testTransientReadFailureLeavesFileAndNextReaderRecoversNames() throws {
        let base = try base("read-failure")
        let bytes = try writeHold(["Clips-quarantine-1"], at: base)
        let failing = RecoveryHoldIO(
            read: { _ in .unreadable },
            write: { _, _ in throw TestError.injected },
            remove: { _ in throw TestError.injected })
        let hold = RecoveryHold(baseDir: base, io: failing)
        hold.load()
        XCTAssertEqual(hold.failClosed, .unreadable)
        XCTAssertTrue(hold.isHeld)
        XCTAssertEqual(try Data(contentsOf: hold.url), bytes)

        let recovered = RecoveryHold(baseDir: base)
        recovered.load()
        XCTAssertEqual(recovered.setAsideNames, ["Clips-quarantine-1"])
        XCTAssertTrue(recovered.isHeld)
    }

    func testWriteFailureFailsClosedAndCreatesNoFile() throws {
        let base = try base("write-failure")
        let io = RecoveryHoldIO(
            read: { _ in .missing },
            write: { _, _ in throw TestError.injected },
            remove: { _ in })
        let hold = RecoveryHold(baseDir: base, io: io)
        XCTAssertFalse(hold.place("Clips-quarantine-1"))
        XCTAssertTrue(hold.isHeld)
        XCTAssertEqual(hold.failClosed, .unwritable)
        XCTAssertFalse(FileManager.default.fileExists(atPath: hold.url.path))
    }

    func testReleaseRemovesFileAndRemoveFailureStaysHeld() throws {
        let successBase = try base("release")
        let success = RecoveryHold(baseDir: successBase)
        XCTAssertTrue(success.place("Clips-quarantine-1"))
        XCTAssertTrue(success.release())
        XCTAssertFalse(success.isHeld)
        XCTAssertTrue(success.setAsideNames.isEmpty)
        XCTAssertNil(success.failClosed)
        XCTAssertFalse(FileManager.default.fileExists(atPath: success.url.path))
        let restarted = RecoveryHold(baseDir: successBase)
        restarted.load()
        XCTAssertFalse(restarted.isHeld)

        let unreadableBase = try base("release-unreadable")
        let unreadableURL = unreadableBase.appendingPathComponent(RecoveryHold.fileName)
        try Data("corrupt".utf8).write(to: unreadableURL)
        let unreadable = RecoveryHold(baseDir: unreadableBase)
        unreadable.load()
        XCTAssertEqual(unreadable.failClosed, .unreadable)
        XCTAssertTrue(unreadable.release())
        XCTAssertNil(unreadable.failClosed)
        XCTAssertFalse(unreadable.isHeld)
        XCTAssertFalse(FileManager.default.fileExists(atPath: unreadableURL.path))

        let failureBase = try base("release-failure")
        let bytes = try writeHold(["Clips-quarantine-2"], at: failureBase)
        let io = RecoveryHoldIO(
            read: { _ in .data(bytes) },
            write: { _, _ in },
            remove: { _ in throw TestError.injected })
        let failure = RecoveryHold(baseDir: failureBase, io: io)
        failure.load()
        XCTAssertFalse(failure.release())
        XCTAssertTrue(failure.isHeld)
        XCTAssertTrue(failure.releaseFailed)
        XCTAssertEqual(try Data(contentsOf: failure.url), bytes)
    }

    // MARK: B. ClipStore quarantine reporting and retention hold

    func testSuccessfulQuarantineReportsNameAndCleanOrFailedLoadsDoNot() throws {
        let successBase = try base("quarantine-last-load")
        let seeded = ClipStore(baseDir: successBase, clock: { [unowned self] in self.now })
        seeded.load()
        _ = ingest(seeded, "payload")
        let index = successBase.appendingPathComponent("Clips/clips.json")
        try Data("garbage".utf8).write(to: index, options: .atomic)
        let quarantining = ClipStore(baseDir: successBase, clock: { [unowned self] in self.now })
        quarantining.load()
        let quarantine = try XCTUnwrap(try quarantining.quarantinedDirs().first)
        XCTAssertEqual(quarantining.quarantinedOnLastLoad, quarantine.lastPathComponent)

        quarantining.load()
        XCTAssertNil(quarantining.quarantinedOnLastLoad, "a later clean load resets last-load reporting")

        _ = ingest(quarantining, "second payload")
        try Data("garbage".utf8).write(to: index, options: .atomic)
        XCTAssertEqual(chmod(successBase.path, 0o500), 0)
        defer { _ = chmod(successBase.path, 0o700) }
        quarantining.load()
        XCTAssertTrue(quarantining.isDegraded)
        XCTAssertNil(quarantining.quarantinedOnLastLoad, "a failed quarantine is not the last successful one")
    }

    func testRetentionHoldProtectsOldAndOverCountClipsAcrossLoadAndPrune() throws {
        let base = try base("retention")
        let seeded = ClipStore(baseDir: base, clock: { [unowned self] in self.now })
        seeded.load()
        let old = ingest(seeded, "old", at: now.addingTimeInterval(-100))
        let newer = ingest(seeded, "newer", at: now.addingTimeInterval(-50))
        seeded.flush()
        let before = try Data(contentsOf: base.appendingPathComponent("Clips/clips.json"))

        let loaded = ClipStore(baseDir: base, clock: { [unowned self] in self.now })
        loaded.maxAge = 1
        loaded.maxCount = 1
        loaded.retentionHeld = { true }
        var willDropCount = 0
        loaded.willDrop = { willDropCount += 1 }
        loaded.load()
        XCTAssertEqual(Set(loaded.clips.map(\.id)), Set([old.id, newer.id]))
        loaded.prune()
        loaded.flush()
        XCTAssertEqual(Set(loaded.clips.map(\.id)), Set([old.id, newer.id]))
        XCTAssertEqual(willDropCount, 0)
        XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent("Clips/clips.json")), before)

        loaded.retentionHeld = { false }
        loaded.prune()
        loaded.flush()
        XCTAssertTrue(loaded.clips.isEmpty)
    }

    func testRetentionHoldDoesNotBlockUserDeleteOrClearAndPinnedStillSurvives() throws {
        let base = try base("user-delete")
        let store = ClipStore(baseDir: base, clock: { [unowned self] in self.now })
        store.load()
        let pinned = ingest(store, "pinned")
        let deleted = ingest(store, "delete")
        let cleared = ingest(store, "clear")
        store.pinned = { [pinned.id] }
        store.retentionHeld = { true }
        store.remove(deleted.id)
        store.flush()
        XCTAssertNil(store.clip(deleted.id))
        XCTAssertTrue(store.clearAll())
        store.flush()
        XCTAssertEqual(store.clips.map(\.id), [pinned.id])
        XCTAssertNil(store.clip(cleared.id))
    }

    func testRetentionHoldStopsEvictionInsideIngest() throws {
        let base = try base("ingest-retention")
        let store = ClipStore(baseDir: base, clock: { [unowned self] in self.now })
        store.load()
        store.maxCount = 1
        let first = ingest(store, "first")
        store.retentionHeld = { true }
        let second = ingest(store, "second")
        XCTAssertEqual(Set(store.clips.map(\.id)), Set([first.id, second.id]))
    }

    // MARK: C. Reference-store prune holds

    func testPinboardPruneHoldLeavesMemoryAndFileBytesUntouched() throws {
        let base = try base("pinboard-prune")
        let boards = PinboardStore(baseDir: base)
        boards.load()
        let id = UUID()
        XCTAssertTrue(boards.add([id], to: boards.defaultBoardID!))
        let before = try Data(contentsOf: boards.url)
        boards.pruneHeld = { true }
        boards.prune(keeping: [])
        XCTAssertEqual(boards.defaultBoard?.clipIDs, [id])
        XCTAssertEqual(try Data(contentsOf: boards.url), before)
        boards.pruneHeld = { false }
        boards.prune(keeping: [])
        XCTAssertTrue(boards.defaultBoard?.clipIDs.isEmpty == true)
        XCTAssertNotEqual(try Data(contentsOf: boards.url), before)
    }

    func testPasteStackPruneHoldLeavesMemoryAndFileBytesUntouched() throws {
        let base = try base("stack-prune")
        let clips = ClipStore(baseDir: base)
        clips.load()
        let stack = makeStack(store: clips, base: base)
        stack.load()
        let missing = UUID()
        let id = stack.newStack(name: "Held", clips: [missing])
        let before = try Data(contentsOf: stack.url)
        stack.pruneHeld = { true }
        stack.prune(keeping: [])
        XCTAssertEqual(stack.stack(id)?.clipIDs, [missing])
        XCTAssertEqual(try Data(contentsOf: stack.url), before)
        stack.pruneHeld = { false }
        stack.prune(keeping: [])
        XCTAssertTrue(stack.stack(id)?.clipIDs.isEmpty == true)
        XCTAssertNotEqual(try Data(contentsOf: stack.url), before)
    }

    // MARK: D. Ordered launch seam

    func testLaunchQuarantinePreservesBoardAndStackReferencesInMemoryAndOnDisk() throws {
        let base = try base("launch-quarantine")
        let graph = seedGraph(at: base)
        let boardBytes = try Data(contentsOf: graph.pinboards.url)
        let stackBytes = try Data(contentsOf: graph.stack.url)
        try Data("garbage".utf8).write(to: base.appendingPathComponent("Clips/clips.json"), options: .atomic)

        let (hold, boards, stack, clips) = launchObjects(at: base)
        StorageLaunch.run(hold: hold, pinboards: boards, stack: stack, clipStore: clips)

        XCTAssertTrue(clips.clips.isEmpty)
        let quarantine = try XCTUnwrap(try clips.quarantinedDirs().first)
        for id in [graph.a.id, graph.b.id, graph.c.id] {
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: quarantine.appendingPathComponent(id.uuidString, isDirectory: true).path))
        }
        XCTAssertTrue(hold.isHeld)
        XCTAssertTrue(FileManager.default.fileExists(atPath: hold.url.path))
        XCTAssertEqual(boards.board(graph.boardID)?.clipIDs, [graph.a.id, graph.b.id])
        XCTAssertEqual(stack.stack(graph.stackID)?.clipIDs, [graph.b.id, graph.c.id])
        XCTAssertEqual(try Data(contentsOf: boards.url), boardBytes)
        XCTAssertEqual(try Data(contentsOf: stack.url), stackBytes)
    }

    func testSecondLaunchReloadsHoldPreservesReferencesAndHoldsRetention() throws {
        let base = try base("two-launch")
        let graph = seedGraph(at: base)
        let boardBytes = try Data(contentsOf: graph.pinboards.url)
        let stackBytes = try Data(contentsOf: graph.stack.url)
        try Data("garbage".utf8).write(to: base.appendingPathComponent("Clips/clips.json"), options: .atomic)

        do {
            let (hold, boards, stack, clips) = launchObjects(at: base)
            StorageLaunch.run(hold: hold, pinboards: boards, stack: stack, clipStore: clips)
            XCTAssertTrue(hold.isHeld)
        }

        let (hold, boards, stack, clips) = launchObjects(at: base)
        StorageLaunch.run(hold: hold, pinboards: boards, stack: stack, clipStore: clips) {
            clips.maxAge = 1
        }
        XCTAssertTrue(hold.isHeld)
        XCTAssertEqual(boards.board(graph.boardID)?.clipIDs, [graph.a.id, graph.b.id])
        XCTAssertEqual(stack.stack(graph.stackID)?.clipIDs, [graph.b.id, graph.c.id])
        XCTAssertEqual(try Data(contentsOf: boards.url), boardBytes)
        XCTAssertEqual(try Data(contentsOf: stack.url), stackBytes)

        let old = ingest(clips, "old after restart", at: now.addingTimeInterval(-100))
        clips.load()
        clips.flush()
        XCTAssertNotNil(clips.clip(old.id))
    }

    func testResumeReleasesHoldThenPrunesRetentionAndDanglingReferences() throws {
        let base = try base("resume")
        let graph = seedGraph(at: base, archiveStack: true)
        let quarantine = base.appendingPathComponent("Clips-quarantine-kept", isDirectory: true)
        graph.clips.flush()
        try FileManager.default.moveItem(at: graph.clips.dir, to: quarantine)
        let current = ClipStore(baseDir: base, clock: { [unowned self] in self.now })
        current.load()
        let old = ingest(current, "old", at: now.addingTimeInterval(-1_000))
        _ = try writeHold([quarantine.lastPathComponent], at: base)
        current.maxAge = 1
        let hold = RecoveryHold(baseDir: base)
        hold.load()

        XCTAssertTrue(StorageLaunch.resumeNormalRetention(
            hold: hold, pinboards: graph.pinboards, stack: graph.stack, clipStore: current))
        current.flush()
        XCTAssertFalse(FileManager.default.fileExists(atPath: hold.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: quarantine.path))
        XCTAssertNil(current.clip(old.id))
        XCTAssertTrue(graph.pinboards.board(graph.boardID)?.clipIDs.isEmpty == true)
        XCTAssertNil(graph.stack.archivedStack(graph.stackID))

        let (thirdHold, thirdBoards, thirdStack, thirdClips) = launchObjects(at: base)
        StorageLaunch.run(hold: thirdHold, pinboards: thirdBoards, stack: thirdStack, clipStore: thirdClips)
        XCTAssertFalse(thirdHold.isHeld)
        XCTAssertTrue(thirdBoards.board(graph.boardID)?.clipIDs.isEmpty == true)
        XCTAssertNil(thirdStack.archivedStack(graph.stackID))
    }

    func testUnwritableHoldFailsClosedAfterQuarantineAndSkipsPruningAndRetention() throws {
        let base = try base("unwritable-hold")
        let graph = seedGraph(at: base)
        try Data("garbage".utf8).write(to: base.appendingPathComponent("Clips/clips.json"), options: .atomic)
        let io = RecoveryHoldIO(
            read: { _ in .missing },
            write: { _, _ in throw TestError.injected },
            remove: { _ in })
        let clips = ClipStore(baseDir: base, clock: { [unowned self] in self.now })
        let boards = PinboardStore(baseDir: base, clock: { [unowned self] in self.now })
        let stack = makeStack(store: clips, base: base)
        var hold: RecoveryHold? = RecoveryHold(baseDir: base, io: io)
        StorageLaunch.run(hold: hold!, pinboards: boards, stack: stack, clipStore: clips)
        XCTAssertTrue(hold?.isHeld == true)
        XCTAssertEqual(hold?.failClosed, .unwritable)
        XCTAssertEqual(boards.board(graph.boardID)?.clipIDs, [graph.a.id, graph.b.id])
        XCTAssertEqual(stack.stack(graph.stackID)?.clipIDs, [graph.b.id, graph.c.id])
        XCTAssertTrue(clips.retentionHeld())
        XCTAssertTrue(boards.pruneHeld())
        XCTAssertTrue(stack.pruneHeld())

        weak var releasedHold = hold
        hold = nil
        XCTAssertNil(releasedHold)
        XCTAssertTrue(clips.retentionHeld(), "providers fail closed if the hold object is gone")
        XCTAssertTrue(boards.pruneHeld(), "providers fail closed if the hold object is gone")
        XCTAssertTrue(stack.pruneHeld(), "providers fail closed if the hold object is gone")
    }

    func testDegradedClipStoreNeverPrunesReferencesOrPlacesHold() throws {
        let base = try base("degraded")
        let a = UUID(), b = UUID()
        let boardSeed = PinboardStore(baseDir: base)
        boardSeed.load()
        let boardID = boardSeed.defaultBoardID!
        XCTAssertTrue(boardSeed.add([a], to: boardID))
        let seedStore = ClipStore(baseDir: base)
        let stackSeed = makeStack(store: seedStore, base: base)
        stackSeed.load()
        let stackID = stackSeed.newStack(name: "Degraded", clips: [b])
        let boardBytes = try Data(contentsOf: boardSeed.url)
        let stackBytes = try Data(contentsOf: stackSeed.url)
        let operations = ClipStore.FileOperations(
            contentsOfDirectory: { _ in throw TestError.injected },
            removeItem: { _ in },
            writeAtomically: { _, _ in })
        let (hold, boards, stack, clips) = launchObjects(at: base, fileOperations: operations)
        StorageLaunch.run(hold: hold, pinboards: boards, stack: stack, clipStore: clips)
        XCTAssertTrue(clips.isDegraded)
        XCTAssertEqual(boards.board(boardID)?.clipIDs, [a])
        XCTAssertEqual(stack.stack(stackID)?.clipIDs, [b])
        XCTAssertEqual(try Data(contentsOf: boards.url), boardBytes)
        XCTAssertEqual(try Data(contentsOf: stack.url), stackBytes)
        XCTAssertFalse(hold.isHeld)
        XCTAssertFalse(FileManager.default.fileExists(atPath: hold.url.path))
    }

    func testClearAndDeleteStillWorkWhileHeldButReferencePruneDoesNotReleaseHold() throws {
        let base = try base("clear-held")
        let store = ClipStore(baseDir: base)
        store.load()
        let deleted = ingest(store, "delete")
        let cleared = ingest(store, "clear")
        let dangling = UUID()
        let boards = PinboardStore(baseDir: base)
        boards.load()
        let boardID = boards.defaultBoardID!
        XCTAssertTrue(boards.add([dangling], to: boardID))
        let stack = makeStack(store: store, base: base)
        stack.load()
        let stackID = stack.newStack(name: "Dangling", clips: [dangling])
        _ = try writeHold(["Clips-quarantine-1"], at: base)
        let hold = RecoveryHold(baseDir: base)
        hold.load()
        store.retentionHeld = { hold.isHeld }
        boards.pruneHeld = { hold.isHeld }
        stack.pruneHeld = { hold.isHeld }

        store.remove(deleted.id)
        XCTAssertTrue(store.clearAll())
        store.flush()
        XCTAssertNil(store.clip(deleted.id))
        XCTAssertNil(store.clip(cleared.id))
        StorageLaunch.pruneReferences(hold: hold, pinboards: boards, stack: stack, clipStore: store)
        XCTAssertEqual(boards.board(boardID)?.clipIDs, [dangling])
        XCTAssertEqual(stack.stack(stackID)?.clipIDs, [dangling])
        XCTAssertTrue(hold.isHeld)
        XCTAssertTrue(FileManager.default.fileExists(atPath: hold.url.path))
    }

    func testLaunchLoadsBoardAndStackPinsBeforeClipRetention() throws {
        for owner in ["board", "stack"] {
            let base = try base("ordering-\(owner)")
            let seeded = ClipStore(baseDir: base, clock: { [unowned self] in self.now })
            seeded.load()
            let old = ingest(seeded, "old \(owner)", at: now.addingTimeInterval(-100))
            let boards = PinboardStore(baseDir: base)
            boards.load()
            let stack = makeStack(store: seeded, base: base)
            stack.load()
            if owner == "board" {
                XCTAssertTrue(boards.add([old.id], to: boards.defaultBoardID!))
            } else {
                _ = stack.newStack(name: "Only stack", clips: [old.id])
            }
            seeded.flush()

            let (hold, launchedBoards, launchedStack, launchedClips) = launchObjects(at: base)
            StorageLaunch.run(hold: hold, pinboards: launchedBoards, stack: launchedStack,
                              clipStore: launchedClips) {
                launchedClips.maxAge = 1
            }
            XCTAssertNotNil(launchedClips.clip(old.id), "\(owner) pin must exist before retention in load")
        }
    }

    func testCleanFirstRunPlacesNoHoldAndPrunesNormally() throws {
        let base = try base("clean")
        let (hold, boards, stack, clips) = launchObjects(at: base)
        StorageLaunch.run(hold: hold, pinboards: boards, stack: stack, clipStore: clips)
        XCTAssertFalse(hold.isHeld)
        XCTAssertFalse(FileManager.default.fileExists(atPath: hold.url.path))
        XCTAssertTrue(boards.defaultBoard?.clipIDs.isEmpty == true)
        XCTAssertTrue(stack.stacks.isEmpty)
        XCTAssertFalse(clips.isDegraded)
    }

    // MARK: E. Dangling-reference safety

    func testDanglingReferencesAreSkippedAcrossBoardsStacksQueueArmingAndBadges() throws {
        let base = try base("dangling")
        let store = ClipStore(baseDir: base)
        store.load()
        let live = ingest(store, "live")
        let missingA = UUID(), missingB = UUID()

        let sections = StripSections.buildBoard(
            clips: store.clips, ids: [missingA, live.id, missingB], query: "",
            kind: { ClipClassifier.kind(of: $0, head: nil) },
            text: { _ in nil }, ocr: { _ in nil })
        XCTAssertEqual(sections.board.map(\.id), [live.id])

        let stack = makeStack(store: store, base: base)
        stack.load()
        let mixed = stack.newStack(name: "Mixed", clips: [missingA, live.id, missingB])
        XCTAssertEqual(stack.entries(of: mixed).map { $0.clip.id }, [live.id])
        stack.debugMarkReady(mixed, cursor: 0)
        XCTAssertEqual(stack.queuedEntries.map { $0.clip.id }, [live.id])
        stack.disarm()

        let allMissing = stack.newStack(name: "All missing", clips: [missingA, missingB])
        _ = stack.arm(allMissing)
        XCTAssertFalse(stack.isReady)
        XCTAssertNotNil(stack.archivedStack(allMissing))
        XCTAssertTrue(stack.entries(of: allMissing).isEmpty)
        XCTAssertTrue(stack.queue.isEmpty)
        XCTAssertTrue(stack.queuedEntries.isEmpty)
    }
}
