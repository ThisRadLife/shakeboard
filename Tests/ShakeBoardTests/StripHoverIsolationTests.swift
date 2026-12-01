//
//  StripHoverIsolationTests.swift
//  Hover-only state and rendering stay isolated from the strip and shelf models.
//  Temp directories and isolated defaults only; never the real pasteboard or Application Support.
//

import AppKit
import Combine
import SwiftUI
import XCTest
@testable import ShakeBoard

@MainActor
final class StripHoverIsolationTests: XCTestCase {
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

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardHoverIsolation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defaultsSuite = "shakeboard.tests.hover-isolation.\(UUID().uuidString)"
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
    private func ingest(_ text: String, at date: Date) -> Clip {
        let exp = expectation(description: "ingest \(text)")
        var result: Clip?
        let rep = RawRep(type: ClipTypes.plainText, data: Data(text.utf8))
        let snapshot = RawSnapshot(changeCount: Int(date.timeIntervalSince1970),
                                   allTypes: [rep.type], items: [[rep]])
        let captured = CapturedClipboard(snapshot: snapshot, sourceBundleID: nil, sourceAppName: nil,
                                         capturedAt: date)
        store.ingest(captured) { clip, _ in result = clip; exp.fulfill() }
        wait(for: [exp], timeout: 10)
        store.flush()
        return result!
    }

    private func prepareModel(fileCount: Int, clipCount: Int) throws -> ([ShelfItem], [Clip]) {
        shelf = ShelfModel(baseDir: tmp, defaults: defaults)
        let urls = try (0..<fileCount).map { try makeFile(String(format: "shelf-%02d.html", $0)) }
        XCTAssertEqual(shelf.add(urls, owned: true), fileCount)

        store = ClipStore(baseDir: tmp)
        store.load()
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let clips = (0..<clipCount).map { index in
            ingest("Copy number \(index)", at: base.addingTimeInterval(TimeInterval(index)))
        }
        pins = ClipPins(baseDir: tmp)
        pins.load()
        state = StripState(shelf: shelf, store: store, pins: pins)
        return (shelf.items, clips)
    }

    func testHoverPublishesNothingOnStripStateOrShelf() throws {
        let (files, clips) = try prepareModel(fileCount: 2, clipCount: 2)
        let clipID = CardID.clip(try XCTUnwrap(clips.first).id)
        let file = try XCTUnwrap(files.first)
        let fileID = CardID.file(file.id)
        var stateChanges = 0
        var shelfChanges = 0
        var hoverChanges = 0
        var cancellables: Set<AnyCancellable> = []

        state.objectWillChange.sink { _ in stateChanges += 1 }.store(in: &cancellables)
        state.shelf.objectWillChange.sink { _ in shelfChanges += 1 }.store(in: &cancellables)
        state.hover.objectWillChange.sink { _ in hoverChanges += 1 }.store(in: &cancellables)

        state.hovered = clipID
        XCTAssertEqual(state.hovered, clipID)
        XCTAssertEqual(state.hover.id, clipID)
        XCTAssertEqual(hoverChanges, 1)

        state.hovered = clipID
        XCTAssertEqual(hoverChanges, 1, "setting the same hover twice must stay quiet")

        state.hovered = fileID
        XCTAssertEqual(state.hovered, fileID)
        XCTAssertEqual(state.hover.id, fileID)
        XCTAssertEqual(hoverChanges, 2)

        state.hovered = nil
        XCTAssertNil(state.hovered)
        XCTAssertNil(state.hover.id)
        XCTAssertEqual(hoverChanges, 3)

        state.hovered = nil
        state.shelf.hoveredID = file.id
        state.shelf.hoveredID = nil

        XCTAssertEqual(hoverChanges, 3, "repeating nil and changing shelf hover storage must stay quiet")
        XCTAssertEqual(stateChanges, 0)
        XCTAssertEqual(shelfChanges, 0)
        withExtendedLifetime(cancellables) {}
    }

