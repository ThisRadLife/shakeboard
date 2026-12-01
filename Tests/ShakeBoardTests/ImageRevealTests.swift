//
//  ImageRevealTests.swift
//  Pure/state-level PR D2 image-copy reveal decisions.
//

import XCTest
import UniformTypeIdentifiers
@testable import ShakeBoard

@MainActor
final class ImageRevealTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardImageReveal-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    private struct Fixture {
        let shelf: ShelfModel
        let store: ClipStore
        let pins: ClipPins
        let state: StripState
        let older: Clip
        let newest: Clip
        let copiedImage: Clip
        let imageID: UUID
    }

    @discardableResult
    private func ingest(_ store: ClipStore, _ text: String, at date: Date) -> Clip {
        let exp = expectation(description: "ingest \(text)")
        var result: Clip?
        let captured = CapturedClipboard(
            snapshot: RawSnapshot(changeCount: Int(date.timeIntervalSince1970),
                                  allTypes: [ClipTypes.plainText], items: [[textRep(text)]]),
            sourceBundleID: nil, sourceAppName: nil, capturedAt: date)
        store.ingest(captured) { clip, _ in result = clip; exp.fulfill() }
        wait(for: [exp], timeout: 5)
        store.flush()
        return result!
    }

    private func makeFixture(_ name: String = UUID().uuidString) throws -> Fixture {
        let base = tmp.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        let shelf = ShelfModel(baseDir: base)
        let image = base.appendingPathComponent("new-image.png")
        try Data([0]).write(to: image)
        XCTAssertEqual(shelf.add([image], owned: true), 1)
        let imageID = try XCTUnwrap(shelf.items.first?.id)
        let store = ClipStore(baseDir: base)
        store.load()
        let older = ingest(store, "older copy", at: Date(timeIntervalSince1970: 1_800_000_000))
        let newest = ingest(store, "newest copy", at: Date(timeIntervalSince1970: 1_800_000_001))
        let imageExp = expectation(description: "ingest copied image")
        var copiedImage: Clip?
        let imageCaptured = CapturedClipboard(
            snapshot: RawSnapshot(changeCount: 3, allTypes: [ClipTypes.png],
                                  items: [[RawRep(type: ClipTypes.png,
                                                  data: imageData(2, 2, type: .png))]]),
            sourceBundleID: nil, sourceAppName: nil,
            capturedAt: Date(timeIntervalSince1970: 1_800_000_002))
        store.ingest(imageCaptured) { clip, _ in copiedImage = clip; imageExp.fulfill() }
        wait(for: [imageExp], timeout: 5)
        store.flush()
        let pins = ClipPins(baseDir: base)
        pins.load()
        let state = StripState(shelf: shelf, store: store, pins: pins)
        state.hideImageClips = { true }
        return Fixture(shelf: shelf, store: store, pins: pins, state: state,
                       older: older, newest: newest, copiedImage: copiedImage!, imageID: imageID)
    }

    func testAllIdleShownSelectsAndShowsNewShelfImage() throws {
        let f = try makeFixture()
        f.state.cursor = .clip(f.older.id)

        let outcome = f.state.revealForNewShelfImage(
            f.imageID, stripWasShown: true, summoned: false,
            isPreviewing: false, isDragging: false)

        XCTAssertEqual(outcome, .showedNewImage)
        XCTAssertEqual(f.state.cursor, .file(f.imageID))
    }

    func testAllIdleHiddenOpensOnNewShelfImage() throws {
        let f = try makeFixture()
        f.state.cursor = .clip(f.older.id)

        let outcome = f.state.revealForNewShelfImage(
            f.imageID, stripWasShown: false, summoned: false,
            isPreviewing: false, isDragging: false)

        XCTAssertEqual(outcome, .showedNewImage)
        XCTAssertEqual(f.state.cursor, .file(f.imageID))
    }

    func testShownCategoryLeavesCursorAlone() throws {
        let f = try makeFixture()
        f.state.filter = .text
        f.state.cursor = .clip(f.older.id)

        let outcome = f.state.revealForNewShelfImage(
            f.imageID, stripWasShown: true, summoned: false,
            isPreviewing: false, isDragging: false)

        XCTAssertEqual(outcome, .leftAlone)
        XCTAssertEqual(f.state.cursor, .clip(f.older.id))
    }

    func testShownPinboardLeavesCursorAlone() throws {
        let f = try makeFixture()
        let board = try XCTUnwrap(f.pins.store.create(name: "Board", color: .green,
                                                      clipIDs: [f.older.id, f.newest.id]))
        f.state.board = board
        f.state.cursor = .clip(f.newest.id)

        let outcome = f.state.revealForNewShelfImage(
            f.imageID, stripWasShown: true, summoned: false,
            isPreviewing: false, isDragging: false)

        XCTAssertEqual(outcome, .leftAlone)
        XCTAssertEqual(f.state.cursor, .clip(f.newest.id))
    }

    func testHiddenCategoryUsesStandardLeftmostHome() throws {
        let f = try makeFixture()
        f.state.filter = .text
        f.state.cursor = .clip(f.older.id)
        let expected = f.state.homeTarget

        let outcome = f.state.revealForNewShelfImage(
            f.imageID, stripWasShown: false, summoned: false,
            isPreviewing: false, isDragging: false)

        XCTAssertEqual(outcome, .openedHome)
        XCTAssertEqual(f.state.cursor, expected)
        XCTAssertNotEqual(f.state.cursor, .file(f.imageID))
    }

    func testEveryBusyReasonLeavesShownStripAndCursorAlone() throws {
        struct Case {
            let name: String
            let configure: (Fixture) -> Void
            let previewing: Bool
            let dragging: Bool
        }
        let cases: [Case] = [
            Case(name: "search", configure: { $0.state.query = "older" },
                 previewing: false, dragging: false),
            Case(name: "editing", configure: {
                $0.state.editing = EditSession(source: $0.older.id, kind: .text,
                                               original: "older", text: "draft")
            }, previewing: false, dragging: false),
            Case(name: "preview", configure: { _ in }, previewing: true, dragging: false),
            Case(name: "picks", configure: { $0.state.picks.toggle($0.newest.id) },
                 previewing: false, dragging: false),
            Case(name: "drag", configure: { _ in }, previewing: false, dragging: true),
        ]

        for testCase in cases {
            let f = try makeFixture(testCase.name)
            testCase.configure(f)
            f.state.cursor = .clip(f.older.id)

            let outcome = f.state.revealForNewShelfImage(
                f.imageID, stripWasShown: true, summoned: false,
                isPreviewing: testCase.previewing, isDragging: testCase.dragging)

            XCTAssertEqual(outcome, .leftAlone, testCase.name)
            XCTAssertEqual(f.state.cursor, .clip(f.older.id), testCase.name)
        }
    }

    func testSummonedStripIsNeverMoved() throws {
        let f = try makeFixture()
        f.state.cursor = .clip(f.older.id)

        let outcome = f.state.revealForNewShelfImage(
            f.imageID, stripWasShown: true, summoned: true,
            isPreviewing: false, isDragging: false)

        XCTAssertEqual(outcome, .leftAlone)
        XCTAssertEqual(f.state.cursor, .clip(f.older.id))
    }

    func testVisibleImageClipsUseNormalRecentHomeInsteadOfShelfTarget() throws {
        let f = try makeFixture()
        f.state.hideImageClips = { false }
        f.state.cursor = .clip(f.older.id)

        let outcome = f.state.revealForNewShelfImage(
            f.imageID, stripWasShown: true, summoned: false,
            isPreviewing: false, isDragging: false)

        XCTAssertEqual(outcome, .openedHome)
        XCTAssertEqual(f.state.cursor, .clip(f.copiedImage.id))
        XCTAssertNotEqual(f.state.cursor, .file(f.imageID))
    }
}
