//
//  StorageRecoveryTests.swift
//  Recovery behavior for pinboards, stacks, shelf persistence, and storage launch ordering.
//  Every test uses an isolated temporary directory and never touches the real pasteboard or app data.
//

import Darwin
import XCTest
@testable import ShakeBoard

@MainActor
final class StorageRecoveryTests: XCTestCase {
    private enum TestError: Error { case injected }

    private var tmp: URL!
    private var defaults: UserDefaults!
    private var defaultsSuite: String!
    private var now = Date(timeIntervalSince1970: 1_900_000_000)

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardStorageRecovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defaultsSuite = "ShakeBoardStorageRecovery-\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.removePersistentDomain(forName: defaultsSuite)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: defaultsSuite)
        try? FileManager.default.removeItem(at: tmp)
    }

    private func base(_ label: String) throws -> URL {
        let url = tmp.appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func file(_ name: String, in directory: URL, bytes: Data? = nil) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try (bytes ?? Data(name.utf8)).write(to: url)
        return url
    }

    private func capture(_ text: String, at date: Date) -> CapturedClipboard {
        let snapshot = RawSnapshot(
            changeCount: 1,
            allTypes: [ClipTypes.plainText],
            items: [[RawRep(type: ClipTypes.plainText, data: Data(text.utf8))]])
        return CapturedClipboard(snapshot: snapshot, sourceBundleID: "com.apple.TextEdit",
                                 sourceAppName: "TextEdit", capturedAt: date)
    }

    @discardableResult
    private func ingest(_ store: ClipStore, _ text: String, at date: Date? = nil,
                        file: StaticString = #filePath, line: UInt = #line) -> Clip {
        let done = expectation(description: "ingest \(text)")
        var result: Clip?
        store.ingest(capture(text, at: date ?? now)) { clip, _ in
            result = clip
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        store.flush()
        return try! XCTUnwrap(result, file: file, line: line)
    }

    private func makeStack(store: ClipStore, base: URL) -> PasteStack {
        PasteStack(store: store, baseDir: base)
    }

    private func launchObjects(at base: URL, pinboardRead: @escaping (URL) throws -> Data = {
        try Data(contentsOf: $0)
    }) -> (RecoveryHold, PinboardStore, PasteStack, ClipStore) {
        let clips = ClipStore(baseDir: base, clock: { [unowned self] in self.now })
        let pinboards = PinboardStore(baseDir: base, clock: { [unowned self] in self.now },
                                      readData: pinboardRead)
        return (RecoveryHold(baseDir: base), pinboards, makeStack(store: clips, base: base), clips)
    }

    private func seedOldClips(at base: URL, names: [String]) -> (ClipStore, [Clip]) {
        let store = ClipStore(baseDir: base, clock: { [unowned self] in self.now })
        store.load()
        let clips = names.enumerated().map { index, name in
            ingest(store, name, at: now.addingTimeInterval(-100 - Double(index)))
        }
        store.flush()
        return (store, clips)
    }

    private func validStack(name: String, clips: [UUID] = []) -> ClipStack {
        ClipStack(name: name, slots: clips.map { StackSlot(clip: $0) }, createdAt: now)
    }

    private func stackData(_ file: StackFile) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(file)
    }

    private func regularFile(_ url: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual(attributes[.type] as? FileAttributeType, .typeRegular, file: file, line: line)
    }

    // MARK: M7 - Pinboard reads

    func testPinboardTransientReadErrorFailsClosedWithoutChangingFileAndLaterRecovers() throws {
        let base = try base("pinboard-transient")
        let seeded = PinboardStore(baseDir: base)
        seeded.load()
        let clipID = UUID()
        let boardID = try XCTUnwrap(seeded.create(name: "Recovery", color: .purple, clipIDs: [clipID]))
        let bytes = try Data(contentsOf: seeded.url)

        let failing = PinboardStore(baseDir: base, readData: { _ in throw TestError.injected })
        failing.load()

        XCTAssertEqual(try Data(contentsOf: failing.url), bytes)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: base.path)
            .filter { $0.hasPrefix("pinboards.json.unreadable-") }.isEmpty)
        XCTAssertTrue(failing.readOnly)
        XCTAssertTrue(failing.retentionUnknown)
        XCTAssertTrue(failing.readFailed)
        XCTAssertTrue(failing.boards.isEmpty)
        XCTAssertNil(failing.setAsideFileName)
        XCTAssertNil(failing.create(name: "Must not save", color: .red))
        XCTAssertTrue(failing.lastSaveFailed)
        XCTAssertEqual(try Data(contentsOf: failing.url), bytes)

        let recovered = PinboardStore(baseDir: base)
        recovered.load()
        XCTAssertEqual(recovered.board(boardID)?.clipIDs, [clipID])
        XCTAssertFalse(recovered.readOnly)
        XCTAssertFalse(recovered.readFailed)
    }

    func testPinboardENOENTReadErrorAfterExistenceFailsClosed() throws {
        let base = try base("pinboard-read-missing")
        let bytes = Data("raced-away".utf8)
        try bytes.write(to: base.appendingPathComponent("pinboards.json"))
        let store = PinboardStore(baseDir: base, readData: { _ in
            throw NSError(domain: NSCocoaErrorDomain, code: NSFileReadNoSuchFileError)
        })

        store.load()

        XCTAssertTrue(store.boards.isEmpty)
        XCTAssertTrue(store.readOnly)
        XCTAssertTrue(store.retentionUnknown)
        XCTAssertTrue(store.readFailed)
        XCTAssertNil(store.setAsideFileName)
        XCTAssertEqual(try Data(contentsOf: store.url), bytes)
    }

    func testPinboardEACCESReadErrorFailsClosedAndLeavesBytesUntouched() throws {
        let base = try base("pinboard-eacces")
        let seeded = PinboardStore(baseDir: base)
        seeded.load()
        let bytes = try Data(contentsOf: seeded.url)
        let store = PinboardStore(baseDir: base, readData: { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        })

        store.load()

        XCTAssertTrue(store.readOnly)
        XCTAssertTrue(store.retentionUnknown)
        XCTAssertTrue(store.readFailed)
        XCTAssertTrue(store.boards.isEmpty)
        XCTAssertNil(store.setAsideFileName)
        XCTAssertEqual(try Data(contentsOf: store.url), bytes)
    }

    // MARK: M7 - StackFile and PasteStack reads

    func testStackFileReadErrorFailsWithoutMovingOrChangingBytes() throws {
        let base = try base("stack-read-error")
        let url = base.appendingPathComponent("stacks.json")
        let bytes = try stackData(StackFile(active: [validStack(name: "Kept")]))
        try bytes.write(to: url)

        let result = StackFile.load(from: url, read: { _ in throw TestError.injected })

        XCTAssertEqual(result, .failed)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: base.path)
            .filter { $0.hasPrefix("stacks.json.unreadable-") }.isEmpty)
    }

    func testStackFileENOENTReadErrorAfterExistenceFailsClosed() throws {
        let base = try base("stack-read-enoent")
        let url = base.appendingPathComponent("stacks.json")
        let bytes = Data("race".utf8)
        try bytes.write(to: url)

        let result = StackFile.load(from: url, read: { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        })

        XCTAssertEqual(result, .failed)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: base.path)
            .filter { $0.hasPrefix("stacks.json.unreadable-") }.isEmpty)
    }

    func testStackFileGarbageIsSetAsideAndNamePointsToOriginalBytes() throws {
        let base = try base("stack-set-aside")
        let url = base.appendingPathComponent("stacks.json")
        let bytes = Data("garbage-one".utf8)
        try bytes.write(to: url)

        let result = StackFile.load(from: url)
        guard case .setAside(let name) = result else {
            return XCTFail("expected setAside, got \(result)")
        }

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent(name)), bytes)
    }

    func testStackFileSameSecondSetAsidesUseDifferentNamesAndKeepBothFiles() throws {
        let base = try base("stack-collision")
        let url = base.appendingPathComponent("stacks.json")
        let fixed = Date(timeIntervalSince1970: 1_900_000_123)
        let move: (URL, URL) throws -> Void = { try FileManager.default.moveItem(at: $0, to: $1) }
        let read: (URL) throws -> Data = { try Data(contentsOf: $0) }
        let firstBytes = Data("garbage-first".utf8)
        let secondBytes = Data("garbage-second".utf8)
        try firstBytes.write(to: url)
        let first = StackFile.load(from: url, read: read, move: move, clock: { fixed })
        try secondBytes.write(to: url)
        let second = StackFile.load(from: url, read: read, move: move, clock: { fixed })
        guard case .setAside(let firstName) = first,
              case .setAside(let secondName) = second else {
            return XCTFail("expected two successful set-asides, got \(first) and \(second)")
        }

        XCTAssertNotEqual(firstName, secondName)
        XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent(firstName)), firstBytes)
        XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent(secondName)), secondBytes)
    }

    func testStackFileMoveFailureLeavesOriginalAndReportsFailure() throws {
        let base = try base("stack-move-failure")
        let url = base.appendingPathComponent("stacks.json")
        let bytes = Data("garbage".utf8)
        try bytes.write(to: url)

        let result = StackFile.load(from: url, move: { _, _ in throw TestError.injected })

        XCTAssertEqual(result, .failed)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testPasteStackReportsSetAsideNameAndResetsItAfterCleanLoad() throws {
        let base = try base("paste-stack-set-aside")
        let clips = ClipStore(baseDir: base)
        clips.load()
        let stack = makeStack(store: clips, base: base)
        try Data("garbage".utf8).write(to: stack.url)

        stack.load()

        let name = try XCTUnwrap(stack.setAsideFileName)
        XCTAssertTrue(name.hasPrefix("stacks.json.unreadable-"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.appendingPathComponent(name).path))
        XCTAssertFalse(stack.readFailed)
        XCTAssertFalse(stack.readOnly)

        XCTAssertTrue(StackFile().save(to: stack.url))
        stack.load()
        XCTAssertNil(stack.setAsideFileName)
        XCTAssertFalse(stack.readFailed)
    }

    func testPasteStackReadErrorIsReadOnlyDoesNotOverwriteAndResetsAfterCleanLoad() throws {
        let base = try base("paste-stack-read-error")
        let clips = ClipStore(baseDir: base)
        clips.load()
        let stack = makeStack(store: clips, base: base)
        let bytes = try stackData(StackFile(active: [validStack(name: "Original")]))
        try bytes.write(to: stack.url)
        XCTAssertEqual(chmod(stack.url.path, 0o000), 0)
        defer { _ = chmod(stack.url.path, 0o600) }

        stack.load()

        XCTAssertTrue(stack.readOnly)
        XCTAssertTrue(stack.readFailed)
        XCTAssertNil(stack.setAsideFileName)
        _ = stack.newStack(name: "Must not write")
        XCTAssertEqual(chmod(stack.url.path, 0o600), 0)
        XCTAssertEqual(try Data(contentsOf: stack.url), bytes)

        stack.load()
        XCTAssertFalse(stack.readOnly)
        XCTAssertFalse(stack.readFailed)
        XCTAssertNil(stack.setAsideFileName)
        XCTAssertEqual(stack.stacks.map(\.name), ["Original"])
    }

    // MARK: M7 - Launch-level recovery hold

    func testPinboardSetAsideHoldSurvivesRestartUntilResumeThenRetentionReturns() throws {
        let base = try base("launch-pinboard-set-aside")
        let (_, seededClips) = seedOldClips(at: base, names: ["old"])
        let old = seededClips[0]
        let pinboards = PinboardStore(baseDir: base)
        pinboards.load()
        try Data("garbage".utf8).write(to: pinboards.url, options: .atomic)

        let first = launchObjects(at: base)
        StorageLaunch.run(hold: first.0, pinboards: first.1, stack: first.2, clipStore: first.3) {
            first.3.maxAge = 1
        }
        let aside = try XCTUnwrap(first.1.setAsideFileName)
        XCTAssertEqual(first.0.setAsideNames, [aside])
        XCTAssertNotNil(first.3.clip(old.id))

        let second = launchObjects(at: base)
        StorageLaunch.run(hold: second.0, pinboards: second.1, stack: second.2, clipStore: second.3) {
            second.3.maxAge = 1
        }
        XCTAssertTrue(second.0.isHeld)
        XCTAssertNotNil(second.3.clip(old.id))
        XCTAssertTrue(StorageLaunch.resumeNormalRetention(
            hold: second.0, pinboards: second.1, stack: second.2, clipStore: second.3))
        second.3.flush()
        XCTAssertNil(second.3.clip(old.id))
        second.3.retentionHeld = { true }
        let thirdOld = ingest(second.3, "old after acknowledgement", at: now.addingTimeInterval(-200))

        let third = launchObjects(at: base)
        StorageLaunch.run(hold: third.0, pinboards: third.1, stack: third.2, clipStore: third.3) {
            third.3.maxAge = 1
        }
        XCTAssertFalse(third.0.isHeld)
        XCTAssertNil(third.3.clip(old.id))
        XCTAssertNil(third.3.clip(thirdOld.id))
    }

    func testResumeAcknowledgesPinboardSetAsideAndPrunesDanglingMembershipSameLaunch() throws {
        let base = try base("resume-pinboard-set-aside")
        let (seededClips, _) = seedOldClips(at: base, names: ["quarantined"])
        let seededBoards = PinboardStore(baseDir: base)
        seededBoards.load()
        try Data("garbage pinboards".utf8).write(to: seededBoards.url, options: .atomic)
        try Data("garbage clips".utf8)
            .write(to: seededClips.dir.appendingPathComponent("clips.json"), options: .atomic)

        let launch = launchObjects(at: base)
        StorageLaunch.run(hold: launch.0, pinboards: launch.1, stack: launch.2, clipStore: launch.3)
        let boardID = try XCTUnwrap(launch.1.defaultBoardID)
        let dangling = UUID()
        XCTAssertTrue(launch.1.retentionUnknown)
        XCTAssertFalse(launch.1.readOnly)
        XCTAssertTrue(launch.1.add([dangling], to: boardID))
        XCTAssertEqual(launch.1.board(boardID)?.clipIDs, [dangling])

        XCTAssertTrue(StorageLaunch.resumeNormalRetention(
            hold: launch.0, pinboards: launch.1, stack: launch.2, clipStore: launch.3))

        XCTAssertFalse(launch.1.retentionUnknown)
        XCTAssertTrue(launch.1.board(boardID)?.clipIDs.isEmpty == true)
    }

    func testResumeKeepsUnreadablePinboardsRetentionUnknownAndDoesNotPrune() throws {
        let base = try base("resume-pinboard-readonly")
        let (seededClips, _) = seedOldClips(at: base, names: ["quarantined"])
        let seededBoards = PinboardStore(baseDir: base)
        seededBoards.load()
        let boardID = try XCTUnwrap(seededBoards.defaultBoardID)
        let dangling = UUID()
        XCTAssertTrue(seededBoards.add([dangling], to: boardID))
        let boardBytes = try Data(contentsOf: seededBoards.url)
        try Data("garbage clips".utf8)
            .write(to: seededClips.dir.appendingPathComponent("clips.json"), options: .atomic)

        let launch = launchObjects(at: base, pinboardRead: { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        })
        StorageLaunch.run(hold: launch.0, pinboards: launch.1, stack: launch.2, clipStore: launch.3)
        XCTAssertTrue(launch.1.readOnly)
        XCTAssertTrue(launch.1.retentionUnknown)

        XCTAssertTrue(StorageLaunch.resumeNormalRetention(
            hold: launch.0, pinboards: launch.1, stack: launch.2, clipStore: launch.3))

        XCTAssertTrue(launch.1.retentionUnknown)
        XCTAssertEqual(try Data(contentsOf: launch.1.url), boardBytes)
        let reloaded = PinboardStore(baseDir: base)
        reloaded.load()
        XCTAssertEqual(reloaded.board(boardID)?.clipIDs, [dangling])
    }

    func testStackSetAsideHoldProtectsOldClipsInSameLaunchAndAcrossRestart() throws {
        let base = try base("launch-stack-set-aside")
        let (_, seededClips) = seedOldClips(at: base, names: ["old stack clip"])
        let old = seededClips[0]
        try Data("garbage".utf8).write(to: base.appendingPathComponent("stacks.json"))

        let first = launchObjects(at: base)
        StorageLaunch.run(hold: first.0, pinboards: first.1, stack: first.2, clipStore: first.3) {
            first.3.maxAge = 1
        }
        let aside = try XCTUnwrap(first.2.setAsideFileName)
        XCTAssertEqual(first.0.setAsideNames, [aside])
        XCTAssertNotNil(first.3.clip(old.id), "the first launch must hold retention before clipStore.load")

        let second = launchObjects(at: base)
        StorageLaunch.run(hold: second.0, pinboards: second.1, stack: second.2, clipStore: second.3) {
            second.3.maxAge = 1
        }
        XCTAssertTrue(second.0.isHeld)
        XCTAssertNotNil(second.3.clip(old.id))
        XCTAssertTrue(StorageLaunch.resumeNormalRetention(
            hold: second.0, pinboards: second.1, stack: second.2, clipStore: second.3))
        second.3.flush()
        XCTAssertNil(second.3.clip(old.id))
        second.3.retentionHeld = { true }
        let thirdOld = ingest(second.3, "old after acknowledgement", at: now.addingTimeInterval(-200))

        let third = launchObjects(at: base)
        StorageLaunch.run(hold: third.0, pinboards: third.1, stack: third.2, clipStore: third.3) {
            third.3.maxAge = 1
        }
        XCTAssertFalse(third.0.isHeld)
        XCTAssertNil(third.3.clip(thirdOld.id))
    }

    func testPinboardReadErrorHoldKeepsAllClipsAndWorkingRestartHonorsPins() throws {
        let base = try base("launch-pinboard-read-error")
        let (_, clips) = seedOldClips(at: base, names: ["pinned", "loose"])
        let pinned = clips[0], loose = clips[1]
        let seededBoards = PinboardStore(baseDir: base)
        seededBoards.load()
        XCTAssertTrue(seededBoards.add([pinned.id], to: seededBoards.defaultBoardID!))
        let bytes = try Data(contentsOf: seededBoards.url)

        let first = launchObjects(at: base, pinboardRead: { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        })
        StorageLaunch.run(hold: first.0, pinboards: first.1, stack: first.2, clipStore: first.3) {
            first.3.maxAge = 1
        }
        XCTAssertEqual(first.0.setAsideNames, ["pinboards.json (unreadable)"])
        XCTAssertEqual(try Data(contentsOf: first.1.url), bytes)
        XCTAssertNotNil(first.3.clip(pinned.id))
        XCTAssertNotNil(first.3.clip(loose.id))
        XCTAssertTrue(StorageLaunch.resumeNormalRetention(
            hold: first.0, pinboards: first.1, stack: first.2, clipStore: first.3))
        first.3.flush()
        XCTAssertFalse(first.0.isHeld)
        XCTAssertNotNil(first.3.clip(pinned.id), "readOnly must keep retention held after acknowledgement")
        XCTAssertNotNil(first.3.clip(loose.id), "readOnly must keep retention held after acknowledgement")

        let second = launchObjects(at: base)
        StorageLaunch.run(hold: second.0, pinboards: second.1, stack: second.2, clipStore: second.3) {
            second.3.maxAge = 1
        }
        second.3.flush()
        XCTAssertFalse(second.0.isHeld)
        XCTAssertNotNil(second.3.clip(pinned.id))
        XCTAssertNil(second.3.clip(loose.id))
    }

    func testStackReadErrorHoldKeepsAllClipsAndWorkingRestartHonorsStackPins() throws {
        let base = try base("launch-stack-read-error")
        let (_, clips) = seedOldClips(at: base, names: ["stacked", "loose"])
        let stacked = clips[0], loose = clips[1]
        let seedStore = ClipStore(baseDir: base)
        let seedStack = makeStack(store: seedStore, base: base)
        _ = seedStack.newStack(name: "Recovery", clips: [stacked.id])
        let bytes = try Data(contentsOf: seedStack.url)
        XCTAssertEqual(chmod(seedStack.url.path, 0o000), 0)
        defer { _ = chmod(seedStack.url.path, 0o600) }

        let first = launchObjects(at: base)
        StorageLaunch.run(hold: first.0, pinboards: first.1, stack: first.2, clipStore: first.3) {
            first.3.maxAge = 1
        }
        XCTAssertEqual(first.0.setAsideNames, ["stacks.json (unreadable)"])
        XCTAssertTrue(first.2.readOnly)
        XCTAssertEqual(chmod(seedStack.url.path, 0o600), 0)
        XCTAssertEqual(try Data(contentsOf: seedStack.url), bytes)
        XCTAssertNotNil(first.3.clip(stacked.id))
        XCTAssertNotNil(first.3.clip(loose.id))
        XCTAssertTrue(StorageLaunch.resumeNormalRetention(
            hold: first.0, pinboards: first.1, stack: first.2, clipStore: first.3))
        first.3.flush()
        XCTAssertNotNil(first.3.clip(stacked.id))
        XCTAssertNotNil(first.3.clip(loose.id))

        let second = launchObjects(at: base)
        StorageLaunch.run(hold: second.0, pinboards: second.1, stack: second.2, clipStore: second.3) {
            second.3.maxAge = 1
        }
        second.3.flush()
        XCTAssertFalse(second.0.isHeld)
        XCTAssertNotNil(second.3.clip(stacked.id))
        XCTAssertNil(second.3.clip(loose.id))
    }

    func testCleanLaunchNeverPlacesRecoveryHold() throws {
        let base = try base("launch-clean-control")
        let (_, clips) = seedOldClips(at: base, names: ["old unpinned"])
        let old = clips[0]
        let pinboards = PinboardStore(baseDir: base)
        pinboards.load()
        XCTAssertTrue(StackFile().save(to: base.appendingPathComponent("stacks.json")))

        let launch = launchObjects(at: base)
        StorageLaunch.run(hold: launch.0, pinboards: launch.1, stack: launch.2, clipStore: launch.3) {
            launch.3.maxAge = 1
        }
        launch.3.flush()

        XCTAssertFalse(launch.0.isHeld)
        XCTAssertFalse(FileManager.default.fileExists(atPath: launch.0.url.path))
        XCTAssertNil(launch.3.clip(old.id))
    }

    func testPinboardSetAsideHoldLeavesDanglingStackReferencesUntouched() throws {
        let base = try base("pinboard-set-aside-dangling")
        let clips = ClipStore(baseDir: base)
        clips.load()
        let dangling = UUID()
        let stack = makeStack(store: clips, base: base)
        let stackID = stack.newStack(name: "Dangling", clips: [dangling])
        let stackBytes = try Data(contentsOf: stack.url)
        try Data("garbage".utf8).write(to: base.appendingPathComponent("pinboards.json"))

        let hold = RecoveryHold(baseDir: base)
        let boards = PinboardStore(baseDir: base)
        let reloadedStack = makeStack(store: clips, base: base)
        StorageLaunch.run(hold: hold, pinboards: boards, stack: reloadedStack, clipStore: clips)
        let boardID = try XCTUnwrap(boards.defaultBoardID)
        XCTAssertTrue(boards.add([dangling], to: boardID))
        let boardBytes = try Data(contentsOf: boards.url)
        StorageLaunch.pruneReferences(hold: hold, pinboards: boards, stack: reloadedStack, clipStore: clips)

        XCTAssertTrue(hold.isHeld)
        XCTAssertEqual(boards.board(boardID)?.clipIDs, [dangling])
        XCTAssertEqual(reloadedStack.stack(stackID)?.clipIDs, [dangling])
        XCTAssertEqual(try Data(contentsOf: boards.url), boardBytes)
        XCTAssertEqual(try Data(contentsOf: reloadedStack.url), stackBytes)
    }

    // MARK: L1 - Shelf recovery

    func testMissingShelfIsFirstRunAndFirstAddSavesNormally() throws {
        let base = try base("shelf-missing")
        let source = try file("first.txt", in: base)
        let model = ShelfModel(baseDir: base, defaults: defaults)

        model.load()
        XCTAssertNil(model.loadProblem)
        XCTAssertFalse(model.isReadOnly)
        XCTAssertEqual(model.add([source]), 1)
        XCTAssertFalse(model.lastSaveFailed)
        XCTAssertTrue(FileManager.default.fileExists(atPath: base.appendingPathComponent("shelf.json").path))
    }

    func testUnreadableShelfDoesNotOverwriteAndWorkingReloadRecovers() throws {
        let base = try base("shelf-unreadable")
        let originalFile = try file("original.txt", in: base)
        let addedFile = try file("added.txt", in: base)
        let seeded = ShelfModel(baseDir: base, defaults: defaults)
        XCTAssertEqual(seeded.add([originalFile]), 1)
        let shelfURL = base.appendingPathComponent("shelf.json")
        let bytes = try Data(contentsOf: shelfURL)
        let unreadable = ShelfModel(baseDir: base, defaults: defaults, readData: { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        })

        unreadable.load()
        XCTAssertEqual(unreadable.loadProblem, .unreadable)
        XCTAssertTrue(unreadable.isReadOnly)
        XCTAssertTrue(unreadable.items.isEmpty)
        XCTAssertEqual(unreadable.add([addedFile], transactional: true), 0)
        XCTAssertEqual(unreadable.add([addedFile]), 1)
        XCTAssertTrue(unreadable.lastSaveFailed)
        XCTAssertEqual(try Data(contentsOf: shelfURL), bytes)

        let recovered = ShelfModel(baseDir: base, defaults: defaults)
        recovered.load()
        XCTAssertNil(recovered.loadProblem)
        XCTAssertFalse(recovered.isReadOnly)
        XCTAssertEqual(recovered.items.map { $0.url.lastPathComponent }, ["original.txt"])
    }

    func testShelfENOENTReadErrorAfterExistenceFailsClosed() throws {
        let base = try base("shelf-read-enoent")
        let shelfURL = base.appendingPathComponent("shelf.json")
        let bytes = Data("race".utf8)
        try bytes.write(to: shelfURL)
        let model = ShelfModel(baseDir: base, defaults: defaults, readData: { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOENT))
        })

        model.load()

        XCTAssertEqual(model.loadProblem, .unreadable)
        XCTAssertTrue(model.isReadOnly)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertTrue(model.lastSaveFailed)
        XCTAssertEqual(try Data(contentsOf: shelfURL), bytes)
        XCTAssertFalse(FileManager.default.fileExists(
            atPath: base.appendingPathComponent("shelf.json.corrupt").path))
    }

    func testCorruptShelfSetAsidesNeverOverwriteEarlierRecoveryFiles() throws {
        let base = try base("shelf-corrupt-collision")
        let shelfURL = base.appendingPathComponent("shelf.json")
        let first = Data("corrupt-first".utf8)
        let second = Data("corrupt-second".utf8)
        try first.write(to: shelfURL)
        let firstLoad = ShelfModel(baseDir: base, defaults: defaults)
        firstLoad.load()
        XCTAssertEqual(firstLoad.loadProblem, .setAside("shelf.json.corrupt"))

        try second.write(to: shelfURL)
        let secondLoad = ShelfModel(baseDir: base, defaults: defaults)
        secondLoad.load()
        XCTAssertEqual(secondLoad.loadProblem, .setAside("shelf.json.corrupt-2"))
        XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent("shelf.json.corrupt")), first)
        let secondAside = base.appendingPathComponent("shelf.json.corrupt-2")
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondAside.path))
        if FileManager.default.fileExists(atPath: secondAside.path) {
            XCTAssertEqual(try Data(contentsOf: secondAside), second)
        }
    }

    func testPreexistingShelfCorruptBackupIsNeverOverwritten() throws {
        let base = try base("shelf-preexisting-backup")
        let legacy = Data("legacy-backup".utf8)
        let current = Data("current-corrupt".utf8)
        try legacy.write(to: base.appendingPathComponent("shelf.json.corrupt"))
        try current.write(to: base.appendingPathComponent("shelf.json"))

        let model = ShelfModel(baseDir: base, defaults: defaults)
        model.load()

        XCTAssertEqual(model.loadProblem, .setAside("shelf.json.corrupt-2"))
        XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent("shelf.json.corrupt")), legacy)
        let aside = base.appendingPathComponent("shelf.json.corrupt-2")
        XCTAssertTrue(FileManager.default.fileExists(atPath: aside.path))
        if FileManager.default.fileExists(atPath: aside.path) {
            XCTAssertEqual(try Data(contentsOf: aside), current)
        }
    }

    func testFutureShelfVersionUsesCollisionSafeSetAside() throws {
        let base = try base("shelf-future")
        let legacy = Data("keep".utf8)
        let future = Data(#"{"version":999,"items":[]}"#.utf8)
        try legacy.write(to: base.appendingPathComponent("shelf.json.corrupt"))
        try future.write(to: base.appendingPathComponent("shelf.json"))

        let model = ShelfModel(baseDir: base, defaults: defaults)
        model.load()

        XCTAssertEqual(model.loadProblem, .setAside("shelf.json.corrupt-2"))
        XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent("shelf.json.corrupt")), legacy)
        let aside = base.appendingPathComponent("shelf.json.corrupt-2")
        XCTAssertTrue(FileManager.default.fileExists(atPath: aside.path))
        if FileManager.default.fileExists(atPath: aside.path) {
            XCTAssertEqual(try Data(contentsOf: aside), future)
        }
    }

    func testShelfMoveFailureIsReadOnlyAndLeavesOriginalBytes() throws {
        let base = try base("shelf-move-failure")
        let shelfURL = base.appendingPathComponent("shelf.json")
        let bytes = Data("corrupt".utf8)
        try bytes.write(to: shelfURL)
        let model = ShelfModel(baseDir: base, defaults: defaults,
                               moveItem: { _, _ in throw TestError.injected })

        model.load()

        XCTAssertEqual(model.loadProblem, .cannotSetAside)
        XCTAssertTrue(model.isReadOnly)
        XCTAssertTrue(FileManager.default.fileExists(atPath: shelfURL.path))
        if FileManager.default.fileExists(atPath: shelfURL.path) {
            XCTAssertEqual(try Data(contentsOf: shelfURL), bytes)
        }
    }

    // MARK: N3 - Symlink characterization

    func testShelfSymlinkLoadsThroughThenAtomicSaveReplacesLinkWithoutChangingTarget() throws {
        let outside = try base("shelf-outside")
        let base = try base("shelf-symlink")
        let original = try file("original.txt", in: outside)
        let added = try file("added.txt", in: base)
        let outsideModel = ShelfModel(baseDir: outside, defaults: defaults)
        XCTAssertEqual(outsideModel.add([original]), 1)
        let target = outside.appendingPathComponent("shelf.json")
        let targetBytes = try Data(contentsOf: target)
        let link = base.appendingPathComponent("shelf.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let model = ShelfModel(baseDir: base, defaults: defaults)
        model.load()
        XCTAssertEqual(model.items.map { $0.url.lastPathComponent }, ["original.txt"])
        XCTAssertEqual(model.add([added]), 1)

        try regularFile(link)
        XCTAssertEqual(try Data(contentsOf: target), targetBytes)
    }

    func testStackSymlinkLoadsThroughThenAtomicSaveReplacesLinkWithoutChangingTarget() throws {
        let outside = try base("stack-outside")
        let base = try base("stack-symlink")
        let target = outside.appendingPathComponent("valid-stacks.json")
        let original = StackFile(active: [validStack(name: "Outside")])
        XCTAssertTrue(original.save(to: target))
        let targetBytes = try Data(contentsOf: target)
        let link = base.appendingPathComponent("stacks.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        guard case .loaded(let loaded) = StackFile.load(from: link) else {
            return XCTFail("StackFile must read through a valid symlink")
        }
        XCTAssertEqual(loaded.active.map(\.name), ["Outside"])

        let clips = ClipStore(baseDir: base)
        clips.load()
        let stack = makeStack(store: clips, base: base)
        stack.load()
        _ = stack.newStack(name: "Local")

        try regularFile(link)
        XCTAssertEqual(try Data(contentsOf: target), targetBytes)
    }

    func testDanglingShelfSymlinkIsFirstRunAndFirstSaveReplacesItWithoutCreatingTarget() throws {
        let base = try base("shelf-dangling")
        let target = tmp.appendingPathComponent("missing-shelf-\(UUID().uuidString).json")
        let link = base.appendingPathComponent("shelf.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let source = try file("first.txt", in: base)
        let model = ShelfModel(baseDir: base, defaults: defaults)

        model.load()
        XCTAssertNil(model.loadProblem)
        XCTAssertTrue(model.items.isEmpty)
        XCTAssertEqual(model.add([source]), 1)

        try regularFile(link)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }

    func testDanglingStackSymlinkIsMissingAndFirstSaveReplacesItWithoutCreatingTarget() throws {
        let base = try base("stack-dangling")
        let target = tmp.appendingPathComponent("missing-stacks-\(UUID().uuidString).json")
        let link = base.appendingPathComponent("stacks.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertEqual(StackFile.load(from: link), .missing)
        let clips = ClipStore(baseDir: base)
        clips.load()
        let stack = makeStack(store: clips, base: base)
        stack.load()
        _ = stack.newStack(name: "First")

        try regularFile(link)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
    }
}
