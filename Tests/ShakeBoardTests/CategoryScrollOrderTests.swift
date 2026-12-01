//
//  CategoryScrollOrderTests.swift
//  Category home scrolling and newest-first shelf-file presentation.
//  Temp directories only; never the real pasteboard or Application Support.
//

import XCTest
@testable import ShakeBoard

private final class CategoryScrollOrderTextRecognizer: TextRecognizer, @unchecked Sendable {
    func recognize(imageAt url: URL) throws -> String { "" }
}

@MainActor
final class CategoryScrollOrderTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardCategoryOrder-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    private func makeFile(_ name: String) throws -> URL {
        let url = tmp.appendingPathComponent(name)
        try Data("x".utf8).write(to: url)
        return url
    }

    private func makeShelf(_ names: [String]) throws -> ShelfModel {
        let shelf = ShelfModel(baseDir: tmp)
        let urls = try names.map(makeFile)
        XCTAssertEqual(shelf.add(urls), names.count)
        return shelf
    }

    private func item(_ name: String, in shelf: ShelfModel) throws -> ShelfItem {
        try XCTUnwrap(shelf.items.first { $0.url.lastPathComponent == name })
    }

    private func makeState(shelf: ShelfModel) -> StripState {
        let store = ClipStore(baseDir: tmp)
        store.load()
        let pins = ClipPins(baseDir: tmp)
        pins.load()
        return StripState(shelf: shelf, store: store, pins: pins)
    }

    @discardableResult
    private func ingest(_ store: ClipStore, text: String, at date: Date = Date(timeIntervalSince1970: 1_800_000_000)) -> Clip {
        let exp = expectation(description: "ingest text clip")
        var result: Clip?
        let rep = RawRep(type: ClipTypes.plainText, data: Data(text.utf8))
        let snapshot = RawSnapshot(changeCount: 1, allTypes: [ClipTypes.plainText], items: [[rep]])
        let captured = CapturedClipboard(snapshot: snapshot, sourceBundleID: nil, sourceAppName: nil,
                                         capturedAt: date)
        store.ingest(captured) { clip, _ in result = clip; exp.fulfill() }
        wait(for: [exp], timeout: 5)
        store.flush()
        return result!
    }

    private func ingestFile(_ store: ClipStore, name: String = "Report.pdf",
                            at date: Date = Date(timeIntervalSince1970: 1_800_000_100)) -> Clip {
        let exp = expectation(description: "ingest file clip")
        var result: Clip?
        let rep = RawRep(type: ClipTypes.fileURL, data: Data("file:///Users/x/\(name)".utf8))
        let snapshot = RawSnapshot(changeCount: 1, allTypes: [ClipTypes.fileURL], items: [[rep]])
        let captured = CapturedClipboard(snapshot: snapshot, sourceBundleID: nil, sourceAppName: nil,
                                         capturedAt: date)
        store.ingest(captured) { clip, _ in result = clip; exp.fulfill() }
        wait(for: [exp], timeout: 5)
        store.flush()
        return result!
    }

    func testReAddPersistsNewestEndAndKeepsVersionOneSchema() throws {
        let shelf = try makeShelf(["a.png", "b.png", "c.png"])
        let a = try makeFile("a.png")
        let b = try makeFile("b.png")
        shelf.add([a])

        let reloaded = ShelfModel(baseDir: tmp)
        reloaded.load()
        XCTAssertEqual(reloaded.items.map { $0.url.lastPathComponent }, ["b.png", "c.png", "a.png"])

        let data = try Data(contentsOf: tmp.appendingPathComponent("shelf.json"))
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1)
        let storedItems = try XCTUnwrap(json["items"] as? [[String: Any]])
        XCTAssertEqual(storedItems.count, 3)
        for stored in storedItems {
            XCTAssertEqual(Set(stored.keys), Set(["id", "bookmark", "name", "ownedCopy"]))
        }

        reloaded.add([b, a])
        XCTAssertEqual(reloaded.items.map { $0.url.lastPathComponent }, ["c.png", "b.png", "a.png"])
    }

    func testFilterOrderPureKeepsAllAndReversesImagesAndFiles() throws {
        let shelf = try makeShelf(["a.png", "doc.txt", "b.png", "c.png"])
        func build(_ filter: StripFilter, query: String = "") -> StripSections {
            StripSections.build(clips: [], pins: [], files: shelf.items, query: query, filter: filter,
                                hideImageClips: false, kind: { _ in .text }, text: { _ in nil },
                                ocr: { _ in nil }, fileOCR: { _ in nil },
                                isImageFile: StripState.isImageFile)
        }
        func names(_ sections: StripSections) -> [String] {
            sections.files.map { $0.url.lastPathComponent }
        }

        XCTAssertEqual(names(build(.all)), ["a.png", "doc.txt", "b.png", "c.png"])
        XCTAssertEqual(names(build(.images)), ["c.png", "b.png", "a.png"])
        XCTAssertEqual(names(build(.files)), ["c.png", "b.png", "doc.txt", "a.png"])
        XCTAssertEqual(names(build(.images, query: "b")), ["b.png"])
    }

    func testStripStateOrderDrivesNumberKeysAndArrowStepping() throws {
        let shelf = try makeShelf(["a.png", "doc.txt", "b.png", "c.png"])
        let a = try item("a.png", in: shelf)
        let doc = try item("doc.txt", in: shelf)
        let b = try item("b.png", in: shelf)
        let c = try item("c.png", in: shelf)
        let state = makeState(shelf: shelf)

        state.filter = .images
        XCTAssertEqual(state.sections.order, [.file(c.id), .file(b.id), .file(a.id)])
        XCTAssertEqual(state.card(number: 1), .file(c.id))
        state.cursor = .file(c.id)
        state.step(1)
        XCTAssertEqual(state.cursor, .file(b.id))

        state.filter = .all
        XCTAssertEqual(state.sections.order, [.file(a.id), .file(doc.id), .file(b.id), .file(c.id)])
    }

    func testSelectingFiltersAndTogglingBoardsAlwaysRequestsHomeScroll() throws {
        let shelf = try makeShelf(["a.png", "b.png"])
        let state = makeState(shelf: shelf)
        let board = try XCTUnwrap(state.pins.store.create(name: "Board", color: .green))
        var expectedScrollHome = state.scrollHome

        state.selectFilter(.images)
        expectedScrollHome += 1
        XCTAssertEqual(state.scrollHome, expectedScrollHome)
        XCTAssertTrue(state.homing)
        XCTAssertEqual(state.cursor, state.homeTarget)

        state.selectFilter(.images)
        expectedScrollHome += 1
        XCTAssertEqual(state.scrollHome, expectedScrollHome, "re-clicking the active filter must re-home")

        state.selectFilter(.stacks)
        expectedScrollHome += 1
        XCTAssertEqual(state.scrollHome, expectedScrollHome)
        state.selectFilter(.all)
        expectedScrollHome += 1
        XCTAssertEqual(state.scrollHome, expectedScrollHome, "leaving Stacks must re-home")

        state.toggleBoard(board)
        expectedScrollHome += 1
        XCTAssertEqual(state.scrollHome, expectedScrollHome)
        state.toggleBoard(board)
        expectedScrollHome += 1
        XCTAssertEqual(state.scrollHome, expectedScrollHome)

        state.selectFilter(.all)
        expectedScrollHome += 1
        XCTAssertEqual(state.scrollHome, expectedScrollHome, "re-clicking All must re-home")
    }

    func testOlderGoHomeSafetyTimerDoesNotClearNewerHoming() throws {
        let state = makeState(shelf: try makeShelf([]))
        state.homingSafetyDelay = 0.3

        let t0 = Date()
        state.goHome()
        let secondHomeTime = t0.addingTimeInterval(0.15)
        while Date() < secondHomeTime {
            RunLoop.main.run(until: min(Date().addingTimeInterval(0.01), secondHomeTime))
        }

        let t1 = Date()
        state.goHome()
        let sampleStart = t0.addingTimeInterval(0.32)
        let sampleEnd = t1.addingTimeInterval(0.27)
        var samples = 0
        while Date() < sampleEnd {
            let now = Date()
            if now > sampleStart && now < sampleEnd {
                XCTAssertTrue(state.homing)
                samples += 1
            }
            RunLoop.main.run(until: min(Date().addingTimeInterval(0.01), sampleEnd))
        }
        XCTAssertGreaterThan(samples, 3)

        let finalDeadline = t1.addingTimeInterval(0.6)
        while Date() < finalDeadline {
            RunLoop.main.run(until: min(Date().addingTimeInterval(0.01), finalDeadline))
        }
        XCTAssertFalse(state.homing)
    }

    func testFinishingAnOlderHomeDoesNotEndNewerHoming() throws {
        let state = makeState(shelf: try makeShelf([]))
        let initial = state.homingGeneration

        state.goHome()
        XCTAssertEqual(state.homingGeneration, initial + 1)
        let older = state.homingGeneration

        state.goHome()
        XCTAssertEqual(state.homingGeneration, older + 1)
        state.endHoming(generation: older)
        XCTAssertTrue(state.homing)

        state.endHoming(generation: state.homingGeneration)
        XCTAssertFalse(state.homing)
    }

    func testNewShelfCopyAndClipDoNotRequestHomeScroll() throws {
        let shelf = try makeShelf(["a.png", "b.png"])
        let state = makeState(shelf: shelf)
        state.filter = .images
        let initialScrollHome = state.scrollHome

        let c = try makeFile("c.png")
        shelf.add([c])
        ingest(state.store, text: "new copy")

        let reconciled = expectation(description: "state reconciled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { reconciled.fulfill() }
        wait(for: [reconciled], timeout: 1)
        XCTAssertEqual(state.scrollHome, initialScrollHome)
    }

    func testShiftRangeUsesVisibleOrderWhenProvided() throws {
        let shelf = try makeShelf(["a.png", "doc.txt", "b.png", "c.png"])
        let a = try item("a.png", in: shelf)
        let doc = try item("doc.txt", in: shelf)
        let b = try item("b.png", in: shelf)
        let c = try item("c.png", in: shelf)
        let state = makeState(shelf: shelf)
        state.filter = .images

        shelf.click(c, command: false, shift: false)
        shelf.click(a, command: false, shift: true, visible: state.sections.files)
        XCTAssertEqual(shelf.selected, Set([c.id, b.id, a.id]))
        XCTAssertFalse(shelf.selected.contains(doc.id))

        shelf.selectOnly(nil)
        shelf.click(c, command: false, shift: false)
        shelf.click(a, command: false, shift: true)
        XCTAssertEqual(shelf.selected, Set([a.id, doc.id, b.id, c.id]),
                       "callers without a visible order keep storage-order ranges")
    }

    func testDragURLsUsesVisibleOrderAndAppendsHiddenItems() throws {
        let shelf = try makeShelf(["a.png", "doc.txt", "b.png", "c.png"])
        let a = try item("a.png", in: shelf)
        let b = try item("b.png", in: shelf)
        let c = try item("c.png", in: shelf)
        let state = makeState(shelf: shelf)
        state.filter = .images

        shelf.selected = Set([a.id, b.id, c.id])
        XCTAssertEqual(shelf.dragURLs(ordered: state.sections.files).map(\.lastPathComponent),
                       ["c.png", "b.png", "a.png"])

        shelf.selected = []
        XCTAssertEqual(shelf.dragURLs(ordered: state.sections.files).map(\.lastPathComponent),
                       ["c.png", "b.png", "a.png", "doc.txt"])
        XCTAssertEqual(shelf.dragURLs().map(\.lastPathComponent),
                       ["a.png", "doc.txt", "b.png", "c.png"],
                       "callers without a visible order keep storage order")
    }

    func testTextCategoryHomesToPinnedClipBeforeRecent() throws {
        let state = makeState(shelf: ShelfModel(baseDir: tmp))
        let pinned = ingest(state.store, text: "Shared phrase pinned",
                            at: Date(timeIntervalSince1970: 1_800_000_000))
        let recent = ingest(state.store, text: "Shared phrase recent",
                            at: Date(timeIntervalSince1970: 1_800_000_001))
        XCTAssertTrue(state.pins.pin(pinned.id))

        state.selectFilter(.text)

        XCTAssertEqual(state.sections.order, [.clip(pinned.id), .clip(recent.id)])
        XCTAssertEqual(state.homeTarget, .clip(pinned.id))
        XCTAssertEqual(state.cursor, .clip(pinned.id))
    }

    func testFilesCategoryHomesToNewestShelfFileBeforeFileClip() throws {
        let shelf = try makeShelf(["first.txt", "second.txt", "newest.txt"])
        let newest = try item("newest.txt", in: shelf)
        let state = makeState(shelf: shelf)
        let fileClip = ingestFile(state.store)

        state.selectFilter(.files)

        XCTAssertEqual(state.sections.order.first, .file(newest.id))
        XCTAssertTrue(state.sections.order.contains(.clip(fileClip.id)))
        XCTAssertEqual(state.homeTarget, .file(newest.id))
        XCTAssertEqual(state.cursor, .file(newest.id))
    }

    func testAllHomesToNewestRecentThenFallsBackToFirstCardWithoutRecent() throws {
        let shelf = try makeShelf(["old.png", "new.png"])
        let state = makeState(shelf: shelf)
        let pinned = ingest(state.store, text: "Pinned copy",
                            at: Date(timeIntervalSince1970: 1_800_000_000))
        let older = ingest(state.store, text: "Older recent",
                           at: Date(timeIntervalSince1970: 1_800_000_001))
        let newest = ingest(state.store, text: "Newest recent",
                            at: Date(timeIntervalSince1970: 1_800_000_002))
        XCTAssertTrue(state.pins.pin(pinned.id))

        state.goHome()
        XCTAssertEqual(state.homeTarget, .clip(newest.id))
        XCTAssertEqual(state.cursor, .clip(newest.id))
        state.selectFilter(.all)
        XCTAssertEqual(state.homeTarget, .clip(newest.id))
        XCTAssertEqual(state.cursor, .clip(newest.id))

        XCTAssertTrue(state.pins.pin(older.id))
        XCTAssertTrue(state.pins.pin(newest.id))
        state.goHome()
        XCTAssertTrue(state.sections.recent.isEmpty)
        XCTAssertEqual(state.homeTarget, state.sections.order.first)
        XCTAssertEqual(state.cursor, state.sections.order.first)
    }

    func testBoardHomesToItsFirstClip() throws {
        let state = makeState(shelf: ShelfModel(baseDir: tmp))
        let first = ingest(state.store, text: "First board copy")
        let second = ingest(state.store, text: "Second board copy",
                            at: Date(timeIntervalSince1970: 1_800_000_001))
        let board = try XCTUnwrap(state.pins.store.create(name: "Board", color: .green,
                                                          clipIDs: [first.id, second.id]))

        state.toggleBoard(board)

        XCTAssertEqual(state.sections.order.first, .clip(first.id))
        XCTAssertEqual(state.homeTarget, .clip(first.id))
        XCTAssertEqual(state.cursor, .clip(first.id))
    }

    func testResetCursorAlwaysUsesHomeTargetAcrossEveryViewMode() throws {
        let shelf = try makeShelf(["old.png", "new.png", "notes.txt"])
        let state = makeState(shelf: shelf)
        let pinned = ingest(state.store, text: "Needle pinned")
        let recent = ingest(state.store, text: "Needle recent",
                            at: Date(timeIntervalSince1970: 1_800_000_001))
        _ = ingestFile(state.store)
        XCTAssertTrue(state.pins.pin(pinned.id))
        let board = try XCTUnwrap(state.pins.store.create(name: "Board", color: .green,
                                                          clipIDs: [pinned.id, recent.id]))

        for filter in [StripFilter.all, .text, .files] {
            state.selectFilter(filter)
            state.cursor = nil
            state.resetCursor()
            XCTAssertEqual(state.cursor, state.homeTarget, "reset and home diverged for \(filter.rawValue)")
        }

        state.toggleBoard(board)
        state.cursor = nil
        state.resetCursor()
        XCTAssertEqual(state.cursor, state.homeTarget, "reset and home diverged for a pinboard")

        state.selectFilter(.all)
        state.query = "needle"
        state.cursor = nil
        state.resetCursor()
        XCTAssertEqual(state.cursor, state.homeTarget, "reset and home diverged for filtered All results")
    }

    func testQueryTypingInCategorySelectsLeftmostCardWhileAllKeepsNewestRecentMatch() throws {
        let state = makeState(shelf: ShelfModel(baseDir: tmp))
        let pinned = ingest(state.store, text: "Shared phrase pinned")
        let recent = ingest(state.store, text: "Shared phrase recent",
                            at: Date(timeIntervalSince1970: 1_800_000_001))
        XCTAssertTrue(state.pins.pin(pinned.id))

        state.selectFilter(.text)
        state.query = "shared phrase"
        state.resetCursor()
        XCTAssertEqual(state.cursor, state.sections.order.first)
        XCTAssertEqual(state.cursor, .clip(pinned.id))

        state.selectFilter(.all)
        state.query = "shared phrase"
        state.resetCursor()
        XCTAssertEqual(state.cursor, .clip(recent.id))
        XCTAssertEqual(state.cursor, state.homeTarget)
    }

    func testInVisibleOrderDeduplicatesIDsAndKeepsFirstChosenOccurrence() throws {
        let duplicateID = UUID()
        let firstURL = try makeFile("first.txt")
        let duplicateURL = try makeFile("duplicate.txt")
        let thirdURL = try makeFile("third.txt")
        let first = ShelfItem(id: duplicateID, url: firstURL, bookmark: Data(), missing: false, ownedCopy: false)
        let duplicate = ShelfItem(id: duplicateID, url: duplicateURL, bookmark: Data(), missing: false, ownedCopy: true)
        let third = ShelfItem(id: UUID(), url: thirdURL, bookmark: Data(), missing: false, ownedCopy: false)

        let result = ShelfModel.inVisibleOrder([first, duplicate, third, first],
                                               like: [duplicate, duplicate, first])

        XCTAssertEqual(result.map(\.id), [duplicateID, third.id])
        XCTAssertEqual(result.map(\.url), [firstURL, thirdURL])
        XCTAssertEqual(result.first?.ownedCopy, false, "the first chosen occurrence must win")
    }

    func testDuplicateShelfIDsLoadedFromDiskDoNotTrapSelectionOrDragging() throws {
        let original = try makeShelf(["first.txt", "second.txt", "third.txt"])
        let shelfURL = tmp.appendingPathComponent("shelf.json")
        let data = try Data(contentsOf: shelfURL)
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1)
        var stored = try XCTUnwrap(json["items"] as? [[String: Any]])
        stored[1]["id"] = stored[0]["id"]
        json["items"] = stored
        try JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]).write(to: shelfURL, options: .atomic)

        let model = ShelfModel(baseDir: tmp)
        model.load()
        XCTAssertEqual(model.items.count, 2)
        XCTAssertEqual(Set(model.items.map(\.id)).count, 2)
        XCTAssertEqual(model.items.map { $0.url.lastPathComponent }, ["first.txt", "third.txt"])

        let suite = "ShakeBoardCategoryOrder-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = ClipStore(baseDir: tmp)
        store.load()
        let ocr = OCRService(baseDir: tmp, store: store, shelf: model,
                             recognizer: CategoryScrollOrderTextRecognizer(), defaults: defaults)
        ocr.syncShelf(model.items)
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))

        let visibleURLs = model.dragURLs(ordered: model.items)
        let storageURLs = model.dragURLs()
        XCTAssertEqual(Set(visibleURLs).count, visibleURLs.count)
        XCTAssertEqual(Set(storageURLs).count, storageURLs.count)
        XCTAssertEqual(visibleURLs.count, Set(model.items.map(\.id)).count)
        XCTAssertEqual(storageURLs.count, Set(model.items.map(\.id)).count)

        let first = try XCTUnwrap(model.items.first)
        let last = try XCTUnwrap(model.items.last)
        model.click(first, command: false, shift: false, visible: model.items)
        model.click(last, command: false, shift: true, visible: model.items)
        XCTAssertFalse(model.selected.isEmpty)
        XCTAssertTrue(model.selected.isSubset(of: Set(model.items.map(\.id))))
    }
}
