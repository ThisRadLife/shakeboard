import XCTest
import UniformTypeIdentifiers
@testable import ShakeBoard

@MainActor
final class DragExportTests: XCTestCase {
    private var tempRoot: URL!
    private var dataRoot: URL!
    private var exportRoot: URL!
    private var now = Date(timeIntervalSince1970: 0)
    private let processID: pid_t = 5151

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardDragExportTests-\(UUID().uuidString)", isDirectory: true)
        dataRoot = tempRoot.appendingPathComponent("data", isDirectory: true)
        exportRoot = tempRoot.appendingPathComponent("ShakeBoardDragOut-\(processID)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func makeStore() -> ClipStore {
        let store = ClipStore(baseDir: dataRoot, clock: { [unowned self] in self.now })
        store.load()
        return store
    }

    @discardableResult
    private func ingest(_ store: ClipStore, _ items: [[RawRep]]) -> Clip {
        let expectation = expectation(description: "ingest")
        var result: Clip?
        store.ingest(CapturedClipboard(snapshot: RawSnapshot(changeCount: 1, allTypes: [], items: items),
                                       sourceBundleID: nil, sourceAppName: nil, capturedAt: now)) { clip, _ in
            result = clip
            expectation.fulfill()
        }
        wait(for: [expectation], timeout: 5)
        store.flush()
        return result!
    }

    private func registry(maxCount: Int = 32, maxBytes: Int = 256 * 1024 * 1024,
                          scheduler: @escaping StripExportScheduler = { _, work in work() },
                          isAlive: @escaping (pid_t) -> Bool = { _ in false }) -> StripExportRegistry {
        StripExportRegistry(root: exportRoot, processID: processID, clock: { [unowned self] in self.now },
                            isAlive: isAlive, scheduler: scheduler, liveWindow: 120,
                            maxCount: maxCount, maxBytes: maxBytes)
    }

