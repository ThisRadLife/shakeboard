import XCTest
import AppKit
import ImageIO
import UniformTypeIdentifiers
@testable import ShakeBoard

@MainActor
final class DragBatchTests: XCTestCase {
    private var tempRoot: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!
    private let processID: pid_t = 4242

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardDragBatchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        suiteName = "ShakeBoardDragBatchTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
        defaults.set(true, forKey: "reduceOnDrag")
        DragImageOptimizer.clearTemp(root: tempRoot, processID: processID)
    }

    override func tearDownWithError() throws {
        if let defaults, let suiteName { defaults.removePersistentDomain(forName: suiteName) }
        DragImageOptimizer.clearTemp(root: tempRoot, processID: processID)
        try? FileManager.default.removeItem(at: tempRoot)
    }

    private func makeImages(_ count: Int, width: Int = 12, height: Int = 10,
                            ext: String = "png", prefix: String = "") throws -> [URL] {
        let originals = tempRoot.appendingPathComponent("originals-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: originals, withIntermediateDirectories: true)
        return try (0..<count).map { index in
            let url = originals.appendingPathComponent(prefix + String(format: "%03d", index) + "." + ext)
            try imageData(width, height, type: ext == "png" ? .png : .tiff).write(to: url)
            return url
        }
    }

    private func makeHEIC(_ name: String, width: Int = 12, height: Int = 10) throws -> URL {
        let url = tempRoot.appendingPathComponent(name)
        let png = imageData(width, height, type: .png)
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let destination = try XCTUnwrap(
            CGImageDestinationCreateWithURL(url as CFURL, UTType.heic.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return url
    }

    private func batch(_ urls: [URL], budget: DragBatchBudget,
                       cap: Int = Limits.optimizerCacheEntries, now: Date = Date(timeIntervalSince1970: 0)) -> [URL] {
        DragImageOptimizer.optimizedBatch(urls, reduce: true, budget: budget, root: tempRoot,
                                          processID: processID, cacheLimit: cap,
                                          liveWindow: 120, now: { now })
    }

    func testShelfDragURLsSeventyImagesAllExistAndStayInVisibleOrder() throws {
        let originals = try makeImages(70)
        let model = ShelfModel(baseDir: tempRoot.appendingPathComponent("data"), defaults: defaults,
                               dragBudget: DragBatchBudget(maxImageCount: 100, maxSourcePixels: 1_000_000),
                               dragBatch: { [root = tempRoot!, processID = processID] urls, reduce, budget in
            DragImageOptimizer.optimizedBatch(urls, reduce: reduce, budget: budget,
                                              root: root, processID: processID,
                                              cacheLimit: Limits.optimizerCacheEntries)
        })
        model.add(originals)

        let urls = model.dragURLs(ordered: Array(model.items.reversed()))

        XCTAssertEqual(urls.count, 70)
        XCTAssertEqual(urls.map { $0.deletingPathExtension().lastPathComponent },
                       originals.reversed().map { $0.deletingPathExtension().lastPathComponent })
        XCTAssertTrue(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
                      "a later encode in one drag must not evict an earlier returned URL")
    }

    func testBatchCountBudgetOptimizesOnlyFirstThreeImages() throws {
        let originals = try makeImages(10)
        let urls = batch(originals, budget: DragBatchBudget(maxImageCount: 3, maxSourcePixels: 1_000_000))
        let tempDirectory = DragImageOptimizer.directory(root: tempRoot, processID: processID).path + "/"
        XCTAssertEqual(urls.filter { $0.path.hasPrefix(tempDirectory) }.count, 3)
        XCTAssertEqual(Array(urls.dropFirst(3)), Array(originals.dropFirst(3)))
    }

    func testBatchPixelBudgetOptimizesOnlyImagesThatFit() throws {
        let originals = try makeImages(5, width: 10, height: 10)
        let urls = batch(originals, budget: DragBatchBudget(maxImageCount: 10, maxSourcePixels: 200))
        XCTAssertNotEqual(urls[0], originals[0])
        XCTAssertNotEqual(urls[1], originals[1])
        XCTAssertEqual(Array(urls.dropFirst(2)), Array(originals.dropFirst(2)))
    }

    func testCacheHitDoesNotConsumeBatchCountBudget() throws {
        let originals = try makeImages(3)
        let cached = batch([originals[0]], budget: .standard)[0]
        let urls = batch(originals, budget: DragBatchBudget(maxImageCount: 1, maxSourcePixels: 1_000_000))
        XCTAssertEqual(urls[0], cached)
        XCTAssertNotEqual(urls[1], originals[1])
        XCTAssertEqual(urls[2], originals[2])
    }

    func testHEICAndTIFFPastBudgetAreReturnedAsOriginals() throws {
        let heic = try makeHEIC("past-budget.heic")
        let tiff = try makeImages(1, ext: "tiff")[0]
        let urls = batch([heic, tiff], budget: DragBatchBudget(maxImageCount: 0, maxSourcePixels: 0))
        XCTAssertEqual(urls, [heic, tiff])
    }

    func testCurrentBatchCanExceedCacheCapWithoutDeletingItsFiles() throws {
        let originals = try makeImages(10)
        let urls = batch(originals, budget: DragBatchBudget(maxImageCount: 10, maxSourcePixels: 1_000_000), cap: 4)
        XCTAssertEqual(urls.count, 10)
        XCTAssertTrue(urls.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testYoungCacheEntriesStayOverCapThenOldEntriesTrimOnNextBatch() throws {
        let first = try makeImages(6)
        let young = batch(first, budget: DragBatchBudget(maxImageCount: 10, maxSourcePixels: 1_000_000),
                          cap: 4, now: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(young.allSatisfy { FileManager.default.fileExists(atPath: $0.path) },
                      "entries inside the live window may temporarily exceed the cap")

        let later = try makeImages(1, width: 13, height: 11, prefix: "later-")
        let laterOptimized = batch(later, budget: DragBatchBudget(maxImageCount: 10, maxSourcePixels: 1_000_000),
                                   cap: 4, now: Date(timeIntervalSince1970: 200))[0]
        let survivors = young.filter { FileManager.default.fileExists(atPath: $0.path) }
        XCTAssertEqual(survivors, Array(young[3...5]))
        XCTAssertLessThanOrEqual(survivors.count + 1, 4)
        for url in young[0...2] {
            XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        }
        for url in young[3...5] {
            XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: laterOptimized.path))
        let cacheFiles = try FileManager.default.contentsOfDirectory(
            at: DragImageOptimizer.directory(root: tempRoot, processID: processID),
            includingPropertiesForKeys: nil
        )
        XCTAssertEqual(cacheFiles.count, 4)
    }

    func testRepeatedDragReusesCachedTempFile() throws {
        let original = try makeImages(1)[0]
        let first = batch([original], budget: .standard)[0]
        let second = batch([original], budget: .standard)[0]
        XCTAssertEqual(second, first)
    }

    func testDragAndCacheTrimmingNeverModifyOriginals() throws {
        let originals = try makeImages(70)
        let before = try originals.map {
            (try Data(contentsOf: $0), try $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
        }
        _ = batch(originals, budget: DragBatchBudget(maxImageCount: 70, maxSourcePixels: 1_000_000), cap: 4)
        let extra = try makeImages(1, width: 15, height: 15)
        _ = batch(extra, budget: .standard, cap: 4, now: Date(timeIntervalSince1970: 200))

        for (index, url) in originals.enumerated() {
            XCTAssertEqual(try Data(contentsOf: url), before[index].0)
            XCTAssertEqual(try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                           before[index].1)
        }
    }

    func testOptimizerDirectoryIsPerProcessAndOwnerOnly() throws {
        let directory = DragImageOptimizer.directory(root: tempRoot, processID: processID)
        XCTAssertEqual(directory.lastPathComponent, "ShakeBoardDrag-\(processID)")
        let mode = try FileManager.default.attributesOfItem(atPath: directory.path)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o700)
    }

    func testSweepDeadRemovesOnlyDeadRealOwnedProcessDirectories() throws {
        let dead = tempRoot.appendingPathComponent("ShakeBoardDrag-111")
        let live = tempRoot.appendingPathComponent("ShakeBoardDrag-222")
        let own = tempRoot.appendingPathComponent("ShakeBoardDrag-\(processID)")
        let unrelated = tempRoot.appendingPathComponent("Other-111")
        for url in [dead, live, own, unrelated] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        }
        let malformed = ["ShakeBoardDrag-", "ShakeBoardDrag-abc", "ShakeBoardDrag-12x"]
        for name in malformed { try FileManager.default.createDirectory(at: tempRoot.appendingPathComponent(name), withIntermediateDirectories: true) }
        let regular = tempRoot.appendingPathComponent("ShakeBoardDrag-333")
        try Data("file".utf8).write(to: regular)
        let target = tempRoot.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let targetFile = target.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: targetFile)
        let link = tempRoot.appendingPathComponent("ShakeBoardDrag-999999")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        DragImageOptimizer.sweepDead(root: tempRoot, processID: processID,
                                     isAlive: { $0 == 222 }, now: Date(timeIntervalSince1970: 200_000))

        XCTAssertFalse(FileManager.default.fileExists(atPath: dead.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: live.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: own.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: regular.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: targetFile.path), "the symlink target must survive")
        XCTAssertTrue(FileManager.default.fileExists(atPath: link.path), "policy: leave the symlink entry in place")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.path))
        for name in malformed { XCTAssertTrue(FileManager.default.fileExists(atPath: tempRoot.appendingPathComponent(name).path)) }
    }

    func testSweepDeadClearsOnlyStaleLegacySharedDirectory() throws {
        let legacy = tempRoot.appendingPathComponent("ShakeBoardDrag")
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let old = Date(timeIntervalSince1970: 1_000)
        let child = legacy.appendingPathComponent("old.jpg")
        try Data("old".utf8).write(to: child)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: child.path)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: legacy.path)

        DragImageOptimizer.sweepDead(root: tempRoot, processID: processID,
                                     isAlive: { _ in false }, now: old.addingTimeInterval(25 * 3600))
        XCTAssertFalse(FileManager.default.fileExists(atPath: legacy.path))

        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        let freshChild = legacy.appendingPathComponent("fresh.jpg")
        try Data("fresh".utf8).write(to: freshChild)
        let now = Date(timeIntervalSince1970: 200_000)
        try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-60)], ofItemAtPath: freshChild.path)
        DragImageOptimizer.sweepDead(root: tempRoot, processID: processID,
                                     isAlive: { _ in false }, now: now)
        XCTAssertTrue(FileManager.default.fileExists(atPath: freshChild.path))
    }

    func testClearTempRemovesOwnProcessDirectoryForQuitCleanup() throws {
        let own = tempRoot.appendingPathComponent("ShakeBoardDrag-\(processID)")
        try FileManager.default.createDirectory(at: own, withIntermediateDirectories: true)
        try Data("drag".utf8).write(to: own.appendingPathComponent("item.jpg"))
        DragImageOptimizer.clearTemp(root: tempRoot, processID: processID)
        XCTAssertFalse(FileManager.default.fileExists(atPath: own.path))
    }
}
