//
//  StripHostedScrollTests.swift
//  Real SwiftUI/AppKit scroll behavior for the card strip.
//  Temp directories and isolated defaults only; never the real pasteboard or Application Support.
//

import AppKit
import SwiftUI
import XCTest
@testable import ShakeBoard

@MainActor
final class StripHostedScrollTests: XCTestCase {
    private var tmp: URL!
    private var defaultsSuite: String!
    private var defaults: UserDefaults!
    private var shelf: ShelfModel!
    private var store: ClipStore!
    private var pins: ClipPins!
    private var state: StripState!
    private var stack: PasteStack!
    private var controller: StripController!
    private var themes: ThemeStore!
    private var window: NSWindow!
    private var hostingView: NSView!
    private var textClips: [Clip] = []
    private var boardID: UUID!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardHostedScroll-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defaultsSuite = "shakeboard.tests.hosted-scroll.\(UUID().uuidString)"
        defaults = try XCTUnwrap(UserDefaults(suiteName: defaultsSuite))
        defaults.removePersistentDomain(forName: defaultsSuite)
    }

    override func tearDownWithError() throws {
        window?.orderOut(nil)
        window?.contentView = nil
        window?.close()
        hostingView = nil
        window = nil
        controller = nil
        stack = nil
        state = nil
        pins = nil
        store = nil
        shelf = nil
        themes = nil
        defaults?.removePersistentDomain(forName: defaultsSuite)
        defaults = nil
        try? FileManager.default.removeItem(at: tmp)
        tmp = nil
    }

    private func makeFile(_ name: String) throws -> URL {
        let url = tmp.appendingPathComponent(name)
        try Data([0]).write(to: url)
        return url
    }

    @discardableResult
    private func ingest(_ reps: [RawRep], at date: Date, description: String) -> Clip {
        let exp = expectation(description: description)
        var result: Clip?
        let snapshot = RawSnapshot(changeCount: Int(date.timeIntervalSince1970),
                                   allTypes: Set(reps.map(\.type)), items: [reps])
        let captured = CapturedClipboard(snapshot: snapshot, sourceBundleID: nil, sourceAppName: nil,
                                         capturedAt: date)
        store.ingest(captured) { clip, _ in result = clip; exp.fulfill() }
        wait(for: [exp], timeout: 10)
        store.flush()
        return result!
    }

    private func prepareHostedStrip() throws {
        shelf = ShelfModel(baseDir: tmp, defaults: defaults)
        let imageURLs = try (0..<60).map { try makeFile(String(format: "img-%02d.png", $0)) }
        let noteURLs = try (0..<3).map { try makeFile("note-\($0).txt") }
        XCTAssertEqual(shelf.add(imageURLs + noteURLs), 63)

        store = ClipStore(baseDir: tmp)
        store.load()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        textClips = (0..<40).map { index in
            let rep = RawRep(type: ClipTypes.plainText, data: Data("Copy number \(index)".utf8))
            return ingest([rep], at: base.addingTimeInterval(TimeInterval(index)),
                          description: "ingest text \(index)")
        }

        let fileRep = RawRep(type: ClipTypes.fileURL,
                             data: Data("file:///Users/x/Report.pdf".utf8))
        _ = ingest([fileRep], at: base.addingTimeInterval(100), description: "ingest file clip")

        pins = ClipPins(baseDir: tmp)
        pins.load()
        XCTAssertTrue(pins.pin(textClips[5].id))
        XCTAssertTrue(pins.pin(textClips[10].id))
        boardID = try XCTUnwrap(pins.store.create(name: "Hosted Board", color: .green,
                                                  clipIDs: Array(textClips.prefix(14).map(\.id))))

        state = StripState(shelf: shelf, store: store, pins: pins)
        state.hideImageClips = { true }
        stack = PasteStack(store: store, baseDir: tmp)
        controller = StripController(state: state)
        themes = ThemeStore(prefs: PerchPrefs(defaults: defaults))

        state.goHome()
        let root = ThemedHostingRoot(themes: themes) {
            StripView(state: state, stack: stack, controller: controller)
        }
        let hosting = NSHostingView(rootView: root)
        hosting.frame = NSRect(x: 0, y: 0, width: 1_400, height: StripView.height)
        hosting.autoresizingMask = [.width, .height]
        hostingView = hosting

        window = NSWindow(contentRect: NSRect(x: -30_000, y: -30_000,
                                               width: 1_400, height: StripView.height),
                          styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        // Prefer a fully off-screen non-key window. The transparent on-screen fallback below is only for
        // runners where an off-screen window does not receive SwiftUI layout/onAppear.
        window.orderFrontRegardless()
        hosting.layoutSubtreeIfNeeded()

        if !pump(until: { self.findCardsScrollView(assertUnique: false) != nil }, timeout: 3) {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.setFrameOrigin(NSPoint(x: 20, y: 20))
            window.orderFrontRegardless()
            hosting.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(pump(until: { self.findCardsScrollView(assertUnique: false) != nil }, timeout: 5),
                      "the hosted cards scroll view never appeared")
        waitForNewestRecent("initial hosted All home")
    }

    @discardableResult
    private func pump(until condition: () -> Bool, timeout: TimeInterval = 2) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        repeat {
            hostingView?.layoutSubtreeIfNeeded()
            if condition() { return true }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        } while Date() < deadline
        hostingView?.layoutSubtreeIfNeeded()
        return condition()
    }

    private func pump(for duration: TimeInterval) {
        let deadline = Date().addingTimeInterval(duration)
        while Date() < deadline {
            hostingView?.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: min(deadline, Date().addingTimeInterval(0.02)))
        }
        hostingView?.layoutSubtreeIfNeeded()
    }

    private func allSubviews(of view: NSView) -> [NSView] {
        view.subviews + view.subviews.flatMap { allSubviews(of: $0) }
    }

    private func findCardsScrollView(assertUnique: Bool = true,
                                     file: StaticString = #filePath, line: UInt = #line) -> NSScrollView? {
        guard let hostingView else { return nil }
        let candidates = ([hostingView] + allSubviews(of: hostingView))
            .compactMap { $0 as? NSScrollView }
            .filter { scroll in
                guard let document = scroll.documentView else { return false }
                return scroll.frame.height >= 80 && document.frame.height >= 80
                    && document.frame.width > scroll.contentView.bounds.width + 50
            }
        if assertUnique {
            XCTAssertEqual(candidates.count, 1,
                           "expected exactly one wide, card-height NSScrollView; found \(candidates.count)",
                           file: file, line: line)
        }
        return candidates.count == 1 ? candidates[0] : nil
    }

    private func cardsOrigin(assertUnique: Bool = true,
                             file: StaticString = #filePath, line: UInt = #line) -> CGFloat? {
        findCardsScrollView(assertUnique: assertUnique, file: file, line: line)?.contentView.bounds.origin.x
    }

    @discardableResult
    private func waitForOrigin(_ predicate: @escaping (CGFloat) -> Bool, timeout: TimeInterval = 5,
                               message: String, file: StaticString = #filePath, line: UInt = #line) -> CGFloat {
        var actual = cardsOrigin(assertUnique: false) ?? -1
        let reached = pump(until: {
            actual = self.cardsOrigin(assertUnique: false) ?? -1
            return predicate(actual)
        }, timeout: timeout)
        if !reached {
            actual = cardsOrigin(assertUnique: true, file: file, line: line) ?? -1
        }
        XCTAssertTrue(reached, "\(message); actual origin.x = \(actual)", file: file, line: line)
        return actual
    }

    private let settledOriginMovementTolerance: CGFloat = 1.5

    @discardableResult
    private func waitForSettledOrigin(_ predicate: @escaping (CGFloat) -> Bool,
                                      stableFor: TimeInterval = 0.35,
                                      timeout: TimeInterval = 15, message: String,
                                      file: StaticString = #filePath, line: UInt = #line) -> CGFloat {
        let deadline = Date().addingTimeInterval(timeout)
        var actual = cardsOrigin(assertUnique: false) ?? -1
        var stableOrigin: CGFloat?
        var stableSince: Date?
        var settled = false

        repeat {
            hostingView?.layoutSubtreeIfNeeded()
            let now = Date()
            if !state.homing, let origin = cardsOrigin(assertUnique: false), predicate(origin) {
                actual = origin
                if let startOrigin = stableOrigin,
                   abs(origin - startOrigin) <= settledOriginMovementTolerance {
                    if let since = stableSince, now.timeIntervalSince(since) >= stableFor {
                        settled = true
                        break
                    }
                } else {
                    stableOrigin = origin
                    stableSince = now
                }
            } else {
                actual = cardsOrigin(assertUnique: false) ?? -1
                stableOrigin = nil
                stableSince = nil
            }
            RunLoop.main.run(until: min(deadline, Date().addingTimeInterval(0.02)))
        } while Date() < deadline

        hostingView?.layoutSubtreeIfNeeded()
        let finalHoming = state.homing
        let finalOrigin = cardsOrigin(assertUnique: false)
        if let finalOrigin {
            actual = finalOrigin
        }
        if !settled, !finalHoming, let finalOrigin, predicate(finalOrigin),
           let startOrigin = stableOrigin, let since = stableSince,
           abs(finalOrigin - startOrigin) <= settledOriginMovementTolerance,
           Date().timeIntervalSince(since) >= stableFor {
            settled = true
        }
        if let scroll = findCardsScrollView(assertUnique: true, file: file, line: line) {
            actual = scroll.contentView.bounds.origin.x
        }
        if !settled {
            XCTFail("\(message); last origin.x = \(actual), homing = \(state.homing)",
                    file: file, line: line)
        }
        return actual
    }

    @discardableResult
    private func waitForStart(_ context: String, timeout: TimeInterval = 5,
                              file: StaticString = #filePath, line: UInt = #line) -> CGFloat {
        waitForSettledOrigin({ $0 >= 0 && $0 <= 3 }, timeout: timeout,
                             message: "\(context) did not return to the left edge",
                             file: file, line: line)
    }

    @discardableResult
    private func scrollToMiddle(file: StaticString = #filePath, line: UInt = #line) -> CGFloat {
        guard let scroll = findCardsScrollView(file: file, line: line),
              let document = scroll.documentView else { return -1 }
        let target = max(0, (document.frame.width - scroll.contentView.bounds.width) / 2)
        XCTAssertGreaterThan(target, 100, "card content is not wider than the viewport", file: file, line: line)
        scroll.contentView.scroll(to: NSPoint(x: target, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        waitForOrigin({ $0 > 100 }, message: "programmatic middle scroll did not move",
                      file: file, line: line)
        return waitForSettledOrigin({ $0 > 100 },
                                    message: "programmatic middle scroll did not settle",
                                    file: file, line: line)
    }

    private func sectionWidth(_ count: Int) -> CGFloat {
        guard count > 0 else { return 0 }
        return CGFloat(count) * StripView.cardSize.width + CGFloat(count - 1) * 7
    }

    private func expectedRecentOrigin() -> CGFloat {
        let sections = state.sections
        var x: CGFloat = 2
        if !sections.pinned.isEmpty {
            x += sectionWidth(sections.pinned.count)
            if !sections.files.isEmpty || !sections.recent.isEmpty { x += 14 }
        }
        if !sections.files.isEmpty {
            x += sectionWidth(sections.files.count)
            if !sections.recent.isEmpty { x += 14 }
        }
        return x
    }

    private func expectedFileOrigin(_ id: UUID,
                                    file: StaticString = #filePath, line: UInt = #line) -> CGFloat {
        let sections = state.sections
        guard let index = sections.files.firstIndex(where: { $0.id == id }) else {
            XCTFail("target shelf item is not in the hosted strip", file: file, line: line)
            return -1
        }
        var x: CGFloat = 2
        if !sections.pinned.isEmpty {
            x += sectionWidth(sections.pinned.count) + 14
        }
        return x + CGFloat(index) * (StripView.cardSize.width + 7)
    }

    private func appendOwnedImage(_ name: String = "new-owned.png") throws -> ShelfItem {
        let shelfDir = tmp.appendingPathComponent("Shelf", isDirectory: true)
        try FileManager.default.createDirectory(at: shelfDir, withIntermediateDirectories: true)
        let url = shelfDir.appendingPathComponent(name)
        try Data([0]).write(to: url)
        XCTAssertEqual(shelf.add([url], owned: true), 1)
        return try XCTUnwrap(shelf.items.first { $0.url == url })
    }

    @discardableResult
    private func waitForNewestRecent(_ context: String,
                                     file: StaticString = #filePath, line: UInt = #line) -> CGFloat {
        let expected = expectedRecentOrigin()
        XCTAssertGreaterThan(expected, 5_000, "hosted shelf is not wide enough for the sanity check",
                             file: file, line: line)
        let actual = waitForSettledOrigin({ abs($0 - expected) <= 12 }, timeout: 7,
                                          message: "\(context) missed newest Recent; expected \(expected)",
                                          file: file, line: line)
        XCTAssertGreaterThan(actual, 5_000, "newest Recent should be beyond the 60-file shelf",
                             file: file, line: line)
        return actual
    }

    func testReclickingActiveFilterScrollsRealCardsViewHome() throws {
        try prepareHostedStrip()
        state.selectFilter(.images)
        waitForStart("initial Images selection")
        scrollToMiddle()

        state.selectFilter(.images)

        waitForStart("re-clicking Images")
    }

    func testEveryNonemptyCategoryOpensAtRealLeftEdge() throws {
        try prepareHostedStrip()
        scrollToMiddle()

        for filter in [StripFilter.images, .files, .text, .code] {
            state.selectFilter(filter)
            if state.sections.isEmpty {
                continue
            }
            waitForStart("selecting \(filter.rawValue)")
            scrollToMiddle()
        }
    }

    func testLeavingStacksRebuildsCardsAtCategoryHomeAndNewestRecent() throws {
        try prepareHostedStrip()
        scrollToMiddle()

        state.selectFilter(.stacks)
        pump(for: 0.1)
        state.selectFilter(.images)
        waitForStart("leaving Stacks for Images")

        state.selectFilter(.stacks)
        pump(for: 0.1)
        state.selectFilter(.all)
        waitForNewestRecent("leaving Stacks for All")
    }

    func testLeavingEmptyResultsRebuildsCardsAtCorrectHome() throws {
        try prepareHostedStrip()
        scrollToMiddle()

        state.selectFilter(.links)
        XCTAssertTrue(state.sections.isEmpty)
        pump(for: 0.1)
        state.selectFilter(.all)
        waitForNewestRecent("leaving empty Links for All")

        state.selectFilter(.links)
        XCTAssertTrue(state.sections.isEmpty)
        pump(for: 0.1)
        state.selectFilter(.text)
        waitForStart("leaving empty Links for Text")
    }

    func testBoardOpensAtRealLeftEdgeAndClosingItHomesAllToRecent() throws {
        try prepareHostedStrip()
        scrollToMiddle()

        state.toggleBoard(boardID)
        waitForStart("opening a pinboard")

        state.toggleBoard(boardID)
        waitForNewestRecent("closing a pinboard")
    }

    func testAllScrollsToComputedNewestRecentPosition() throws {
        try prepareHostedStrip()
        waitForNewestRecent("initial All home")
        scrollToMiddle()

        state.goHome()

        waitForNewestRecent("re-homing All")
    }

    func testNewContentDoesNotRescrollWhileBrowsingCategory() throws {
        try prepareHostedStrip()
        state.selectFilter(.images)
        waitForStart("initial Images selection")
        let middle = scrollToMiddle()
        XCTAssertFalse(state.homing)

        let added = try makeFile("img-60.png")
        XCTAssertEqual(shelf.add([added]), 1)
        let rep = RawRep(type: ClipTypes.plainText, data: Data("Copy number 40".utf8))
        _ = ingest([rep], at: Date(timeIntervalSince1970: 1_800_000_200),
                   description: "ingest another text clip")
        pump(for: 0.6)

        let actual = cardsOrigin() ?? -1
        XCTAssertGreaterThan(actual, 100,
                             "new content unexpectedly jumped Images back home; actual origin.x = \(actual)")
        XCTAssertEqual(actual, middle, accuracy: 5,
                       "new content unexpectedly moved Images; middle origin.x = \(middle), actual origin.x = \(actual)")
    }

    func testNewShelfImageShownOnAllScrollsRealCardsViewToImage() throws {
        try prepareHostedStrip()
        let item = try appendOwnedImage()
        let expected = expectedFileOrigin(item.id)

        let outcome = state.revealForNewShelfImage(
            item.id, stripWasShown: true, summoned: false,
            isPreviewing: false, isDragging: false)

        XCTAssertEqual(outcome, .showedNewImage)
        let actual = waitForSettledOrigin({ abs($0 - expected) <= 12 },
                                          message: "shown All did not reveal the new shelf image")
        XCTAssertEqual(actual, expected, accuracy: 12)
        XCTAssertEqual(state.cursor, .file(item.id))
        XCTAssertFalse(state.homing)
    }

    func testNewShelfImageOpeningAllScrollsRealCardsViewToImage() throws {
        try prepareHostedStrip()
        scrollToMiddle()
        let item = try appendOwnedImage()
        let expected = expectedFileOrigin(item.id)

        let outcome = state.revealForNewShelfImage(
            item.id, stripWasShown: false, summoned: false,
            isPreviewing: false, isDragging: false)

        XCTAssertEqual(outcome, .showedNewImage)
        let actual = waitForSettledOrigin({ abs($0 - expected) <= 12 },
                                          message: "opening All did not reveal the new shelf image")
        XCTAssertEqual(actual, expected, accuracy: 12)
        XCTAssertEqual(state.cursor, .file(item.id))
        XCTAssertFalse(state.homing)
    }

    func testNewShelfImageShownInImagesLeavesRealScrollAndCursorAlone() throws {
        try prepareHostedStrip()
        state.selectFilter(.images)
        waitForStart("initial Images selection")
        let before = scrollToMiddle()
        let cursorBefore = state.cursor
        let item = try appendOwnedImage()
        let target = expectedFileOrigin(item.id)
        XCTAssertGreaterThan(abs(before - target), 100,
                             "negative control needs the new image away from the current origin")

        let outcome = state.revealForNewShelfImage(
            item.id, stripWasShown: true, summoned: false,
            isPreviewing: false, isDragging: false)

        XCTAssertEqual(outcome, .leftAlone)
        let actual = waitForSettledOrigin({ abs($0 - before) <= 5 },
                                          message: "shown Images moved for a copied image")
        XCTAssertEqual(actual, before, accuracy: 5)
        XCTAssertEqual(state.cursor, cursorBefore)
        XCTAssertFalse(state.homing)
    }

    func testNewShelfImageShownInPinboardLeavesRealScrollAndCursorAlone() throws {
        try prepareHostedStrip()
        state.toggleBoard(boardID)
        waitForStart("initial pinboard selection")
        let before = scrollToMiddle()
        let cursorBefore = state.cursor
        let item = try appendOwnedImage()

        let outcome = state.revealForNewShelfImage(
            item.id, stripWasShown: true, summoned: false,
            isPreviewing: false, isDragging: false)

        XCTAssertEqual(outcome, .leftAlone)
        let actual = waitForSettledOrigin({ abs($0 - before) <= 5 },
                                          message: "shown pinboard moved for a copied image")
        XCTAssertEqual(actual, before, accuracy: 5)
        XCTAssertEqual(state.cursor, cursorBefore)
        XCTAssertFalse(state.homing)
    }

    func testNewShelfImageShownDuringSearchLeavesRealScrollAndCursorAlone() throws {
        try prepareHostedStrip()
        state.query = "Copy number"
        XCTAssertFalse(state.sections.isEmpty)
        pump(for: 0.1)
        let before = scrollToMiddle()
        let cursorBefore = state.cursor
        let item = try appendOwnedImage()

        let outcome = state.revealForNewShelfImage(
            item.id, stripWasShown: true, summoned: false,
            isPreviewing: false, isDragging: false)

        XCTAssertEqual(outcome, .leftAlone)
        let actual = waitForSettledOrigin({ abs($0 - before) <= 5 },
                                          message: "active search moved for a copied image")
        XCTAssertEqual(actual, before, accuracy: 5)
        XCTAssertEqual(state.cursor, cursorBefore)
        XCTAssertFalse(state.homing)
    }

    func testNewShelfImageShownWithPicksLeavesRealScrollAndCursorAlone() throws {
        try prepareHostedStrip()
        let before = scrollToMiddle()
        state.picks.toggle(textClips[0].id)
        state.picks.toggle(textClips[1].id)
        let cursorBefore = state.cursor
        let item = try appendOwnedImage()

        let outcome = state.revealForNewShelfImage(
            item.id, stripWasShown: true, summoned: false,
            isPreviewing: false, isDragging: false)

        XCTAssertEqual(outcome, .leftAlone)
        let actual = waitForSettledOrigin({ abs($0 - before) <= 5 },
                                          message: "picked copies moved for a copied image")
        XCTAssertEqual(actual, before, accuracy: 5)
        XCTAssertEqual(state.cursor, cursorBefore)
        XCTAssertFalse(state.homing)
    }

    func testNewShelfImageOpeningRememberedCategoryUsesStandardRealHome() throws {
        try prepareHostedStrip()
        state.selectFilter(.images)
        waitForStart("initial Images selection")
        scrollToMiddle()
        let item = try appendOwnedImage()

        let outcome = state.revealForNewShelfImage(
            item.id, stripWasShown: false, summoned: false,
            isPreviewing: false, isDragging: false)

        XCTAssertEqual(outcome, .openedHome)
        waitForStart("opening remembered Images category")
        XCTAssertEqual(state.cursor, state.sections.order.first)
        XCTAssertFalse(state.homing)
    }
}
