//
//  StripCrowdedScrollTests.swift
//  Regression guard for the strip's scroll semantics with a crowded shelf. A LazyHStack experiment broke far
//  programmatic scrolling, cursor following and offset-on-insert; any future lazy-row change must keep these green.
//  The fixture has 204 shelf cards and 61 Recent cards, putting far targets thousands of points away.
//  Temp directories and isolated defaults only; never the real pasteboard or Application Support.
//

import AppKit
import SwiftUI
import XCTest
@testable import ShakeBoard

@MainActor
final class StripCrowdedScrollTests: XCTestCase {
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
    private var fileClip: Clip!
    private var boardID: UUID!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardCrowdedShelf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defaultsSuite = "shakeboard.tests.crowded-shelf.\(UUID().uuidString)"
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
        fileClip = nil
        textClips = []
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
        let imageURLs = try (0..<200).map { try makeFile(String(format: "img-%03d.png", $0)) }
        let noteURLs = try (0..<4).map { try makeFile("note-\($0).txt") }
        XCTAssertEqual(shelf.add(imageURLs + noteURLs), 204)

        store = ClipStore(baseDir: tmp)
        store.load()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        textClips = (0..<60).map { index in
            let rep = RawRep(type: ClipTypes.plainText, data: Data("Copy number \(index)".utf8))
            return ingest([rep], at: base.addingTimeInterval(TimeInterval(index)),
                          description: "ingest text \(index)")
        }

        let fileRep = RawRep(type: ClipTypes.fileURL,
                             data: Data("file:///Users/x/Report.pdf".utf8))
        fileClip = ingest([fileRep], at: base.addingTimeInterval(100), description: "ingest file clip")

        let pinnedClips = (0..<2).map { index in
            let rep = RawRep(type: ClipTypes.plainText, data: Data("Pinned copy \(index)".utf8))
            return ingest([rep], at: base.addingTimeInterval(TimeInterval(-10 + index)),
                          description: "ingest pinned text \(index)")
        }

        pins = ClipPins(baseDir: tmp)
        pins.load()
        XCTAssertTrue(pins.pin(pinnedClips[0].id))
        XCTAssertTrue(pins.pin(pinnedClips[1].id))
        boardID = try XCTUnwrap(pins.store.create(name: "Crowded Shelf Board", color: .green,
                                                  clipIDs: Array(textClips.prefix(14).map(\.id))))

        state = StripState(shelf: shelf, store: store, pins: pins)
        state.hideImageClips = { true }
        stack = PasteStack(store: store, baseDir: tmp)
        controller = StripController(state: state)
        themes = ThemeStore(prefs: PerchPrefs(defaults: defaults))

        XCTAssertEqual(state.sections.pinned.count, 2)
        XCTAssertEqual(state.sections.files.count, 204)
        XCTAssertEqual(state.sections.recent.count, 61)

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

        let documentWidth = findCardsScrollView()?.documentView?.frame.width ?? -1
        XCTAssertGreaterThan(documentWidth, 40_000,
                             "the crowded hosted document must be wider than 40,000 points")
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

    @discardableResult
    private func programmaticScroll(to requested: CGFloat, context: String,
                                    file: StaticString = #filePath, line: UInt = #line) -> CGFloat {
        guard let scroll = findCardsScrollView(file: file, line: line),
              let document = scroll.documentView else { return -1 }
        let maximum = max(0, document.frame.width - scroll.contentView.bounds.width)
        let expected = min(max(0, requested), maximum)
        scroll.contentView.scroll(to: NSPoint(x: expected, y: 0))
        scroll.reflectScrolledClipView(scroll.contentView)
        return waitForSettledOrigin({ abs($0 - expected) <= 3 },
                                    message: "\(context) did not settle at \(expected)",
                                    file: file, line: line)
    }

