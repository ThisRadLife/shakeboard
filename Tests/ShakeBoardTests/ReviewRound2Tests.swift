import AppKit
import Darwin
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import ShakeBoard

@MainActor
final class ReviewRound2Tests: XCTestCase {
    private var tempRoot: URL!
    private var dataRoot: URL!
    private var exportRoot: URL!
    private var now = Date(timeIntervalSince1970: 0)
    private let processID: pid_t = 6262

    override func setUpWithError() throws {
        now = Date(timeIntervalSince1970: 0)
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardReviewRound2-\(UUID().uuidString)", isDirectory: true)
        dataRoot = tempRoot.appendingPathComponent("data", isDirectory: true)
        exportRoot = tempRoot.appendingPathComponent("ShakeBoardDragOut-\(processID)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        DragImageOptimizer.clearTemp(root: tempRoot, processID: processID)
    }

    override func tearDownWithError() throws {
        DragImageOptimizer.clearTemp(root: tempRoot, processID: processID)
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func makeStore() -> ClipStore {
        let store = ClipStore(baseDir: dataRoot, clock: { [unowned self] in self.now })
        store.load()
        return store
    }

    @discardableResult
    private func ingest(_ store: ClipStore, _ items: [[RawRep]]) -> Clip {
        let done = expectation(description: "ingest")
        var result: Clip?
        store.ingest(
            CapturedClipboard(
                snapshot: RawSnapshot(changeCount: 1, allTypes: [], items: items),
                sourceBundleID: nil,
                sourceAppName: nil,
                capturedAt: now
            )
        ) { clip, _ in
            result = clip
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        store.flush()
        return result!
    }

    private func registry(maxCount: Int = 32, maxBytes: Int = 256 * 1024 * 1024,
                          scheduler: @escaping StripExportScheduler = { _, work in work() })
        -> StripExportRegistry {
        StripExportRegistry(
            root: exportRoot,
            processID: processID,
            clock: { [unowned self] in self.now },
            isAlive: { _ in false },
            scheduler: scheduler,
            liveWindow: 120,
            maxCount: maxCount,
            maxBytes: maxBytes
        )
    }

    private func makeImages(_ count: Int, ext: String = "png") throws -> [URL] {
        let originals = tempRoot.appendingPathComponent("originals-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        return try (0..<count).map { index in
            let url = originals.appendingPathComponent(String(format: "%03d", index) + "." + ext)
            let type: UTType = ext == "png" ? .png : .tiff
            try imageData(12, 10, type: type).write(to: url)
            return url
        }
    }

    private func makeHEIC(_ name: String) throws -> URL {
        let url = tempRoot.appendingPathComponent(name)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(imageData(12, 10, type: .png) as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func optimized(_ sources: [URL]) -> [URL] {
        DragImageOptimizer.optimizedBatch(
            sources,
            reduce: true,
            budget: .standard,
            root: tempRoot,
            processID: processID,
            cacheLimit: 128,
            liveWindow: 120,
            now: { self.now }
        )
    }

    private func inode(of url: URL) throws -> UInt64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw CocoaError(.fileReadUnknown) }
        return UInt64(info.st_ino)
    }

    private func assertFreshDirectory(_ fresh: URL, replacing old: URL, clipID: UUID,
                                      file: StaticString = #filePath, line: UInt = #line) throws {
        let clipDirectory = exportRoot.appendingPathComponent(clipID.uuidString, isDirectory: true)
        let freshDirectory = fresh.deletingLastPathComponent()
        XCTAssertNotEqual(fresh, old, file: file, line: line)
        XCTAssertEqual(fresh.lastPathComponent, old.lastPathComponent, file: file, line: line)
        XCTAssertEqual(freshDirectory.deletingLastPathComponent().standardizedFileURL,
                       clipDirectory.standardizedFileURL, file: file, line: line)
        let mode = try FileManager.default.attributesOfItem(atPath: freshDirectory.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o700, file: file, line: line)
    }

    private struct StateFixture {
        let shelf: ShelfModel
        let store: ClipStore
        let pins: ClipPins
        let state: StripState
        let item: ShelfItem
        let clip: Clip
    }

    private func makeStateFixture(_ name: String = UUID().uuidString) throws -> StateFixture {
        let base = tempRoot.appendingPathComponent("state-\(name)", isDirectory: true)
        let shelfDirectory = base.appendingPathComponent("Shelf", isDirectory: true)
        try FileManager.default.createDirectory(at: shelfDirectory, withIntermediateDirectories: true)
        let image = shelfDirectory.appendingPathComponent("owned.png")
        try Data([0]).write(to: image)
        let shelf = ShelfModel(baseDir: base)
        XCTAssertEqual(shelf.add([image], owned: true), 1)
        let item = try XCTUnwrap(shelf.items.first)
        let store = ClipStore(baseDir: base)
        store.load()
        let clip = ingest(store, [[textRep("selected copy")]])
        let pins = ClipPins(baseDir: base)
        pins.load()
        let state = StripState(shelf: shelf, store: store, pins: pins)
        return StateFixture(shelf: shelf, store: store, pins: pins, state: state, item: item, clip: clip)
    }

    func testImageCaptureActionAlwaysIngestsWhenShelfCaptureIsEnabled() {
        let now = Date(timeIntervalSince1970: 1_000)
        for show in [false, true] {
            for age in [1.0, 3.0] {
                XCTAssertEqual(
                    AppDelegate.imageCaptureAction(
                        addImagesToShelf: true,
                        showOnImageCopy: show,
                        lastReveal: now.addingTimeInterval(-age),
                        now: now
                    ),
                    .ingestToShelf
                )
            }
        }
    }

    func testImageCaptureActionNeverActsWhenShelfCaptureIsDisabled() {
        let now = Date(timeIntervalSince1970: 1_000)
        for show in [false, true] {
            for age in [1.0, 3.0] {
                XCTAssertEqual(
                    AppDelegate.imageCaptureAction(
                        addImagesToShelf: false,
                        showOnImageCopy: show,
                        lastReveal: now.addingTimeInterval(-age),
                        now: now
                    ),
                    .none,
                    "disabled capture must do nothing for show=\(show), age=\(age)"
                )
            }
        }
    }

    func testStandardBatchPlansThirtyRequiredTwelveMegapixelImages() {
        let candidates = (0..<30).map { _ in
            BatchCandidate(declaredPixels: 12_000_000, isRequired: true, isCached: false)
        }

        XCTAssertEqual(DragImageOptimizer.planBatch(candidates, budget: .standard), Set(0..<30))
    }

    func testBatchPlansRequiredConversionBeforeOptionalReductions() {
        let optional = (0..<64).map { _ in
            BatchCandidate(declaredPixels: 12_000_000, isRequired: false, isCached: false)
        }
        let candidates = optional + [
            BatchCandidate(declaredPixels: 12_000_000, isRequired: true, isCached: false)
        ]
        let expected = Set(0..<63).union(Set([64]))

        XCTAssertEqual(DragImageOptimizer.planBatch(candidates, budget: .standard), expected)
    }

    func testStandardBatchPlansOnlyFirstSixtyFourOptionalCandidates() {
        let candidates = (0..<70).map { _ in
            BatchCandidate(declaredPixels: 1, isRequired: false, isCached: false)
        }

        XCTAssertEqual(DragImageOptimizer.planBatch(candidates, budget: .standard), Set(0..<64))
    }

    func testPixelExhaustionStopsRequiredClassButOptionalClassUsesRemainder() {
        let candidates = [
            BatchCandidate(declaredPixels: 12_000_000, isRequired: true, isCached: false),
            BatchCandidate(declaredPixels: 12_000_000, isRequired: true, isCached: false),
            BatchCandidate(declaredPixels: 12_000_000, isRequired: true, isCached: false),
            BatchCandidate(declaredPixels: 5_000_000, isRequired: false, isCached: false),
        ]
        let budget = DragBatchBudget(maxImageCount: 10, maxSourcePixels: 30_000_000)

        XCTAssertEqual(DragImageOptimizer.planBatch(candidates, budget: budget), Set([0, 1, 3]))
    }

    func testCachedBatchCandidatesAreNotPlannedAndConsumeNoBudget() {
        let candidates = [
            BatchCandidate(declaredPixels: 12_000_000, isRequired: true, isCached: true),
            BatchCandidate(declaredPixels: 12_000_000, isRequired: true, isCached: false),
            BatchCandidate(declaredPixels: 12_000_000, isRequired: false, isCached: false),
        ]
        let budget = DragBatchBudget(maxImageCount: 2, maxSourcePixels: 24_000_000)

        XCTAssertEqual(DragImageOptimizer.planBatch(candidates, budget: budget), Set([1, 2]))
    }

    func testStandardBatchReturnsSeventyExistingPNGURLsInInputOrderWithFirstSixtyFourOptimized() throws {
        let originals = try makeImages(70)

        let urls = optimized(originals)

        XCTAssertEqual(urls.count, originals.count)
        XCTAssertEqual(Array(urls.prefix(64)).map { $0.deletingPathExtension().lastPathComponent },
                       Array(originals.prefix(64)).map { $0.deletingPathExtension().lastPathComponent })
        for index in 0..<64 { XCTAssertNotEqual(urls[index], originals[index]) }
        XCTAssertEqual(Array(urls.dropFirst(64)), Array(originals.dropFirst(64)))
        XCTAssertTrue(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testRequiredHEICAfterSixtyFourPNGsDisplacesOnlyLastOptionalReduction() throws {
        let pngs = try makeImages(64)
        let heic = try makeHEIC("required-last.heic")
        let originals = pngs + [heic]

        let urls = optimized(originals)

        XCTAssertEqual(urls.count, originals.count)
        for index in 0..<63 { XCTAssertNotEqual(urls[index], pngs[index]) }
        XCTAssertEqual(urls[63], pngs[63])
        XCTAssertNotEqual(urls[64], heic)
        XCTAssertEqual(urls[64].pathExtension.lowercased(), "jpg")
        XCTAssertTrue(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testEditedExportGetsFreshOriginalCopyAndLeavesUserFileUntouched() throws {
        let store = makeStore()
        let clip = ingest(store, [[textRep("original text")]])
        let exports = registry()
        let first = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        try Data("user edited text with a different size".utf8).write(to: first)

        let fresh = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)

        try assertFreshDirectory(fresh, replacing: first, clipID: clip.id)
        XCTAssertEqual(try Data(contentsOf: fresh), Data("original text".utf8))
        XCTAssertEqual(try Data(contentsOf: first), Data("user edited text with a different size".utf8))
        let mode = try FileManager.default.attributesOfItem(atPath: fresh.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
    }

    func testModificationDateOnlyEditGetsFreshExport() throws {
        let store = makeStore()
        let clip = ingest(store, [[textRep("same bytes")]])
        let exports = registry()
        let first = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 12_345)],
            ofItemAtPath: first.path
        )

        let fresh = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)

        try assertFreshDirectory(fresh, replacing: first, clipID: clip.id)
        XCTAssertEqual(try Data(contentsOf: fresh), Data("same bytes".utf8))
    }

    func testAtomicReplacementWithIdenticalBytesGetsFreshExport() throws {
        let store = makeStore()
        let clip = ingest(store, [[textRep("identical bytes")]])
        let exports = registry()
        let first = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        let oldInode = try inode(of: first)
        let replacement = first.deletingLastPathComponent().appendingPathComponent("replacement.tmp")
        try Data("identical bytes".utf8).write(to: replacement)
        let result = replacement.path.withCString { source in
            first.path.withCString { destination in Darwin.rename(source, destination) }
        }
        XCTAssertEqual(result, 0)
        XCTAssertNotEqual(try inode(of: first), oldInode)

        let fresh = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)

        try assertFreshDirectory(fresh, replacing: first, clipID: clip.id)
        XCTAssertEqual(try Data(contentsOf: fresh), Data("identical bytes".utf8))
    }

    func testUneditedExportStillReusesSameURLs() {
        let store = makeStore()
        let clip = ingest(store, [[textRep("unchanged")]])
        let exports = registry()

        let first = exports.files(for: clip, kind: .text, store: store)
        let second = exports.files(for: clip, kind: .text, store: store)

        XCTAssertEqual(second, first)
    }

    func testEditedAndMissingMultiImageExportIsFullyRematerializedInFreshDirectory() throws {
        let firstOriginal = imageData(12, 10, type: .png)
        let secondOriginal = imageData(10, 12, type: .png)
        let store = makeStore()
        let clip = ingest(store, [
            [RawRep(type: ClipTypes.png, data: firstOriginal)],
            [RawRep(type: ClipTypes.png, data: secondOriginal)],
        ])
        let exports = registry()
        let first = exports.files(for: clip, kind: .image, store: store)
        XCTAssertEqual(first.map(\.lastPathComponent), ["Image.png", "Image 2.png"])
        let editedBytes = Data("user image edit".utf8)
        try editedBytes.write(to: first[0])
        try FileManager.default.removeItem(at: first[1])

        let fresh = exports.files(for: clip, kind: .image, store: store)

        XCTAssertEqual(fresh.map(\.lastPathComponent), ["Image.png", "Image 2.png"])
        XCTAssertEqual(Set(fresh.map { $0.deletingLastPathComponent() }).count, 1)
        try assertFreshDirectory(fresh[0], replacing: first[0], clipID: clip.id)
        XCTAssertEqual(try Data(contentsOf: fresh[0]), firstOriginal)
        XCTAssertEqual(try Data(contentsOf: fresh[1]), secondOriginal)
        XCTAssertEqual(try Data(contentsOf: first[0]), editedBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: first[1].path))
    }

    func testCountCapLeavesEditedExportAndStillEvictsExpiredUneditedExport() throws {
        let store = makeStore()
        let exports = registry(maxCount: 1)
        let editedClip = ingest(store, [[textRep("edited01")]])
        let edited = try XCTUnwrap(exports.files(for: editedClip, kind: .text, store: store).first)
        let userBytes = Data("user changed this export".utf8)
        try userBytes.write(to: edited)
        now = Date(timeIntervalSince1970: 1)
        let expiredClip = ingest(store, [[textRep("expired2")]])
        let expired = try XCTUnwrap(exports.files(for: expiredClip, kind: .text, store: store).first)
        now = Date(timeIntervalSince1970: 200)
        let currentClip = ingest(store, [[textRep("current3")]])
        let current = try XCTUnwrap(exports.files(for: currentClip, kind: .text, store: store).first)

        XCTAssertEqual(try? Data(contentsOf: edited), userBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: current.path))
    }