    private struct Bitmap: Equatable {
        let pixelsWide: Int
        let pixelsHigh: Int
        let bytesPerRow: Int
        let bytesPerPixel: Int
        let pointSize: CGSize
        let bytes: Data

        init?(view: NSView) {
            view.layoutSubtreeIfNeeded()
            let bounds = view.bounds
            guard bounds.width > 0, bounds.height > 0,
                  let rep = view.bitmapImageRepForCachingDisplay(in: bounds) else { return nil }
            view.cacheDisplay(in: bounds, to: rep)
            guard !rep.isPlanar, let bitmapData = rep.bitmapData else { return nil }
            let pixelBytes = max(1, rep.bitsPerPixel / 8)
            let packedBytesPerRow = rep.pixelsWide * pixelBytes
            pixelsWide = rep.pixelsWide
            pixelsHigh = rep.pixelsHigh
            bytesPerPixel = pixelBytes
            bytesPerRow = packedBytesPerRow
            pointSize = bounds.size
            var packed = Data(capacity: packedBytesPerRow * rep.pixelsHigh)
            for row in 0..<rep.pixelsHigh {
                packed.append(bitmapData.advanced(by: row * rep.bytesPerRow), count: packedBytesPerRow)
            }
            bytes = packed
        }

        func diffBounds(from other: Bitmap) -> NSRect? {
            guard dimensionsMatch(other) else { return NSRect(origin: .zero, size: pointSize) }
            var minX = pixelsWide
            var minY = pixelsHigh
            var maxX = -1
            var maxY = -1
            bytes.withUnsafeBytes { lhsRaw in
                other.bytes.withUnsafeBytes { rhsRaw in
                    let lhs = lhsRaw.bindMemory(to: UInt8.self)
                    let rhs = rhsRaw.bindMemory(to: UInt8.self)
                    for y in 0..<pixelsHigh {
                        for x in 0..<pixelsWide {
                            let offset = y * bytesPerRow + x * bytesPerPixel
                            var differs = false
                            for component in 0..<bytesPerPixel where lhs[offset + component] != rhs[offset + component] {
                                differs = true
                                break
                            }
                            if differs {
                                minX = min(minX, x)
                                minY = min(minY, y)
                                maxX = max(maxX, x)
                                maxY = max(maxY, y)
                            }
                        }
                    }
                }
            }
            guard maxX >= minX, maxY >= minY else { return nil }
            let scaleX = CGFloat(pixelsWide) / pointSize.width
            let scaleY = CGFloat(pixelsHigh) / pointSize.height
            return NSRect(x: CGFloat(minX) / scaleX, y: CGFloat(minY) / scaleY,
                          width: CGFloat(maxX - minX + 1) / scaleX,
                          height: CGFloat(maxY - minY + 1) / scaleY)
        }

        func matches(_ other: Bitmap, in rect: NSRect) -> Bool {
            guard dimensionsMatch(other) else { return false }
            let scaleX = CGFloat(pixelsWide) / pointSize.width
            let scaleY = CGFloat(pixelsHigh) / pointSize.height
            let minX = max(0, Int(floor(rect.minX * scaleX)))
            let minY = max(0, Int(floor(rect.minY * scaleY)))
            let maxX = min(pixelsWide, Int(ceil(rect.maxX * scaleX)))
            let maxY = min(pixelsHigh, Int(ceil(rect.maxY * scaleY)))
            return bytes.withUnsafeBytes { lhsRaw in
                other.bytes.withUnsafeBytes { rhsRaw in
                    let lhs = lhsRaw.bindMemory(to: UInt8.self)
                    let rhs = rhsRaw.bindMemory(to: UInt8.self)
                    for y in minY..<maxY {
                        for x in minX..<maxX {
                            let offset = y * bytesPerRow + x * bytesPerPixel
                            for component in 0..<bytesPerPixel where lhs[offset + component] != rhs[offset + component] {
                                return false
                            }
                        }
                    }
                    return true
                }
            }
        }

