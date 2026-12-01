//
//  StorageIntegrityTests.swift
//  Load validation and concurrent clipboard persistence.
//  Every test uses an isolated temporary directory.
//

import XCTest
@testable import ShakeBoard

private final class StorageIntegrityTextRecognizer: TextRecognizer, @unchecked Sendable {
    func recognize(imageAt url: URL) throws -> String { "" }
}

@MainActor
final class StorageIntegrityTests: XCTestCase {
    private enum TestError: Error { case injected }

    private var tmp: URL!
    private var defaults: UserDefaults!
    private var defaultsSuite: String!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardStorageIntegrity-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defaultsSuite = "ShakeBoardStorageIntegrity-\(UUID().uuidString)"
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

    private func makeFile(_ name: String, in base: URL? = nil) throws -> URL {
        let url = (base ?? tmp).appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        return url
    }

    private func capture(_ text: String, at date: Date) -> CapturedClipboard {
        let rep = RawRep(type: ClipTypes.plainText, data: Data(text.utf8))
        let snapshot = RawSnapshot(changeCount: 1, allTypes: [ClipTypes.plainText], items: [[rep]])
        return CapturedClipboard(snapshot: snapshot, sourceBundleID: "com.apple.TextEdit",
                                 sourceAppName: "TextEdit", capturedAt: date)
    }

