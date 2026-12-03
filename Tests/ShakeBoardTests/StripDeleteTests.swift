//
//  StripDeleteTests.swift
//  PR D2 delete and shelf-removal rules. Temp storage and synthetic NSEvents only.
//

import AppKit
import Carbon
import XCTest
@testable import ShakeBoard

@MainActor
final class StripDeleteTests: XCTestCase {
    private var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardStripDelete-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    private struct System {
        let shelf: ShelfModel
        let store: ClipStore
        let pins: ClipPins
        let state: StripState
        let controller: StripController
        let stacks: PasteStack
    }

    private func makeSystem() -> System {
        let shelf = ShelfModel(baseDir: tmp)
        let store = ClipStore(baseDir: tmp)
        store.load()
        let pins = ClipPins(baseDir: tmp)
        pins.load()
        let state = StripState(shelf: shelf, store: store, pins: pins)
        let controller = StripController(state: state)
        let stacks = PasteStack(store: store, baseDir: tmp)
        controller.stacks = stacks
        store.pinned = { [unowned pins, unowned stacks] in
            pins.store.allClipIDs.union(stacks.pinnedIDs)
        }
        return System(shelf: shelf, store: store, pins: pins, state: state,
                      controller: controller, stacks: stacks)
    }

    @discardableResult
    private func ingest(_ store: ClipStore, _ text: String) -> Clip {
        let exp = expectation(description: "ingest \(text)")
        var result: Clip?
        let captured = CapturedClipboard(
            snapshot: RawSnapshot(changeCount: 1, allTypes: [ClipTypes.plainText],
                                  items: [[textRep(text)]]),
            sourceBundleID: nil, sourceAppName: nil,
            capturedAt: Date(timeIntervalSince1970: 1_800_000_000))
        store.ingest(captured) { clip, _ in result = clip; exp.fulfill() }
        wait(for: [exp], timeout: 5)
        store.flush()
        return result!
    }