        private func dimensionsMatch(_ other: Bitmap) -> Bool {
            pixelsWide == other.pixelsWide && pixelsHigh == other.pixelsHigh
                && bytesPerRow == other.bytesPerRow && bytesPerPixel == other.bytesPerPixel
                && pointSize == other.pointSize
        }
    }

    private func prepareHostedStrip() throws -> [ShelfItem] {
        let (files, _) = try prepareModel(fileCount: 12, clipCount: 10)
        stack = PasteStack(store: store, baseDir: tmp)
        controller = StripController(state: state)
        themes = ThemeStore(prefs: PerchPrefs(defaults: defaults))

        state.selectFilter(.files)
        let first = try XCTUnwrap(files.first)
        state.goHome(target: .file(first.id))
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

        if !pump(until: { self.findCardsScrollView() != nil }, timeout: 3) {
            window.alphaValue = 0
            window.ignoresMouseEvents = true
            window.setFrameOrigin(NSPoint(x: 20, y: 20))
            window.orderFrontRegardless()
            hosting.layoutSubtreeIfNeeded()
        }
        XCTAssertTrue(pump(until: { self.findCardsScrollView() != nil }, timeout: 5),
                      "the hosted cards scroll view never appeared")
        XCTAssertTrue(pump(until: { !self.state.homing }, timeout: 5), "the hosted strip never settled")
        return files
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

    private func findCardsScrollView() -> NSScrollView? {
        guard let hostingView else { return nil }
        let candidates = ([hostingView] + allSubviews(of: hostingView))
            .compactMap { $0 as? NSScrollView }
            .filter { scroll in
                guard let document = scroll.documentView else { return false }
                return scroll.frame.height >= 80 && document.frame.height >= 80
                    && document.frame.width > scroll.contentView.bounds.width + 50
            }
        return candidates.count == 1 ? candidates[0] : nil
    }

    private func stableBitmap(timeout: TimeInterval = 5) -> Bitmap? {
        var previous: Bitmap?
        var result: Bitmap?
        var matchingFrames = 0
        let settled = pump(until: {
            guard let current = self.hostingView.flatMap({ Bitmap(view: $0) }) else { return false }
            if current == previous {
                matchingFrames += 1
            } else {
                previous = current
                matchingFrames = 0
            }
            result = current
            return matchingFrames >= 3
        }, timeout: timeout)
        return settled ? result : nil
    }

    private func waitForSettledLeftEdge(timeout: TimeInterval = 5) -> Bool {
        var previousOrigin: CGFloat?
        var matchingFrames = 0
        return pump(until: {
            guard !self.state.homing,
                  let origin = self.findCardsScrollView()?.contentView.bounds.origin.x,
                  origin >= 0, origin <= 3 else {
                previousOrigin = nil
                matchingFrames = 0
                return false
            }
            if let previousOrigin, abs(origin - previousOrigin) <= 0.25 {
                matchingFrames += 1
            } else {
                matchingFrames = 0
            }
            previousOrigin = origin
            return matchingFrames >= 3
        }, timeout: timeout)
    }

    private func waitForSettledHome(timeout: TimeInterval = 5) -> CGFloat? {
        var previousOrigin: CGFloat?
        var settledOrigin: CGFloat?
        var matchingFrames = 0
        let settled = pump(until: {
            guard !self.state.homing,
                  let origin = self.findCardsScrollView()?.contentView.bounds.origin.x else {
                previousOrigin = nil
                settledOrigin = nil
                matchingFrames = 0
                return false
            }
            if let previousOrigin, abs(origin - previousOrigin) <= 0.25 {
                matchingFrames += 1
            } else {
                matchingFrames = 0
            }
            previousOrigin = origin
            settledOrigin = origin
            return matchingFrames >= 3
        }, timeout: timeout)
        return settled ? settledOrigin : nil
    }

    func testSpacePreviewFallsBackToTheHoveredCardWhenThereIsNoCursor() throws {
        let (files, clips) = try prepareModel(fileCount: 1, clipCount: 2)
        controller = StripController(state: state)
        let clipID = CardID.clip(try XCTUnwrap(clips.last).id)
        let fileID = CardID.file(try XCTUnwrap(files.first).id)

        state.cursor = nil
        state.hovered = clipID
        controller.togglePreview()
        XCTAssertEqual(state.cursor, clipID)

        state.cursor = nil
        state.hovered = fileID
        controller.togglePreview()
        XCTAssertEqual(state.cursor, fileID)
    }

    func testCardRebuiltWhileHoveredKeepsItsHoverLook() throws {
        _ = try prepareHostedStrip()
        state.selectFilter(.all)
        let allHomeOrigin = try XCTUnwrap(waitForSettledHome(), "the All filter never settled at home")
        let newest = try XCTUnwrap(state.sections.recent.first)
        let newestID = CardID.clip(newest.id)
        let controlID = CardID.clip(try XCTUnwrap(state.sections.recent.dropFirst().first).id)
        XCTAssertEqual(state.homeTarget, newestID)

        state.cursor = nil
        let baseline = try XCTUnwrap(stableBitmap(), "the hosted strip could not be rendered")
        state.hovered = newestID
        let hoverChanged = pump(until: {
            guard let bitmap = self.hostingView.flatMap({ Bitmap(view: $0) }) else { return false }
            return bitmap != baseline
        }, timeout: 5)
        if !hoverChanged {
            state.hovered = nil
            state.cursor = controlID
            let controlChanged = pump(until: {
                guard let bitmap = self.hostingView.flatMap({ Bitmap(view: $0) }) else { return false }
                return bitmap != baseline
            }, timeout: 3)
            if !controlChanged {
                throw XCTSkip("host does not draw")
            }
            XCTFail("hover did not change the bitmap even though the host renders state changes")
            return
        }

        let hoveredBitmap = try XCTUnwrap(stableBitmap(), "the hovered card never settled")
        let hoveredBounds = try XCTUnwrap(hoveredBitmap.diffBounds(from: baseline))
        XCTAssertLessThanOrEqual(hoveredBounds.width, StripView.cardSize.width + 6)
        XCTAssertLessThanOrEqual(hoveredBounds.height, StripView.cardSize.height + 6)

        // Remove the hovered Recent card from the view so returning to All must rebuild it.
        state.selectFilter(.files)
        XCTAssertFalse(state.sections.order.contains(newestID))
        XCTAssertEqual(state.hovered, newestID)
        XCTAssertTrue(waitForSettledLeftEdge(), "the Files filter never settled at the left edge")

        state.selectFilter(.all)
        let rebuiltAllHomeOrigin = try XCTUnwrap(waitForSettledHome(),
                                                 "the rebuilt All filter never settled at home")
        XCTAssertEqual(rebuiltAllHomeOrigin, allHomeOrigin, accuracy: 1,
                       "the rebuilt All filter did not return the newest Recent card to the same position")
        XCTAssertEqual(state.sections.recent.first?.id, newest.id)
        XCTAssertEqual(state.hovered, newestID)
        state.cursor = nil

        var rebuiltBitmap: Bitmap?
        XCTAssertTrue(pump(until: {
            guard let bitmap = self.hostingView.flatMap({ Bitmap(view: $0) }),
                  self.hoveredRegionMatches(bitmap, hoveredBitmap: hoveredBitmap,
                                            baseline: baseline, hoveredBounds: hoveredBounds) else { return false }
            rebuiltBitmap = bitmap
            return true
        }, timeout: 5), "the rebuilt card did not pick up the current hover value")

        let rebuilt = try XCTUnwrap(rebuiltBitmap)
        XCTAssertTrue(hoveredBitmap.matches(rebuilt, in: hoveredBounds))
        let rest = NSRect(x: hoveredBounds.maxX, y: 0,
                          width: max(0, baseline.pointSize.width - hoveredBounds.maxX),
                          height: baseline.pointSize.height)
        XCTAssertTrue(baseline.matches(rebuilt, in: rest), "cards after the hovered card changed from baseline")
    }

    private func hoveredRegionMatches(_ bitmap: Bitmap, hoveredBitmap: Bitmap,
                                      baseline: Bitmap, hoveredBounds: NSRect) -> Bool {
        guard hoveredBitmap.matches(bitmap, in: hoveredBounds) else { return false }
        let rest = NSRect(x: hoveredBounds.maxX, y: 0,
                          width: max(0, baseline.pointSize.width - hoveredBounds.maxX),
                          height: baseline.pointSize.height)
        return baseline.matches(bitmap, in: rest)
    }

    func testHoveredCardRerendersAloneAndStripStateStaysQuiet() throws {
        let files = try prepareHostedStrip()
        let firstID = CardID.file(try XCTUnwrap(files.first).id)
        let secondID = CardID.file(try XCTUnwrap(files.dropFirst().first).id)
        let baseline = try XCTUnwrap(stableBitmap(), "the hosted strip could not be rendered")
        var stateChanges = 0
        var cancellables: Set<AnyCancellable> = []
        state.objectWillChange.sink { _ in stateChanges += 1 }.store(in: &cancellables)

        state.hovered = firstID
        var firstHover: Bitmap?
        let firstChanged = pump(until: {
            guard let bitmap = self.hostingView.flatMap({ Bitmap(view: $0) }), bitmap != baseline else {
                return false
            }
            firstHover = bitmap
            return true
        }, timeout: 5)
        if !firstChanged {
            state.hovered = nil
            state.cursor = secondID
            let controlChanged = pump(until: {
                guard let bitmap = self.hostingView.flatMap({ Bitmap(view: $0) }) else { return false }
                return bitmap != baseline
            }, timeout: 3)
            if !controlChanged {
                throw XCTSkip("host does not draw")
            }
            XCTFail("hover did not change the bitmap even though the host renders state changes")
            return
        }

        let firstBitmap = try XCTUnwrap(firstHover)
        let firstBounds = try XCTUnwrap(firstBitmap.diffBounds(from: baseline))
        XCTAssertLessThanOrEqual(firstBounds.width, StripView.cardSize.width + 6)
        XCTAssertLessThanOrEqual(firstBounds.height, StripView.cardSize.height + 6)
        XCTAssertEqual(stateChanges, 0)

        state.hovered = secondID
        var secondHover: Bitmap?
        var secondBounds: NSRect?
        XCTAssertTrue(pump(until: {
            guard let bitmap = self.hostingView.flatMap({ Bitmap(view: $0) }), bitmap != baseline,
                  baseline.matches(bitmap, in: firstBounds),
                  let bounds = bitmap.diffBounds(from: baseline) else { return false }
            secondHover = bitmap
            secondBounds = bounds
            return true
        }, timeout: 5), "the first card did not return to baseline while the second card became hovered")

        let secondBitmap = try XCTUnwrap(secondHover)
        let changedSecondBounds = try XCTUnwrap(secondBounds)
        XCTAssertTrue(baseline.matches(secondBitmap, in: firstBounds))
        XCTAssertLessThanOrEqual(changedSecondBounds.width, StripView.cardSize.width + 6)
        XCTAssertLessThanOrEqual(changedSecondBounds.height, StripView.cardSize.height + 6)
        XCTAssertFalse(firstBounds.intersects(changedSecondBounds))
        XCTAssertEqual(stateChanges, 0)

        state.hovered = nil
        XCTAssertTrue(pump(until: {
            guard let bitmap = self.hostingView.flatMap({ Bitmap(view: $0) }) else { return false }
            return bitmap == baseline
        }, timeout: 5), "clearing hover did not restore the baseline bitmap byte for byte")
        XCTAssertEqual(stateChanges, 0)
        withExtendedLifetime(cancellables) {}
    }
}