    func testByteCapLeavesEditedExportAndStillEvictsExpiredUneditedExport() throws {
        let store = makeStore()
        let exports = registry(maxBytes: 8)
        let editedClip = ingest(store, [[textRep("12345678")]])
        let edited = try XCTUnwrap(exports.files(for: editedClip, kind: .text, store: store).first)
        let userBytes = Data("user bytes exceed the cap".utf8)
        try userBytes.write(to: edited)
        now = Date(timeIntervalSince1970: 1)
        let expiredClip = ingest(store, [[textRep("abcdefgh")]])
        let expired = try XCTUnwrap(exports.files(for: expiredClip, kind: .text, store: store).first)
        now = Date(timeIntervalSince1970: 200)
        let currentClip = ingest(store, [[textRep("ABCDEFGH")]])
        let current = try XCTUnwrap(exports.files(for: currentClip, kind: .text, store: store).first)

        XCTAssertEqual(try? Data(contentsOf: edited), userBytes)
        XCTAssertFalse(FileManager.default.fileExists(atPath: expired.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: current.path))
    }

    func testImmediateReleaseLeavesEditedExportInPlace() throws {
        let store = makeStore()
        let clip = ingest(store, [[textRep("released")]])
        let exports = registry()
        let url = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        let userBytes = Data("edited before release".utf8)
        try userBytes.write(to: url)
        now = Date(timeIntervalSince1970: 200)

        exports.release(clipsGone: Set([clip.id]))

        XCTAssertEqual(try? Data(contentsOf: url), userBytes)
    }