    private func key(_ code: Int, _ chars: String,
                     _ modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: 0, windowNumber: 0, context: nil,
                         characters: chars, charactersIgnoringModifiers: chars,
                         isARepeat: false, keyCode: UInt16(code))!
    }

    private func putOnTwoBoards(_ clip: Clip, in system: System, companion: Clip) {
        let defaultBoard = system.pins.store.defaultBoardID!
        XCTAssertTrue(system.pins.store.add([companion.id, clip.id], to: defaultBoard))
        XCTAssertNotNil(system.pins.store.create(name: "Second", color: .blue,
                                                  clipIDs: [clip.id, companion.id]))
    }

    private func assertStackedDeleteIsRefused(_ configure: (System, Clip) -> Void,
                                              file: StaticString = #filePath,
                                              line: UInt = #line) {
        let system = makeSystem()
        let acted = ingest(system.store, "acted")
        let companion = ingest(system.store, "companion")
        putOnTwoBoards(acted, in: system, companion: companion)
        configure(system, acted)
        let boardsBefore = system.pins.store.boards
        system.state.cursor = .clip(acted.id)
        system.state.picks.toggle(companion.id)
        let cursorBefore = system.state.cursor
        let picksBefore = system.state.picks

        system.controller.remove(.clip(acted.id))

        XCTAssertNotNil(system.store.clip(acted.id), file: file, line: line)
        XCTAssertEqual(system.pins.store.boards, boardsBefore,
                       "every board and its copy order must stay unchanged", file: file, line: line)
        XCTAssertEqual(system.state.notice, "Remove from stack first", file: file, line: line)
        XCTAssertEqual(system.state.cursor, cursorBefore, file: file, line: line)
        XCTAssertEqual(system.state.picks, picksBefore, file: file, line: line)
    }

    func testDeleteRefusesCopyInActiveStackBeforeChangingBoards() {
        assertStackedDeleteIsRefused { system, clip in
            _ = system.stacks.newStack(clips: [clip.id])
        }
    }

    func testDeleteRefusesCopyInArchivedStackBeforeChangingBoards() {
        assertStackedDeleteIsRefused { system, clip in
            let stackID = system.stacks.newStack(clips: [clip.id])
            system.stacks.archive(stackID)
            XCTAssertNotNil(system.stacks.archivedStack(stackID))
        }
    }

    func testDeleteRefusesCopyHeldForDeletedStackUndoBeforeChangingBoards() {
        assertStackedDeleteIsRefused { system, clip in
            let stackID = system.stacks.newStack(clips: [clip.id])
            system.stacks.delete(stackID)
            XCTAssertNotNil(system.stacks.undoOffer)
            XCTAssertTrue(system.stacks.pinnedIDs.contains(clip.id))
        }
    }

    func testDeleteCopyOnlyOnBoardsRemovesMembershipsAndCopy() {
        let system = makeSystem()
        let acted = ingest(system.store, "acted")
        let companion = ingest(system.store, "companion")
        putOnTwoBoards(acted, in: system, companion: companion)

        system.controller.remove(.clip(acted.id))

        XCTAssertNil(system.store.clip(acted.id))
        XCTAssertTrue(system.pins.store.boards.allSatisfy { !$0.clipIDs.contains(acted.id) })
    }

    func testDeleteUnreferencedCopyRemovesIt() {
        let system = makeSystem()
        let acted = ingest(system.store, "acted")

        system.controller.remove(.clip(acted.id))

        XCTAssertNil(system.store.clip(acted.id))
    }

    func testCommandDeleteUsesStackProtectedDeletePath() {
        let system = makeSystem()
        let acted = ingest(system.store, "acted")
        let companion = ingest(system.store, "companion")
        putOnTwoBoards(acted, in: system, companion: companion)
        _ = system.stacks.newStack(clips: [acted.id])
        let boardsBefore = system.pins.store.boards
        system.state.cursor = .clip(acted.id)

        XCTAssertTrue(system.controller.handleKey(key(kVK_Delete, "\u{7f}", .command)))

        XCTAssertNotNil(system.store.clip(acted.id))
        XCTAssertEqual(system.pins.store.boards, boardsBefore)
        XCTAssertEqual(system.state.notice, "Remove from stack first")
    }

    func testMenuDeleteUsesSameSingleCardStackProtectedPath() {
        let system = makeSystem()
        let acted = ingest(system.store, "acted")
        let companion = ingest(system.store, "companion")
        putOnTwoBoards(acted, in: system, companion: companion)
        _ = system.stacks.newStack(clips: [acted.id])
        let boardsBefore = system.pins.store.boards

        system.controller.remove(.clip(acted.id))

        XCTAssertNotNil(system.store.clip(acted.id))
        XCTAssertEqual(system.pins.store.boards, boardsBefore)
        XCTAssertEqual(system.state.notice, "Remove from stack first")
    }

    func testDeleteStackedActedCardNeverActsOnThreePickedCopies() {
        let system = makeSystem()
        let acted = ingest(system.store, "acted")
        let second = ingest(system.store, "second")
        let third = ingest(system.store, "third")
        putOnTwoBoards(acted, in: system, companion: second)
        _ = system.stacks.newStack(clips: [acted.id])
        system.state.picks.toggle(acted.id)
        system.state.picks.toggle(second.id)
        system.state.picks.toggle(third.id)
        let picksBefore = system.state.picks
        let boardsBefore = system.pins.store.boards

        system.controller.remove(.clip(acted.id))

        XCTAssertEqual(Set(system.store.clips.map(\.id)), Set([acted.id, second.id, third.id]))
        XCTAssertEqual(system.pins.store.boards, boardsBefore)
        XCTAssertEqual(system.state.picks, picksBefore)
        XCTAssertEqual(system.state.notice, "Remove from stack first")
    }

    func testDeleteUnstackedActedCardIgnoresStackedPickedCopy() {
        let system = makeSystem()
        let acted = ingest(system.store, "acted")
        let stacked = ingest(system.store, "stacked")
        let third = ingest(system.store, "third")
        putOnTwoBoards(stacked, in: system, companion: third)
        _ = system.stacks.newStack(clips: [stacked.id])
        system.state.picks.toggle(acted.id)
        system.state.picks.toggle(stacked.id)
        system.state.picks.toggle(third.id)
        let stackedBoardsBefore = system.pins.store.boards

        system.controller.remove(.clip(acted.id))

        XCTAssertNil(system.store.clip(acted.id))
        XCTAssertNotNil(system.store.clip(stacked.id))
        XCTAssertNotNil(system.store.clip(third.id))
        XCTAssertEqual(system.pins.store.boards, stackedBoardsBefore)
    }

    private func makeFile(_ name: String, in directory: URL? = nil) throws -> URL {
        let directory = directory ?? tmp!
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try Data([0]).write(to: url)
        return url
    }

    private func addShelfItem(_ name: String, owned: Bool, in system: System) throws -> ShelfItem {
        let directory = owned ? tmp.appendingPathComponent("Shelf", isDirectory: true) : tmp!
        let url = try makeFile(name, in: directory)
        XCTAssertEqual(system.shelf.add([url], owned: owned), 1)
        return try XCTUnwrap(system.shelf.items.first { $0.url == url })
    }

    func testOwnedImageRemovalRequestsConfirmationBeforeDeleting() throws {
        let system = makeSystem()
        let item = try addShelfItem("owned.png", owned: true, in: system)

        system.controller.requestShelfRemoval(item)

        XCTAssertEqual(system.state.pendingShelfRemoval, item.id)
        XCTAssertNotNil(system.state.file(item.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.url.path))

        system.controller.confirmShelfRemoval()

        XCTAssertNil(system.state.pendingShelfRemoval)
        XCTAssertNil(system.state.file(item.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.url.path))
    }

    func testCancelOwnedImageRemovalLeavesItemAndFileUntouched() throws {
        let system = makeSystem()
        let item = try addShelfItem("owned.png", owned: true, in: system)

        system.controller.requestShelfRemoval(item)
        system.controller.cancelShelfRemoval()

        XCTAssertNil(system.state.pendingShelfRemoval)
        XCTAssertNotNil(system.state.file(item.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.url.path))
    }

    func testEscapeCancelsPendingShelfRemovalAndDoesNothingElse() throws {
        let system = makeSystem()
        let item = try addShelfItem("owned.png", owned: true, in: system)
        system.state.pendingShelfRemoval = item.id
        system.state.cursor = .file(item.id)
        system.shelf.selectOnly(item.id)

        XCTAssertTrue(system.controller.handleKey(key(kVK_Escape, "\u{1b}")))

        XCTAssertNil(system.state.pendingShelfRemoval)
        XCTAssertEqual(system.state.cursor, .file(item.id))
        XCTAssertEqual(system.shelf.selected, Set([item.id]))
        XCTAssertNotNil(system.state.file(item.id))
    }

    func testBookmarkedOriginalRemovesImmediatelyWithoutDeletingOriginal() throws {
        let system = makeSystem()
        let item = try addShelfItem("original.png", owned: false, in: system)

        system.controller.requestShelfRemoval(item)

        XCTAssertNil(system.state.pendingShelfRemoval)
        XCTAssertNil(system.state.file(item.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.url.path))
    }

    func testOwnedNonImageRemovesImmediatelyInThisPR() throws {
        let system = makeSystem()
        let item = try addShelfItem("owned.txt", owned: true, in: system)

        system.controller.requestShelfRemoval(item)

        XCTAssertNil(system.state.pendingShelfRemoval)
        XCTAssertNil(system.state.file(item.id))
        XCTAssertFalse(FileManager.default.fileExists(atPath: item.url.path))
    }

    func testVanishedOwnedImageRemovesImmediately() throws {
        let system = makeSystem()
        let item = try addShelfItem("gone.png", owned: true, in: system)
        try FileManager.default.removeItem(at: item.url)

        system.controller.requestShelfRemoval(item)

        XCTAssertNil(system.state.pendingShelfRemoval)
        XCTAssertNil(system.state.file(item.id))
    }

    func testCommandDeleteOnOwnedImageRequestsConfirmation() throws {
        let system = makeSystem()
        let item = try addShelfItem("owned.png", owned: true, in: system)
        system.state.cursor = .file(item.id)

        XCTAssertTrue(system.controller.handleKey(key(kVK_Delete, "\u{7f}", .command)))

        XCTAssertEqual(system.state.pendingShelfRemoval, item.id)
        XCTAssertNotNil(system.state.file(item.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: item.url.path))
    }

    func testNewShelfRemovalRequestReplacesOlderPendingRequest() throws {
        let system = makeSystem()
        let first = try addShelfItem("first.png", owned: true, in: system)
        let second = try addShelfItem("second.png", owned: true, in: system)

        system.controller.requestShelfRemoval(first)
        system.controller.requestShelfRemoval(second)

        XCTAssertEqual(system.state.pendingShelfRemoval, second.id)
        XCTAssertNotNil(system.state.file(first.id))
        XCTAssertNotNil(system.state.file(second.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.url.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: second.url.path))
    }
}