    @discardableResult
    private func ingest(_ store: ClipStore, text: String, at date: Date) -> Clip {
        let done = expectation(description: "ingest \(text)")
        var result: Clip?
        store.ingest(capture(text, at: date)) { clip, _ in
            result = clip
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        store.flush()
        return try! XCTUnwrap(result)
    }

    private func seededStore(base: URL, texts: [String]) -> (ClipStore, [Clip]) {
        let store = ClipStore(baseDir: base)
        store.load()
        let start = Date(timeIntervalSince1970: 1_800_000_000)
        let clips = texts.enumerated().map {
            ingest(store, text: $0.element, at: start.addingTimeInterval(Double($0.offset)))
        }
        store.flush()
        return (store, clips)
    }

    @discardableResult
    private func rewriteIndex(base: URL, mutate: (inout [[String: Any]]) -> Void) throws -> Data {
        let indexURL = base.appendingPathComponent("Clips/clips.json")
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: indexURL)) as? [String: Any])
        var clips = try XCTUnwrap(object["clips"] as? [[String: Any]])
        mutate(&clips)
        object["clips"] = clips
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        try data.write(to: indexURL, options: .atomic)
        return data
    }

    private func setRepValue(_ value: Any, key: String, clip: Int = 0, rep: Int = 0,
                             in clips: inout [[String: Any]]) {
        var reps = clips[clip]["reps"] as! [[String: Any]]
        reps[rep][key] = value
        clips[clip]["reps"] = reps
    }

    private func payloadDirectoryNames(in base: URL) throws -> Set<String> {
        let clipsDir = base.appendingPathComponent("Clips", isDirectory: true)
        let urls = try FileManager.default.contentsOfDirectory(
            at: clipsDir, includingPropertiesForKeys: [.isDirectoryKey])
        return Set(try urls.compactMap { url in
            try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true ? url.lastPathComponent : nil
        })
    }

    private func assertWholeFolderQuarantined(base: URL, clipIDs: [UUID], indexBytes: Data,
                                              sentinelBytes: Data? = nil,
                                              file: StaticString = #filePath, line: UInt = #line) throws {
        let reloaded = ClipStore(baseDir: base)
        reloaded.load()

        XCTAssertTrue(reloaded.clips.isEmpty, file: file, line: line)
        XCTAssertFalse(reloaded.isDegraded, file: file, line: line)
        let quarantines = try reloaded.quarantinedDirs()
        XCTAssertEqual(quarantines.count, 1, file: file, line: line)
        guard let quarantine = quarantines.first else { return }
        XCTAssertEqual(try Data(contentsOf: quarantine.appendingPathComponent("clips.json")), indexBytes,
                       file: file, line: line)
        for id in clipIDs {
            XCTAssertTrue(FileManager.default.fileExists(
                atPath: quarantine.appendingPathComponent(id.uuidString, isDirectory: true).path),
                "missing quarantined payload \(id)", file: file, line: line)
        }
        if let sentinelBytes {
            XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent("shelf.json")), sentinelBytes,
                           file: file, line: line)
        }
    }

    func testShelfLoadDropsDuplicateIDsKeepingTheFirst() throws {
        let files = try base("shelf-files")
        let first = try makeFile("first.txt", in: files)
        let duplicate = try makeFile("duplicate.txt", in: files)
        let third = try makeFile("third.txt", in: files)
        let original = ShelfModel(baseDir: tmp, defaults: defaults)
        XCTAssertEqual(original.add([first, duplicate, third]), 3)

        let shelfURL = tmp.appendingPathComponent("shelf.json")
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: shelfURL)) as? [String: Any])
        var items = try XCTUnwrap(json["items"] as? [[String: Any]])
        items[1]["id"] = items[0]["id"]
        json["items"] = items
        try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys])
            .write(to: shelfURL, options: .atomic)

        let reloaded = ShelfModel(baseDir: tmp, defaults: defaults)
        reloaded.load()

        XCTAssertEqual(reloaded.items.count, 2)
        XCTAssertEqual(Set(reloaded.items.map(\.id)).count, 2)
        XCTAssertEqual(reloaded.items.map { $0.url.lastPathComponent }, ["first.txt", "third.txt"])
    }

    func testSyncShelfWithDuplicateIDsDoesNotTrap() throws {
        let files = try base("ocr-files")
        let firstURL = try makeFile("first.txt", in: files)
        let duplicateURL = try makeFile("duplicate.txt", in: files)
        let thirdURL = try makeFile("third.txt", in: files)
        let duplicateID = UUID()
        let first = ShelfItem(id: duplicateID, url: firstURL, bookmark: Data())
        let duplicate = ShelfItem(id: duplicateID, url: duplicateURL, bookmark: Data())
        let third = ShelfItem(id: UUID(), url: thirdURL, bookmark: Data())
        let store = ClipStore(baseDir: tmp)
        store.load()
        let service = OCRService(baseDir: tmp, store: store, shelf: nil,
                                 recognizer: StorageIntegrityTextRecognizer(), defaults: defaults)

        service.syncShelf([first, duplicate, third])
        service.syncShelf([first, third])

        XCTAssertTrue(true, "syncShelf returned for duplicate and follow-up snapshots")
    }

    func testClipsIndexWithDuplicateClipIDsQuarantinesWholeFolder() throws {
        let base = try base("duplicate-clip-ids")
        let (_, clips) = seededStore(base: base, texts: ["first", "second"])
        let bytes = try rewriteIndex(base: base) { records in records[1]["id"] = records[0]["id"] }
        try assertWholeFolderQuarantined(base: base, clipIDs: clips.map(\.id), indexBytes: bytes)
    }

    func testClipsIndexWithNegativeRepItemQuarantines() throws {
        let base = try base("negative-item")
        let (_, clips) = seededStore(base: base, texts: ["negative"])
        let bytes = try rewriteIndex(base: base) { self.setRepValue(-1, key: "item", in: &$0) }
        try assertWholeFolderQuarantined(base: base, clipIDs: clips.map(\.id), indexBytes: bytes)
    }

    func testClipsIndexWithHugeRepItemQuarantines() throws {
        for item in [1_000_000, Int.max] {
            let base = try base("huge-item-\(item)")
            let (_, clips) = seededStore(base: base, texts: ["huge"])
            let bytes = try rewriteIndex(base: base) { self.setRepValue(item, key: "item", in: &$0) }
            try assertWholeFolderQuarantined(base: base, clipIDs: clips.map(\.id), indexBytes: bytes)
        }
    }

    func testClipsIndexWithItemIndex1000Quarantines() throws {
        let base = try base("item-1000")
        let (_, clips) = seededStore(base: base, texts: ["boundary"])
        let bytes = try rewriteIndex(base: base) { self.setRepValue(1000, key: "item", in: &$0) }
        try assertWholeFolderQuarantined(base: base, clipIDs: clips.map(\.id), indexBytes: bytes)
    }

    func testClipsIndexWithTraversalRepFileQuarantines() throws {
        let badNames = ["", ".", "..", "a/b.bin", "bad\0name.bin", "/absolute.bin", "../../shelf.json"]
        for (offset, badName) in badNames.enumerated() {
            let base = try base("bad-file-\(offset)")
            let sentinel = Data("sentinel-\(offset)".utf8)
            try sentinel.write(to: base.appendingPathComponent("shelf.json"))
            let (_, clips) = seededStore(base: base, texts: ["invalid", "valid"])
            let bytes = try rewriteIndex(base: base) {
                self.setRepValue(badName, key: "file", in: &$0)
            }
            try assertWholeFolderQuarantined(base: base, clipIDs: clips.map(\.id), indexBytes: bytes,
                                             sentinelBytes: sentinel)
        }
    }

    func testOneInvalidRecordQuarantinesEveryRecordNoSalvage() throws {
        let base = try base("no-salvage")
        let (_, clips) = seededStore(base: base, texts: ["one", "two", "three", "invalid"])
        let bytes = try rewriteIndex(base: base) {
            self.setRepValue(-1, key: "item", clip: 3, in: &$0)
        }
        try assertWholeFolderQuarantined(base: base, clipIDs: clips.map(\.id), indexBytes: bytes)
    }

    func testClipsIndexWithNegativeOrHugeByteCountsQuarantines() throws {
        let cases: [(String, String, Int)] = [
            ("negative-rep", "rep", -1),
            ("huge-rep", "rep", (1 << 40) + 1),
            ("negative-total", "total", -1),
            ("huge-total", "total", (1 << 40) + 1),
        ]
        for (label, target, value) in cases {
            let base = try base(label)
            let (_, clips) = seededStore(base: base, texts: [label])
            let bytes = try rewriteIndex(base: base) { records in
                if target == "rep" {
                    self.setRepValue(value, key: "bytes", in: &records)
                } else {
                    records[0]["totalBytes"] = value
                }
            }
            try assertWholeFolderQuarantined(base: base, clipIDs: clips.map(\.id), indexBytes: bytes)
        }
    }

    func testValidIndexWithEdgeItemIndexesStillLoads() throws {
        let base = try base("valid-edge-items")
        let (_, clips) = seededStore(base: base, texts: ["edge"])
        _ = try rewriteIndex(base: base) { records in
            var reps = records[0]["reps"] as! [[String: Any]]
            var middle = reps[0]
            middle["item"] = 19
            var high = reps[0]
            high["item"] = 999
            reps.append(contentsOf: [middle, high])
            records[0]["reps"] = reps
        }

        let reloaded = ClipStore(baseDir: base)
        reloaded.load()

        XCTAssertEqual(reloaded.clips.map(\.id), clips.map(\.id))
        XCTAssertEqual(reloaded.clips.first?.reps.map(\.item), [0, 19, 999])
        XCTAssertFalse(reloaded.isDegraded)
        XCTAssertTrue(try reloaded.payload(for: XCTUnwrap(reloaded.clips.first)) != nil)
    }

    func testPendingClearWithInvalidIndexFailsClosedAndDeletesNothing() throws {
        let base = try base("pending-clear")
        let (_, clips) = seededStore(base: base, texts: ["keep-one", "keep-two"])
        let bytes = try rewriteIndex(base: base) { self.setRepValue(-1, key: "item", in: &$0) }
        let marker = base.appendingPathComponent("Clips/clear-pending")
        try Data().write(to: marker)

        let reloaded = ClipStore(baseDir: base)
        reloaded.load()

        XCTAssertTrue(reloaded.clips.isEmpty)
        XCTAssertTrue(reloaded.isDegraded)
        XCTAssertTrue(reloaded.clearFailed)
        XCTAssertTrue(reloaded.clearBlockedByUnavailableIndex)
        XCTAssertEqual(try Data(contentsOf: base.appendingPathComponent("Clips/clips.json")), bytes)
        XCTAssertTrue(FileManager.default.fileExists(atPath: marker.path))
        for clip in clips {
            XCTAssertTrue(FileManager.default.fileExists(atPath: reloaded.payloadDir(clip.id).path))
        }
    }

    func testDegradedStoreAutomaticPrunePreservesIndexPayloadsAndClips() throws {
        let base = try base("degraded-prune")
        let (_, clips) = seededStore(base: base, texts: ["old-one", "old-two"])
        let indexURL = base.appendingPathComponent("Clips/clips.json")
        let indexBytes = try Data(contentsOf: indexURL)
        let stray = base.appendingPathComponent("Clips/unowned-leftover", isDirectory: true)
        try FileManager.default.createDirectory(at: stray, withIntermediateDirectories: false)
        let live = ClipStore.FileOperations.live
        let operations = ClipStore.FileOperations(
            contentsOfDirectory: live.contentsOfDirectory,
            removeItem: { url in
                if url.standardizedFileURL == stray.standardizedFileURL { throw TestError.injected }
                try live.removeItem(url)
            },
            writeAtomically: live.writeAtomically)
        let store = ClipStore(baseDir: base, clock: { Date(timeIntervalSince1970: 1_900_000_000) },
                              fileOperations: operations)

        store.load()

        XCTAssertTrue(store.isDegraded)
        XCTAssertTrue(store.clearFailed)
        XCTAssertEqual(Set(store.clips.map(\.id)), Set(clips.map(\.id)))
        store.maxAge = 0
        store.maxCount = 0
        store.prune()
        store.flush()

        XCTAssertEqual(try Data(contentsOf: indexURL), indexBytes)
        XCTAssertEqual(Set(store.clips.map(\.id)), Set(clips.map(\.id)))
        for clip in clips {
            XCTAssertTrue(FileManager.default.fileExists(atPath: store.payloadDir(clip.id).path))
        }

        let refused = expectation(description: "degraded ingest refused")
        store.ingest(capture("must not ingest", at: Date(timeIntervalSince1970: 1_900_000_000))) { clip, isNew in
            XCTAssertNil(clip)
            XCTAssertFalse(isNew)
            refused.fulfill()
        }
        wait(for: [refused], timeout: 5)
        store.flush()
        XCTAssertEqual(try Data(contentsOf: indexURL), indexBytes)
    }

    func testPayloadForOutOfRangeRepsReturnsNilInsteadOfTrapping() throws {
        let store = ClipStore(baseDir: tmp)
        store.load()
        let loaded = ingest(store, text: "payload", at: Date(timeIntervalSince1970: 1_800_000_000))

        for item in [-1, 1_000_000, Int.max] {
            let invalid = Clip(id: loaded.id, kind: loaded.kind, createdAt: loaded.createdAt,
                               lastUsedAt: loaded.lastUsedAt, sourceBundleID: loaded.sourceBundleID,
                               sourceAppName: loaded.sourceAppName, contentHash: loaded.contentHash,
                               preview: loaded.preview,
                               reps: [StoredRep(item: item, type: ClipTypes.plainText,
                                                file: loaded.reps[0].file, bytes: loaded.reps[0].bytes)],
                               totalBytes: loaded.totalBytes, pixelWidth: nil, pixelHeight: nil)
            XCTAssertNil(store.payload(for: invalid))
        }
    }

    func testConcurrentIdenticalCapturesCommitOneClipAndRemoveOnlyTheLosingPayload() throws {
        let store = ClipStore(baseDir: tmp)
        store.load()
        let firstDate = Date(timeIntervalSince1970: 1_800_000_000)
        let laterDate = firstDate.addingTimeInterval(60)
        let distinctDate = firstDate.addingTimeInterval(30)
        let firstDone = expectation(description: "first identical ingest")
        let secondDone = expectation(description: "second identical ingest")
        let distinctDone = expectation(description: "distinct ingest")
        var firstResult: (Clip?, Bool)?
        var secondResult: (Clip?, Bool)?
        var distinctResult: (Clip?, Bool)?

        store.ingest(capture("same", at: firstDate)) { firstResult = ($0, $1); firstDone.fulfill() }
        store.ingest(capture("same", at: laterDate)) { secondResult = ($0, $1); secondDone.fulfill() }
        store.ingest(capture("different", at: distinctDate)) { distinctResult = ($0, $1); distinctDone.fulfill() }
        wait(for: [firstDone, secondDone, distinctDone], timeout: 5)
        store.flush()

        let winner = try XCTUnwrap(firstResult?.0)
        let duplicate = try XCTUnwrap(secondResult?.0)
        let distinct = try XCTUnwrap(distinctResult?.0)
        XCTAssertTrue(firstResult?.1 == true)
        XCTAssertFalse(secondResult?.1 ?? true)
        XCTAssertTrue(distinctResult?.1 == true)
        XCTAssertEqual(duplicate.id, winner.id)
        XCTAssertEqual(store.clips.count, 2)
        XCTAssertEqual(store.clip(winner.id)?.lastUsedAt, laterDate)
        XCTAssertEqual(try payloadDirectoryNames(in: tmp), Set([winner.id.uuidString, distinct.id.uuidString]))
        XCTAssertEqual(store.payload(for: try XCTUnwrap(store.clip(winner.id)))?.first?.first?.data,
                       Data("same".utf8))
        XCTAssertEqual(store.payload(for: try XCTUnwrap(store.clip(distinct.id)))?.first?.first?.data,
                       Data("different".utf8))
    }

    func testConcurrentDistinctCapturesAreBothKept() throws {
        let store = ClipStore(baseDir: tmp)
        store.load()
        let firstDone = expectation(description: "first distinct ingest")
        let secondDone = expectation(description: "second distinct ingest")
        var results: [Clip] = []

        store.ingest(capture("alpha", at: Date(timeIntervalSince1970: 1_800_000_000))) {
            if let clip = $0 { results.append(clip) }
            XCTAssertTrue($1)
            firstDone.fulfill()
        }
        store.ingest(capture("beta", at: Date(timeIntervalSince1970: 1_800_000_001))) {
            if let clip = $0 { results.append(clip) }
            XCTAssertTrue($1)
            secondDone.fulfill()
        }
        wait(for: [firstDone, secondDone], timeout: 5)
        store.flush()

        XCTAssertEqual(store.clips.count, 2)
        XCTAssertEqual(Set(store.clips.map(\.id)), Set(results.map(\.id)))
        XCTAssertEqual(try payloadDirectoryNames(in: tmp), Set(store.clips.map { $0.id.uuidString }))
        for clip in store.clips { XCTAssertNotNil(store.payload(for: clip)) }
    }
}