    func testDeferredReleaseLeavesExportEditedDuringGracePeriodInPlace() throws {
        var scheduled: [() -> Void] = []
        let store = makeStore()
        let clip = ingest(store, [[textRep("deferred")]])
        let exports = registry(scheduler: { _, work in scheduled.append(work) })
        let url = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        now = Date(timeIntervalSince1970: 10)
        exports.release(clipsGone: Set([clip.id]))
        XCTAssertEqual(scheduled.count, 1)
        let userBytes = Data("edited during grace".utf8)
        try userBytes.write(to: url)
        now = Date(timeIntervalSince1970: 121)

        scheduled.first?()

        XCTAssertEqual(try? Data(contentsOf: url), userBytes)
    }

    func testClearRemovesEditedExportAndFreshReplacementDirectory() throws {
        let store = makeStore()
        let clip = ingest(store, [[textRep("clear me")]])
        let exports = registry()
        let edited = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        try Data("user edit before clear".utf8).write(to: edited)
        let fresh = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        XCTAssertNotEqual(fresh, edited)

        exports.clear()

        XCTAssertFalse(FileManager.default.fileExists(atPath: edited.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: fresh.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: exportRoot.path))
    }

    func testMissingExportRecreatesOriginalNameInOriginalDirectory() throws {
        let store = makeStore()
        let clip = ingest(store, [[textRep("missing export")]])
        let exports = registry()
        let original = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        try FileManager.default.removeItem(at: original)

        let recreated = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)

