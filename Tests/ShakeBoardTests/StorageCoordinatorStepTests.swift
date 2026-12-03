//
//  StorageCoordinatorStepTests.swift
//  Focused coverage for storage-integrity coordinator follow-ups.
//  Every store uses an injected temporary base directory.
//

import Darwin
import XCTest
@testable import ShakeBoard

final class ClearHistoryMessageTests: XCTestCase {
    private func text(_ pinned: Int = 0, _ configure: (inout SettingsAlerts.Inputs) -> Void = { _ in }) -> String {
        var inputs = SettingsAlerts.Inputs()
        configure(&inputs)
        return ClearHistoryMessage.text(pinnedCount: pinned, inputs: inputs)
    }

    func testNormalMessagesKeepCurrentWording() {
        XCTAssertEqual(text(), "This can't be undone.")
        XCTAssertEqual(text(3), "Pinned cards are kept. This can't be undone.")
    }

    func testQuarantinedHistoryFolderIsNamedWithAndWithoutVisiblePins() {
        let noPins = "Set-aside history folders from an earlier recovery are deleted too. This can't be undone."
        let visiblePins = "Pinned cards that ShakeBoard can see are kept. " + noPins
        XCTAssertEqual(text { $0.recoveryHoldNames = ["Clips-quarantine-1800000000"] }, noPins)
        XCTAssertEqual(text(2) { $0.recoveryHoldNames = ["Clips-quarantine-1800000000"] }, visiblePins)
    }

    func testSetAsidePinboardsOnly() {
        XCTAssertEqual(
            text { $0.recoveryHoldNames = ["pinboards.json.unreadable-1800000000"] },
            "Copies that were pinned or stacked only in the set-aside or unreadable pinboards file can't be identified, so they will be deleted. That file stays on disk. This can't be undone."
        )
    }

    func testSetAsideStacksOnly() {
        XCTAssertEqual(
            text { $0.recoveryHoldNames = ["stacks.json.unreadable-1800000000"] },
            "Copies that were pinned or stacked only in the set-aside or unreadable paste stacks file can't be identified, so they will be deleted. That file stays on disk. This can't be undone."
        )
    }

    func testUnreadablePinboardsAndStacksNamesCountAsBoth() {
        XCTAssertEqual(
            text {
                $0.recoveryHoldNames = ["pinboards.json (unreadable)", "stacks.json (unreadable)"]
            },
            "Copies that were pinned or stacked only in the set-aside or unreadable pinboards and paste stacks files can't be identified, so they will be deleted. Those files stay on disk. This can't be undone."
        )
    }

    func testFailClosedRecoveryMarkerMessages() {
        XCTAssertEqual(
            text { $0.recoveryHoldFailClosed = .unreadable },
            "ShakeBoard couldn't read its recovery marker, so set-aside history folders may be deleted too. This can't be undone."
        )
        XCTAssertEqual(
            text { $0.recoveryHoldFailClosed = .unwritable },
            "ShakeBoard couldn't record a recovery, so set-aside history folders may be deleted too. This can't be undone."
        )
    }

    func testQuarantinedHistoryFolderTakesPrecedenceOverFailClosedMarker() {
        XCTAssertEqual(
            text {
                $0.recoveryHoldNames = ["Clips-quarantine-1800000000"]
                $0.recoveryHoldFailClosed = .unwritable
            },
            "Set-aside history folders from an earlier recovery are deleted too. This can't be undone."
        )
    }

    func testReadOnlyPinboardsStacksAndBoth() {
        XCTAssertEqual(
            text { $0.pinboardsReadOnly = true },
            "Copies that were pinned or stacked only in the set-aside or unreadable pinboards file can't be identified, so they will be deleted. That file stays on disk. This can't be undone."
        )
        XCTAssertEqual(
            text { $0.stacksReadOnly = true },
            "Copies that were pinned or stacked only in the set-aside or unreadable paste stacks file can't be identified, so they will be deleted. That file stays on disk. This can't be undone."
        )
        XCTAssertEqual(
            text {
                $0.pinboardsReadOnly = true
                $0.stacksReadOnly = true
            },
            "Copies that were pinned or stacked only in the set-aside or unreadable pinboards and paste stacks files can't be identified, so they will be deleted. Those files stay on disk. This can't be undone."
        )
    }

    func testPinboardsReadFailureUsesItsImpliedReadOnlyState() {
        XCTAssertEqual(
            text {
                $0.pinboardsReadFailed = true
                $0.pinboardsReadOnly = true
            },
            "Copies that were pinned or stacked only in the set-aside or unreadable pinboards file can't be identified, so they will be deleted. That file stays on disk. This can't be undone."
        )
    }