    @discardableResult
    private func scrollToEnd(_ context: String,
                             file: StaticString = #filePath, line: UInt = #line) -> CGFloat {
        guard let scroll = findCardsScrollView(file: file, line: line),
              let document = scroll.documentView else { return -1 }
        return programmaticScroll(to: document.frame.width, context: context, file: file, line: line)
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

    private func cardOrigin(_ card: CardID,
                            file: StaticString = #filePath, line: UInt = #line) -> CGFloat? {
        let sections = state.sections
        let groups: [[CardID]] = [
            sections.board.map { .clip($0.id) },
            sections.pinned.map { .clip($0.id) },
            sections.files.map { .file($0.id) },
            sections.recent.map { .clip($0.id) }
        ].filter { !$0.isEmpty }
        var x: CGFloat = 2
        for group in groups {
            if let index = group.firstIndex(of: card) {
                return x + CGFloat(index) * (StripView.cardSize.width + 7)
            }
            x += sectionWidth(group.count) + 14
        }
        XCTFail("cursor card is not in the current section layout", file: file, line: line)
        return nil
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
        XCTAssertGreaterThan(actual, 5_000, "newest Recent should be beyond the 200-file shelf",
                             file: file, line: line)
        return actual
    }

    private func documentWidth(file: StaticString = #filePath, line: UInt = #line) -> CGFloat {
        guard let width = findCardsScrollView(file: file, line: line)?.documentView?.frame.width else {
            XCTFail("cards document view is unavailable", file: file, line: line)
            return -1
        }
        return width
    }

    private func waitForDocumentWider(than oldWidth: CGFloat, context: String,
                                      file: StaticString = #filePath, line: UInt = #line) {
        let widened = pump(until: {
            guard let scroll = self.findCardsScrollView(assertUnique: false),
                  let document = scroll.documentView else { return false }
            return document.frame.width > oldWidth + 100
        }, timeout: 5)
        XCTAssertTrue(widened, "\(context) did not update the hosted document width", file: file, line: line)
    }

    private func waitForCardFullyVisible(_ card: CardID, context: String,
                                         file: StaticString = #filePath, line: UInt = #line) {
        guard let x = cardOrigin(card, file: file, line: line),
              let scroll = findCardsScrollView(file: file, line: line) else { return }
        let viewportWidth = scroll.contentView.bounds.width
        let actual = waitForSettledOrigin({ origin in
            x >= origin - 1 && x + StripView.cardSize.width <= origin + viewportWidth + 1
        }, message: "\(context) did not make the cursor card fully visible", file: file, line: line)
        XCTAssertGreaterThanOrEqual(x, actual - 1, "\(context): card begins left of viewport", file: file, line: line)
        XCTAssertLessThanOrEqual(x + StripView.cardSize.width, actual + viewportWidth + 1,
                                 "\(context): card ends right of viewport", file: file, line: line)
    }

    func testGoHomeToFarNewestRecentWith200ShelfCards() throws {
        try prepareHostedStrip()
        let expected = expectedRecentOrigin()

        for attempt in 0..<3 {
            if attempt.isMultiple(of: 2) {
                programmaticScroll(to: 0, context: "attempt \(attempt + 1) far-left setup")
            } else {
                scrollToMiddle()
            }

            state.goHome()

            let actual = waitForSettledOrigin({ abs($0 - expected) <= 12 },
                                              message: "attempt \(attempt + 1) missed far newest Recent")
            XCTAssertEqual(actual, expected, accuracy: 12)
            XCTAssertFalse(state.homing)
        }
    }

    func testExplicitHomeTargetFarRightAndFarLeft() throws {
        try prepareHostedStrip()
        programmaticScroll(to: 0, context: "explicit-target far-left setup")

        let recentIndex = 25
        let recent = try XCTUnwrap(state.sections.recent.indices.contains(recentIndex)
                                   ? state.sections.recent[recentIndex] : nil)
        let recentTarget = CardID.clip(recent.id)
        let expectedRecent = expectedRecentOrigin() + CGFloat(recentIndex) * (StripView.cardSize.width + 7)
        state.goHome(target: recentTarget)
        var actual = waitForSettledOrigin({ abs($0 - expectedRecent) <= 12 },
                                          message: "explicit Recent target missed its exact origin")
        XCTAssertEqual(actual, expectedRecent, accuracy: 12)
        XCTAssertEqual(state.cursor, recentTarget)
        XCTAssertFalse(state.homing)

        let firstFile = try XCTUnwrap(state.sections.files.first)
        let firstTarget = CardID.file(firstFile.id)
        let expectedFirst = expectedFileOrigin(firstFile.id)
        state.goHome(target: firstTarget)
        actual = waitForSettledOrigin({ abs($0 - expectedFirst) <= 12 },
                                      message: "first shelf target missed its exact origin")
        XCTAssertEqual(actual, expectedFirst, accuracy: 12)
        XCTAssertEqual(state.cursor, firstTarget)
        XCTAssertFalse(state.homing)

        let lastFile = try XCTUnwrap(state.sections.files.last)
        let lastTarget = CardID.file(lastFile.id)
        let lastX = expectedFileOrigin(lastFile.id)
        let scroll = try XCTUnwrap(findCardsScrollView())
        let maximum = try XCTUnwrap(scroll.documentView).frame.width - scroll.contentView.bounds.width
        let expectedLast = min(lastX, maximum)
        state.goHome(target: lastTarget)
        actual = waitForSettledOrigin({ abs($0 - expectedLast) <= 12 },
                                      message: "last shelf target missed its clamped origin")
        XCTAssertEqual(actual, expectedLast, accuracy: 12)
        XCTAssertEqual(state.cursor, lastTarget)
        XCTAssertFalse(state.homing)
    }

    func testCategoryChangeAfterScrollingOpensAtLeftEdge() throws {
        try prepareHostedStrip()

        for filter in [StripFilter.images, .files, .text, .code] {
            for startAtEnd in [false, true] {
                state.selectFilter(.all)
                waitForNewestRecent("resetting All before \(filter.rawValue)")
                if startAtEnd {
                    scrollToEnd("far-right setup for \(filter.rawValue)")
                } else {
                    scrollToMiddle()
                }

                state.selectFilter(filter)
                if state.sections.isEmpty {
                    break
                }
                waitForStart("selecting \(filter.rawValue) from \(startAtEnd ? "end" : "middle")")
            }
        }

        for startAtEnd in [false, true] {
            state.selectFilter(.all)
            waitForNewestRecent("resetting All before board")
            if startAtEnd {
                scrollToEnd("far-right setup for board")
            } else {
                scrollToMiddle()
            }
            state.toggleBoard(boardID)
            waitForStart("opening board from \(startAtEnd ? "end" : "middle")")
            state.toggleBoard(boardID)
            waitForNewestRecent("closing board to All")
        }
    }

    func testArrowKeyCursorMovesPastTheVisibleEdgeKeepCardOnScreen() throws {
        try prepareHostedStrip()
        state.selectFilter(.images)
        waitForStart("opening Images")
        let first = try XCTUnwrap(state.sections.files.first)
        let firstTarget = CardID.file(first.id)
        state.goHome(target: firstTarget)
        waitForStart("homing to first shelf image")
        XCTAssertEqual(state.cursor, firstTarget)

        for stepNumber in 1...25 {
            state.step(1)
            let cursor = try XCTUnwrap(state.cursor)
            waitForCardFullyVisible(cursor, context: "forward step \(stepNumber)")
        }

        for stepNumber in 1...25 {
            state.step(-1)
            let cursor = try XCTUnwrap(state.cursor)
            waitForCardFullyVisible(cursor, context: "backward step \(stepNumber)")
        }
        XCTAssertEqual(state.cursor, firstTarget)

        let last = try XCTUnwrap(state.sections.files.last)
        let lastTarget = CardID.file(last.id)
        state.cursor = lastTarget
        waitForCardFullyVisible(lastTarget, context: "direct jump to last shelf image")
        XCTAssertEqual(state.cursor, lastTarget)
    }

    func testInsertWhileScrolledKeepsTheOffset() throws {
        try prepareHostedStrip()

        let allShelfBefore = scrollToMiddle()
        var oldWidth = documentWidth()
        _ = try appendOwnedImage("after-all-viewport.png")
        waitForDocumentWider(than: oldWidth, context: "All shelf insertion")
        var actual = waitForSettledOrigin({ abs($0 - allShelfBefore) <= 5 },
                                          message: "All shelf insertion moved the offset")
        XCTAssertEqual(actual, allShelfBefore, accuracy: 5)
        XCTAssertFalse(state.homing)

        state.selectFilter(.images)
        waitForStart("opening Images for insertion")
        let imagesBefore = scrollToMiddle()
        oldWidth = documentWidth()
        _ = try appendOwnedImage("before-images-viewport.png")
        waitForDocumentWider(than: oldWidth, context: "Images insertion")
        actual = waitForSettledOrigin({ abs($0 - imagesBefore) <= 5 },
                                      message: "Images insertion moved the offset")
        XCTAssertEqual(actual, imagesBefore, accuracy: 5)
        XCTAssertFalse(state.homing)

        state.selectFilter(.all)
        waitForNewestRecent("returning to All before Recent insertion")
        let recentMiddle = expectedRecentOrigin() + sectionWidth(state.sections.recent.count) / 2
        let recentBefore = programmaticScroll(to: recentMiddle, context: "middle of Recent setup")
        oldWidth = documentWidth()
        let rep = RawRep(type: ClipTypes.plainText, data: Data("Newest inserted copy".utf8))
        _ = ingest([rep], at: Date(timeIntervalSince1970: 1_800_000_500),
                   description: "ingest newest text while browsing Recent")
        waitForDocumentWider(than: oldWidth, context: "Recent insertion")
        actual = waitForSettledOrigin({ abs($0 - recentBefore) <= 5 },
                                      message: "Recent insertion moved the offset")
        XCTAssertEqual(actual, recentBefore, accuracy: 5)
        XCTAssertFalse(state.homing)
    }

    func testShiftClickRangeSpansCrowdedShelfCards() throws {
        try prepareHostedStrip()
        waitForNewestRecent("range selection setup")
        let recentIDs = state.sections.recent.map(\.id)
        XCTAssertGreaterThanOrEqual(recentIDs.count, 40)
        let expected = Array(recentIDs.prefix(40))

        state.clickClip(expected[0], command: false, shift: false)
        state.clickClip(expected[39], command: false, shift: true)

        XCTAssertEqual(state.picks.ids.count, 40)
        XCTAssertEqual(state.picks.ids, expected)
    }

}