        XCTAssertEqual(recreated, original)
        XCTAssertEqual(try Data(contentsOf: recreated), Data("missing export".utf8))
    }

    func testDismissTransientPromptsClearsOnlyPendingShelfRemoval() throws {
        let fixture = try makeStateFixture()
        fixture.state.query = "selected"
        fixture.state.filter = .text
        fixture.state.cursor = .clip(fixture.clip.id)
        fixture.state.picks.toggle(fixture.clip.id)
        fixture.state.notice = "keep this notice"
        fixture.state.pendingShelfRemoval = fixture.item.id
        let cursor = fixture.state.cursor
        let picks = fixture.state.picks

        fixture.state.dismissTransientPrompts()

        XCTAssertNil(fixture.state.pendingShelfRemoval)
        XCTAssertEqual(fixture.state.cursor, cursor)
        XCTAssertEqual(fixture.state.picks, picks)
        XCTAssertEqual(fixture.state.notice, "keep this notice")
        XCTAssertEqual(fixture.state.query, "selected")
        XCTAssertEqual(fixture.state.filter, .text)
        XCTAssertNotNil(fixture.state.file(fixture.item.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.item.url.path))
    }

    func testDismissTransientPromptsIsNoOpWithoutPendingRequest() throws {
        let fixture = try makeStateFixture()
        fixture.state.cursor = .clip(fixture.clip.id)
        fixture.state.picks.toggle(fixture.clip.id)
        fixture.state.notice = "unchanged"
        let cursor = fixture.state.cursor
        let picks = fixture.state.picks

        fixture.state.dismissTransientPrompts()

        XCTAssertNil(fixture.state.pendingShelfRemoval)
        XCTAssertEqual(fixture.state.cursor, cursor)
        XCTAssertEqual(fixture.state.picks, picks)
        XCTAssertEqual(fixture.state.notice, "unchanged")
    }

    func testOpeningRevealClearsPendingShelfRemovalWithoutRemovingShelfItem() throws {
        let fixture = try makeStateFixture()
        fixture.state.pendingShelfRemoval = fixture.item.id

        _ = fixture.state.revealForNewShelfImage(
            fixture.item.id,
            stripWasShown: false,
            summoned: false,
            isPreviewing: false,
            isDragging: false
        )

        XCTAssertNil(fixture.state.pendingShelfRemoval)
        XCTAssertNotNil(fixture.state.file(fixture.item.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.item.url.path))
    }

    func testLeftAloneRevealKeepsPendingShelfRemovalForOpenStrip() throws {
        let fixture = try makeStateFixture()
        fixture.state.filter = .text
        fixture.state.pendingShelfRemoval = fixture.item.id

        let outcome = fixture.state.revealForNewShelfImage(
            fixture.item.id,
            stripWasShown: true,
            summoned: false,
            isPreviewing: false,
            isDragging: false
        )

        XCTAssertEqual(outcome, .leftAlone)
        XCTAssertEqual(fixture.state.pendingShelfRemoval, fixture.item.id)
        XCTAssertNotNil(fixture.state.file(fixture.item.id))
        XCTAssertTrue(FileManager.default.fileExists(atPath: fixture.item.url.path))
    }
}