    private func directories(in root: URL) -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
    }

    func testExportsAreKeyedByClipIDAndRepeatedDragReusesURLs() {
        let store = makeStore()
        let clip = ingest(store, [[textRep("same clip")]])
        let exports = registry()

        let first = exports.files(for: clip, kind: .text, store: store)
        let second = exports.files(for: clip, kind: .text, store: store)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.first?.deletingLastPathComponent().lastPathComponent, clip.id.uuidString)
        XCTAssertEqual(directories(in: exportRoot).count, 1)
    }

    func testMissingExportIsRegeneratedWithoutLeavingAnotherClipDirectory() throws {
        let store = makeStore()
        let clip = ingest(store, [[textRep("moved by receiver")]])
        let exports = registry()
        let first = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        let moved = tempRoot.appendingPathComponent("received.txt")
        try FileManager.default.moveItem(at: first, to: moved)

        let regenerated = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)

        XCTAssertTrue(FileManager.default.fileExists(atPath: regenerated.path))
        XCTAssertEqual(regenerated.lastPathComponent, first.lastPathComponent)
        XCTAssertEqual(regenerated.deletingLastPathComponent().lastPathComponent, clip.id.uuidString)
        XCTAssertEqual(directories(in: exportRoot).count, 1)
        XCTAssertTrue(FileManager.default.fileExists(atPath: moved.path))
    }

    func testRepeatedDragAfterTheLiveWindowReusesTheSameFilesAndNames() throws {
        let store = makeStore()
        let clip = ingest(store, [[textRep("snippet")]])
        let exports = registry()
        let first = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)

        now = Date(timeIntervalSince1970: 10)
        let second = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        now = Date(timeIntervalSince1970: 200)
        let third = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first, third)
        XCTAssertEqual(first.lastPathComponent, "snippet.txt")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertEqual(directories(in: exportRoot).count, 1)
    }

    func testRepeatedMultiImageDragAfterTheLiveWindowReusesTheSameFilesAndNames() {
        let store = makeStore()
        let clip = ingest(store, [
            [RawRep(type: ClipTypes.png, data: imageData(3, 3, type: .png))],
            [RawRep(type: ClipTypes.png, data: imageData(5, 5, type: .png))],
        ])
        let exports = registry()
        let first = exports.files(for: clip, kind: .image, store: store)

        now = Date(timeIntervalSince1970: 200)
        let second = exports.files(for: clip, kind: .image, store: store)

        XCTAssertEqual(first, second)
        XCTAssertEqual(first.map(\.lastPathComponent), ["Image.png", "Image 2.png"])
        XCTAssertTrue(first.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(directories(in: exportRoot).count, 1)
    }

    func testPartiallyMissingMultiImageExportRecreatesOnlyTheMissingFileWithItsOriginalName() throws {
        let store = makeStore()
        let clip = ingest(store, [
            [RawRep(type: ClipTypes.png, data: imageData(3, 3, type: .png))],
            [RawRep(type: ClipTypes.png, data: imageData(5, 5, type: .png))],
        ])
        let exports = registry()
        let first = exports.files(for: clip, kind: .image, store: store)
        XCTAssertEqual(first.map(\.lastPathComponent), ["Image.png", "Image 2.png"])
        try FileManager.default.removeItem(at: try XCTUnwrap(first.last))

        let regenerated = exports.files(for: clip, kind: .image, store: store)

        XCTAssertEqual(regenerated, first)
        XCTAssertEqual(regenerated.map(\.lastPathComponent), ["Image.png", "Image 2.png"])
        XCTAssertTrue(regenerated.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testReconcileImmediatelyRemovesAnOldDepartedClipExport() throws {
        let store = makeStore()
        let clip = ingest(store, [[textRep("old export")]])
        let exports = registry()
        let url = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        let pins = ClipPins(baseDir: dataRoot)
        pins.load()
        let state = StripState(shelf: ShelfModel(baseDir: dataRoot), store: store, pins: pins,
                               exportRegistry: exports)
        state.reconcile()
        now = Date(timeIntervalSince1970: 200)

        store.remove(clip.id)
        store.flush()
        state.reconcile()

        XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }

    func testReconcileDefersFreshDepartedClipUntilLiveWindowEnds() throws {
        var scheduled: [() -> Void] = []
        let exports = registry(scheduler: { _, work in scheduled.append(work) })
        let store = makeStore()
        let clip = ingest(store, [[textRep("fresh export")]])
        let url = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        let pins = ClipPins(baseDir: dataRoot)
        pins.load()
        let state = StripState(shelf: ShelfModel(baseDir: dataRoot), store: store, pins: pins,
                               exportRegistry: exports)
        state.reconcile()
        now = Date(timeIntervalSince1970: 10)

        store.remove(clip.id)
        store.flush()
        state.reconcile()

        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(scheduled.count, 1)
        now = Date(timeIntervalSince1970: 121)
        scheduled.first?()
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.deletingLastPathComponent().path))
    }

    func testClearImmediatelyRemovesLiveExports() throws {
        let store = makeStore()
        let clip = ingest(store, [[textRep("private live export")]])
        let exports = registry()
        let url = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))

        exports.clear()

        XCTAssertFalse(FileManager.default.fileExists(atPath: exportRoot.path))
    }

    func testClearCancelsDeferredRemovalSoItCannotDeleteANewGeneration() throws {
        var scheduled: [() -> Void] = []
        let exports = registry(scheduler: { _, work in scheduled.append(work) })
        let store = makeStore()
        let clip = ingest(store, [[textRep("deferred clear")]])
        _ = exports.files(for: clip, kind: .text, store: store)
        exports.release(clipsGone: [clip.id])
        XCTAssertEqual(scheduled.count, 1)

        exports.clear()
        let regenerated = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        scheduled.first?()

        XCTAssertTrue(FileManager.default.fileExists(atPath: regenerated.path))
    }

    func testCountCapEvictsLeastRecentlyDraggedExpiredExport() throws {
        let store = makeStore()
        let exports = registry(maxCount: 2)
        let first = ingest(store, [[textRep("first")]])
        let firstURL = try XCTUnwrap(exports.files(for: first, kind: .text, store: store).first)
        now = Date(timeIntervalSince1970: 1)
        let second = ingest(store, [[textRep("second")]])
        let secondURL = try XCTUnwrap(exports.files(for: second, kind: .text, store: store).first)
        now = Date(timeIntervalSince1970: 200)
        let third = ingest(store, [[textRep("third")]])
        let thirdURL = try XCTUnwrap(exports.files(for: third, kind: .text, store: store).first)

        XCTAssertFalse(FileManager.default.fileExists(atPath: firstURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: thirdURL.path))
        XCTAssertEqual(directories(in: exportRoot).count, 2)
    }

    func testByteCapEvictsExpiredExportsButNeverLiveOnes() throws {
        let store = makeStore()
        let exports = registry(maxBytes: 12)
        let first = ingest(store, [[textRep("12345678")]])
        let firstURL = try XCTUnwrap(exports.files(for: first, kind: .text, store: store).first)
        now = Date(timeIntervalSince1970: 1)
        let second = ingest(store, [[textRep("abcdefgh")]])
        let secondURL = try XCTUnwrap(exports.files(for: second, kind: .text, store: store).first)
        XCTAssertTrue(FileManager.default.fileExists(atPath: firstURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: secondURL.path), "all-live exports may temporarily exceed the cap")

        now = Date(timeIntervalSince1970: 200)
        let third = ingest(store, [[textRep("ABCDEFGH")]])
        let thirdURL = try XCTUnwrap(exports.files(for: third, kind: .text, store: store).first)
        XCTAssertFalse(FileManager.default.fileExists(atPath: firstURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondURL.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: thirdURL.path))
    }

    func testDeadProcessSweepKeepsLiveMalformedRegularAndSymlinkTargets() throws {
        let dead = tempRoot.appendingPathComponent("ShakeBoardDragOut-111")
        let live = tempRoot.appendingPathComponent("ShakeBoardDragOut-222")
        for dir in [dead, live, exportRoot!] {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try Data("x".utf8).write(to: dir.appendingPathComponent("item"))
        }
        let malformed = ["ShakeBoardDragOut-", "ShakeBoardDragOut-abc", "ShakeBoardDragOut-12x"]
        for name in malformed { try FileManager.default.createDirectory(at: tempRoot.appendingPathComponent(name), withIntermediateDirectories: true) }
        let regular = tempRoot.appendingPathComponent("ShakeBoardDragOut-333")
        try Data("regular".utf8).write(to: regular)
        let target = tempRoot.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let targetFile = target.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: targetFile)
        let link = tempRoot.appendingPathComponent("ShakeBoardDragOut-444")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
        let exports = registry(isAlive: { $0 == 222 })

        exports.clear()

        XCTAssertFalse(FileManager.default.fileExists(atPath: dead.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: exportRoot.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: regular.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: targetFile.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: link.path), "policy: leave the symlink entry in place")
        for name in malformed { XCTAssertTrue(FileManager.default.fileExists(atPath: tempRoot.appendingPathComponent(name).path)) }
    }

    func testTextAndMultiImageExportsKeepNamesContentAndPermissions() throws {
        let store = makeStore()
        let exports = registry()
        let text = ingest(store, [[textRep("one")], [textRep("two")]])
        let textURL = try XCTUnwrap(exports.files(for: text, kind: .text, store: store).first)
        XCTAssertEqual(try String(contentsOf: textURL, encoding: .utf8), "one\ntwo")
        XCTAssertEqual(textURL.lastPathComponent, "one.txt")
        let textMode = try FileManager.default.attributesOfItem(atPath: textURL.path)[.posixPermissions] as? NSNumber
        let dirMode = try FileManager.default.attributesOfItem(atPath: textURL.deletingLastPathComponent().path)[.posixPermissions] as? NSNumber
        let rootMode = try FileManager.default.attributesOfItem(atPath: exportRoot.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(textMode?.intValue, 0o600)
        XCTAssertEqual(dirMode?.intValue, 0o700)
        XCTAssertEqual(rootMode?.intValue, 0o700)

        let images = ingest(store, [
            [RawRep(type: ClipTypes.png, data: imageData(3, 3, type: .png))],
            [RawRep(type: ClipTypes.png, data: imageData(5, 5, type: .png))],
        ])
        let imageURLs = exports.files(for: images, kind: .image, store: store)
        XCTAssertEqual(imageURLs.map(\.lastPathComponent), ["Image.png", "Image 2.png"])
        for url in imageURLs {
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
            XCTAssertEqual(mode?.intValue, 0o600)
        }
    }
}