    func testCombinedQuarantinePinboardsAndVisiblePins() {
        XCTAssertEqual(
            text(2) {
                $0.recoveryHoldNames = [
                    "Clips-quarantine-1800000000",
                    "pinboards.json.unreadable-1800000001",
                ]
            },
            "Pinned cards that ShakeBoard can see are kept. Set-aside history folders from an earlier recovery are deleted too. Copies that were pinned or stacked only in the set-aside or unreadable pinboards file can't be identified, so they will be deleted. That file stays on disk. This can't be undone."
        )
    }

    @MainActor
    func testSettingsModelUsesLatestCountsAndAlertInputs() {
        let suite = "shakeboard.tests.clear-history-message.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SettingsModel(defaults: defaults)
        model.actions.counts = { (history: 5, pinned: 2, shelf: 1, owned: 1) }
        var inputs = SettingsAlerts.Inputs()
        inputs.recoveryHoldNames = ["Clips-quarantine-1800000000"]

        model.refresh(alertInputs: inputs)

        XCTAssertEqual(
            model.clearHistoryMessage,
            "Pinned cards that ShakeBoard can see are kept. Set-aside history folders from an earlier recovery are deleted too. This can't be undone."
        )
    }
}

@MainActor
final class ReadOnlyShelfImageVisibilityTests: XCTestCase {
    private var tmp: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardReadOnlyShelfImage-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        suite = "shakeboard.tests.read-only-shelf-image.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: tmp)
    }

    private func seedShelfFile() throws {
        let original = tmp.appendingPathComponent("existing.txt")
        try Data("existing".utf8).write(to: original)
        let shelf = ShelfModel(baseDir: tmp, defaults: defaults)
        XCTAssertEqual(shelf.add([original]), 1)
    }

    private func imageClip(in store: ClipStore) -> Clip {
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        let rep = RawRep(type: ClipTypes.png, data: png)
        let snapshot = RawSnapshot(changeCount: 1, allTypes: [ClipTypes.png], items: [[rep]])
        let capture = CapturedClipboard(snapshot: snapshot, sourceBundleID: "com.example.Source",
                                        sourceAppName: "Source", capturedAt: Date(timeIntervalSince1970: 1_800_000_000))
        let done = expectation(description: "ingest image")
        var result: Clip?
        store.ingest(capture) { clip, _ in
            result = clip
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        store.flush()
        return result!
    }

    private func state(shelf: ShelfModel, store: ClipStore) -> StripState {
        let pins = ClipPins(baseDir: tmp)
        pins.load()
        return StripState(shelf: shelf, store: store, pins: pins)
    }

    func testImageVisibilityTracksWritableReadOnlyAndRecoveredShelf() throws {
        try seedShelfFile()
        let store = ClipStore(baseDir: tmp)
        store.load()
        let image = imageClip(in: store)

        let writable = ShelfModel(baseDir: tmp, defaults: defaults)
        writable.load()
        let writableState = state(shelf: writable, store: store)
        writableState.hideImageClips = { true }
        XCTAssertFalse(writableState.sections.recent.contains { $0.id == image.id })
        writableState.hideImageClips = { false }
        XCTAssertTrue(writableState.sections.recent.contains { $0.id == image.id })

        var readFails = true
        let recovering = ShelfModel(baseDir: tmp, defaults: defaults, readData: { url in
            if readFails {
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
            }
            return try Data(contentsOf: url)
        })
        recovering.load()
        XCTAssertEqual(recovering.loadProblem, .unreadable)
        let recoveringState = state(shelf: recovering, store: store)
        recoveringState.hideImageClips = { true }
        XCTAssertTrue(recoveringState.sections.recent.contains { $0.id == image.id })
        recoveringState.hideImageClips = { false }
        XCTAssertTrue(recoveringState.sections.recent.contains { $0.id == image.id })

        readFails = false
        recovering.load()
        XCTAssertNil(recovering.loadProblem)
        recoveringState.hideImageClips = { true }
        XCTAssertFalse(recoveringState.sections.recent.contains { $0.id == image.id })
    }
}

@MainActor
final class HandoffIngestTests: XCTestCase {
    private var tmp: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardHandoffIngest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        suite = "shakeboard.tests.handoff-ingest.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: tmp)
    }

    private func makeFile(_ name: String, contents: String, in dir: URL) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func seedOriginal(in base: URL) throws -> URL {
        let originals = base.appendingPathComponent("Originals", isDirectory: true)
        let original = try makeFile("original.txt", contents: "original", in: originals)
        let model = ShelfModel(baseDir: base, defaults: defaults)
        XCTAssertEqual(model.add([original]), 1)
        return original
    }

    private func names(in dir: URL) throws -> Set<String> {
        Set(try FileManager.default.contentsOfDirectory(atPath: dir.path))
    }

    func testReadOnlyShelfKeepsSessionCopiesButDoesNotPersistReferences() throws {
        let base = tmp.appendingPathComponent("ReadOnly", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let original = try seedOriginal(in: base)
        let shelfURL = base.appendingPathComponent("shelf.json")
        let originalShelfBytes = try Data(contentsOf: shelfURL)
        let sourceDir = base.appendingPathComponent("Sources", isDirectory: true)
        let sourceA = try makeFile("a.txt", contents: "a", in: sourceDir)
        let sourceB = try makeFile("b.txt", contents: "b", in: sourceDir)
        _ = try makeFile("keep.txt", contents: "keep", in: sourceDir)
        let store = base.appendingPathComponent("Shelf", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        _ = try makeFile("store-sentinel.txt", contents: "sentinel", in: store)

        let model = ShelfModel(baseDir: base, defaults: defaults, readData: { _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EACCES))
        })
        model.load()
        XCTAssertEqual(model.loadProblem, .unreadable)

        let copied = HandoffIngest.copyAndShelve([sourceA, sourceB], into: store, model: model)

        XCTAssertEqual(copied.failures, 0)
        XCTAssertEqual(copied.added.map(\.lastPathComponent), ["a.txt", "b.txt"])
        XCTAssertTrue(copied.added.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceA.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: sourceB.path))
        XCTAssertEqual(try names(in: sourceDir), ["keep.txt"])
        XCTAssertEqual(try names(in: store), ["a.txt", "b.txt", "store-sentinel.txt"])
        XCTAssertEqual(try Data(contentsOf: shelfURL), originalShelfBytes)
        XCTAssertEqual(model.items.map { $0.url.lastPathComponent }, ["a.txt", "b.txt"])
        XCTAssertTrue(model.items.allSatisfy(\.ownedCopy))
        XCTAssertTrue(model.lastSaveFailed)

        let failedSourceDir = base.appendingPathComponent("FailedSources", isDirectory: true)
        let failedSource = try makeFile("failed.txt", contents: "failed", in: failedSourceDir)
        let notADirectory = base.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: notADirectory)
        let failed = HandoffIngest.copyAndShelve([failedSource], into: notADirectory, model: model)
        XCTAssertEqual(failed.added, [])
        XCTAssertEqual(failed.failures, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: failedSource.path))
        XCTAssertEqual(try Data(contentsOf: shelfURL), originalShelfBytes)

        let restarted = ShelfModel(baseDir: base, defaults: defaults)
        restarted.load()
        XCTAssertEqual(restarted.items.map { $0.url.standardizedFileURL }, [original.standardizedFileURL])
        XCTAssertTrue(copied.added.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(try names(in: store), ["a.txt", "b.txt", "store-sentinel.txt"])
        XCTAssertEqual(try names(in: failedSourceDir), ["failed.txt"])
    }

    func testWritableShelfPersistsOwnedCopiesForReload() throws {
        let base = tmp.appendingPathComponent("Writable", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let original = try seedOriginal(in: base)
        let sourceDir = base.appendingPathComponent("Sources", isDirectory: true)
        let source = try makeFile("shared.txt", contents: "shared", in: sourceDir)
        _ = try makeFile("keep.txt", contents: "keep", in: sourceDir)
        let store = base.appendingPathComponent("Shelf", isDirectory: true)
        try FileManager.default.createDirectory(at: store, withIntermediateDirectories: true)
        _ = try makeFile("store-sentinel.txt", contents: "sentinel", in: store)
        let model = ShelfModel(baseDir: base, defaults: defaults)
        model.load()

        let copied = HandoffIngest.copyAndShelve([source], into: store, model: model)

        XCTAssertEqual(copied.failures, 0)
        XCTAssertEqual(copied.added.map(\.lastPathComponent), ["shared.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertEqual(try names(in: sourceDir), ["keep.txt"])
        XCTAssertEqual(try names(in: store), ["shared.txt", "store-sentinel.txt"])
        XCTAssertFalse(model.lastSaveFailed)

        let failedSourceDir = base.appendingPathComponent("FailedSources", isDirectory: true)
        let failedSource = try makeFile("failed.txt", contents: "failed", in: failedSourceDir)
        let notADirectory = base.appendingPathComponent("not-a-directory")
        try Data("block".utf8).write(to: notADirectory)
        let failed = HandoffIngest.copyAndShelve([failedSource], into: notADirectory, model: model)
        XCTAssertEqual(failed.added, [])
        XCTAssertEqual(failed.failures, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: failedSource.path))

        let restarted = ShelfModel(baseDir: base, defaults: defaults)
        restarted.load()
        XCTAssertEqual(restarted.items.map { $0.url.standardizedFileURL },
                       [original.standardizedFileURL, copied.added[0].standardizedFileURL])
        XCTAssertEqual(restarted.items.map(\.ownedCopy), [false, true])
        XCTAssertEqual(try names(in: store), ["shared.txt", "store-sentinel.txt"])
        XCTAssertEqual(try names(in: failedSourceDir), ["failed.txt"])
    }
}
