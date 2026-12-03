import Foundation
import Darwin
import XCTest

@testable import ShakeBoard

@MainActor
final class ReviewRound3ExportTests: XCTestCase {
    private var tempRoot: URL!
    private var dataRoot: URL!
    private var exportRoot: URL!
    private var now = Date(timeIntervalSince1970: 0)
    private let processID: pid_t = 8383

    override func setUpWithError() throws {
        now = Date(timeIntervalSince1970: 0)
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardReviewRound3-\(UUID().uuidString)", isDirectory: true)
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

    private func ingestText(_ text: String, into store: ClipStore) -> Clip {
        let completed = expectation(description: "ingest")
        var result: Clip?
        let snapshot = RawSnapshot(changeCount: 1, allTypes: [], items: [[textRep(text)]])
        store.ingest(
            CapturedClipboard(
                snapshot: snapshot,
                sourceBundleID: nil,
                sourceAppName: nil,
                capturedAt: now
            )
        ) { clip, _ in
            result = clip
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)
        store.flush()
        return result!
    }

    private func registry(
        maxCount: Int = 32,
        maxBytes: Int = 256 * 1024 * 1024,
        scheduler: @escaping StripExportScheduler = { _, work in work() }
    ) -> StripExportRegistry {
        StripExportRegistry(
            root: exportRoot,
            processID: processID,
            clock: { [unowned self] in self.now },
            fileManager: .default,
            isAlive: { _ in false },
            scheduler: scheduler,
            liveWindow: 120,
            maxCount: maxCount,
            maxBytes: maxBytes
        )
    }

    private func clipDirectory(for clip: Clip) -> URL {
        exportRoot.appendingPathComponent(clip.id.uuidString, isDirectory: true).standardizedFileURL
    }

    private func permissions(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }

    private func createDirectory(_ url: URL, permissions: Int = 0o700) throws {
        try FileManager.default.createDirectory(
            at: url,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: permissions]
        )
        try FileManager.default.setAttributes(
            [.posixPermissions: permissions],
            ofItemAtPath: url.path
        )
    }

    private func assertFreshExport(
        _ urls: [URL],
        clip: Clip,
        originalBytes: Data,
        sameNameAs originalURL: URL,
        avoiding retainedURLs: [URL],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> URL {
        let fresh = try XCTUnwrap(urls.first, file: file, line: line)
        let clipDirectory = clipDirectory(for: clip)
        let containingDirectory = fresh.deletingLastPathComponent().standardizedFileURL

        XCTAssertEqual(urls.count, 1, file: file, line: line)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fresh.path), file: file, line: line)
        XCTAssertEqual(fresh.lastPathComponent, originalURL.lastPathComponent, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: fresh), originalBytes, file: file, line: line)
        for retainedURL in retainedURLs {
            XCTAssertNotEqual(fresh.standardizedFileURL, retainedURL.standardizedFileURL, file: file, line: line)
        }
        XCTAssertEqual(containingDirectory.deletingLastPathComponent(), clipDirectory, file: file, line: line)
        XCTAssertEqual(try permissions(of: exportRoot), 0o700, file: file, line: line)
        XCTAssertEqual(try permissions(of: clipDirectory), 0o700, file: file, line: line)
        XCTAssertEqual(try permissions(of: containingDirectory), 0o700, file: file, line: line)
        XCTAssertEqual(try permissions(of: fresh), 0o600, file: file, line: line)
        return fresh
    }

    private func assertFreshExport(
        _ urls: [URL],
        clip: Clip,
        originalText: String,
        expectedName: String,
        avoiding retainedURLs: [URL],
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> URL {
        let expectedURL = clipDirectory(for: clip).appendingPathComponent(expectedName)
        return try assertFreshExport(
            urls,
            clip: clip,
            originalBytes: Data(originalText.utf8),
            sameNameAs: expectedURL,
            avoiding: retainedURLs,
            file: file,
            line: line
        )
    }

    private struct DirectorySnapshot {
        let contents: [String]
        let permissions: Int
    }

    private func makeEmptySymlinkTarget(named name: String) throws -> (URL, DirectorySnapshot) {
        let target = tempRoot.appendingPathComponent(name, isDirectory: true)
        try createDirectory(target, permissions: 0o750)
        return (
            target,
            DirectorySnapshot(
                contents: try FileManager.default.contentsOfDirectory(atPath: target.path),
                permissions: try permissions(of: target)
            )
        )
    }

    private func assertDirectory(
        _ directory: URL,
        remains snapshot: DirectorySnapshot,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: directory.path),
            snapshot.contents,
            file: file,
            line: line
        )
        XCTAssertEqual(try permissions(of: directory), snapshot.permissions, file: file, line: line)
    }

    func testEditThenCountCapEvictionThenDragAgainGivesFreshOriginalCopy() throws {
        let originalText = "count cap original"
        let originalBytes = Data(originalText.utf8)
        let userBytes = Data("user edited this exported file to a different size".utf8)
        let store = makeStore()
        let exports = registry(maxCount: 1)
        let clipA = ingestText(originalText, into: store)
        let edited = try XCTUnwrap(exports.files(for: clipA, kind: .text, store: store).first)
        try userBytes.write(to: edited)

        now = Date(timeIntervalSince1970: 121)
        let clipB = ingestText("count cap trigger", into: store)
        XCTAssertFalse(exports.files(for: clipB, kind: .text, store: store).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: edited.path))
        XCTAssertEqual(try Data(contentsOf: edited), userBytes)

        let draggedAgain = exports.files(for: clipA, kind: .text, store: store)

        _ = try assertFreshExport(
            draggedAgain,
            clip: clipA,
            originalBytes: originalBytes,
            sameNameAs: edited,
            avoiding: [edited]
        )
        XCTAssertEqual(try Data(contentsOf: edited), userBytes)
    }

    func testEditThenReleaseThenDragAgainGivesFreshOriginalCopy() throws {
        let originalText = "immediate release original"
        let originalBytes = Data(originalText.utf8)
        let userBytes = Data("user edited before immediate release with more bytes".utf8)
        let store = makeStore()
        let exports = registry()
        let clip = ingestText(originalText, into: store)
        let edited = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        try userBytes.write(to: edited)
        now = Date(timeIntervalSince1970: 121)

        exports.release(clipsGone: Set([clip.id]))
        XCTAssertTrue(FileManager.default.fileExists(atPath: edited.path))
        XCTAssertEqual(try Data(contentsOf: edited), userBytes)

        let draggedAgain = exports.files(for: clip, kind: .text, store: store)

        _ = try assertFreshExport(
            draggedAgain,
            clip: clip,
            originalBytes: originalBytes,
            sameNameAs: edited,
            avoiding: [edited]
        )
        XCTAssertEqual(try Data(contentsOf: edited), userBytes)
    }

    func testEditThenDeferredReleaseThenDragAgainGivesFreshOriginalCopy() throws {
        var scheduled: [() -> Void] = []
        let originalText = "deferred release original"
        let originalBytes = Data(originalText.utf8)
        let userBytes = Data("user edited before deferred release with more bytes".utf8)
        let store = makeStore()
        let exports = registry(scheduler: { _, work in scheduled.append(work) })
        let clip = ingestText(originalText, into: store)
        let edited = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        try userBytes.write(to: edited)
        now = Date(timeIntervalSince1970: 10)

        exports.release(clipsGone: Set([clip.id]))
        XCTAssertEqual(scheduled.count, 1)
        XCTAssertEqual(try Data(contentsOf: edited), userBytes)
        now = Date(timeIntervalSince1970: 121)
        scheduled[0]()
        XCTAssertTrue(FileManager.default.fileExists(atPath: edited.path))
        XCTAssertEqual(try Data(contentsOf: edited), userBytes)

        let draggedAgain = exports.files(for: clip, kind: .text, store: store)

        _ = try assertFreshExport(
            draggedAgain,
            clip: clip,
            originalBytes: originalBytes,
            sameNameAs: edited,
            avoiding: [edited]
        )
        XCTAssertEqual(try Data(contentsOf: edited), userBytes)
    }

    func testUnrelatedLeftoverFilesInClipDirectoryDoNotBlockTheExport() throws {
        let originalText = "leftover export"
        let store = makeStore()
        let clip = ingestText(originalText, into: store)
        let clipDirectory = clipDirectory(for: clip)
        try createDirectory(clipDirectory)
        let finderMetadata = clipDirectory.appendingPathComponent(".DS_Store")
        let partialWrite = clipDirectory.appendingPathComponent("partial.tmp.1234")
        let finderBytes = Data("finder metadata".utf8)
        let partialBytes = Data("partial write bytes".utf8)
        try finderBytes.write(to: finderMetadata)
        try partialBytes.write(to: partialWrite)
        let exports = registry()

        let firstDrag = exports.files(for: clip, kind: .text, store: store)

        _ = try assertFreshExport(
            firstDrag,
            clip: clip,
            originalText: originalText,
            expectedName: "leftover export.txt",
            avoiding: [finderMetadata, partialWrite]
        )
        XCTAssertEqual(try Data(contentsOf: finderMetadata), finderBytes)
        XCTAssertEqual(try Data(contentsOf: partialWrite), partialBytes)

        let secondDrag = exports.files(for: clip, kind: .text, store: store)

        XCTAssertEqual(secondDrag, firstDrag)
        XCTAssertTrue(secondDrag.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(try Data(contentsOf: finderMetadata), finderBytes)
        XCTAssertEqual(try Data(contentsOf: partialWrite), partialBytes)
    }

    func testLeftoversRemainAfterCapEvictionAndDoNotBlockAFurtherDrag() throws {
        let originalText = "leftovers after eviction"
        let store = makeStore()
        let clip = ingestText(originalText, into: store)
        let clipDirectory = clipDirectory(for: clip)
        try createDirectory(clipDirectory)
        let finderMetadata = clipDirectory.appendingPathComponent(".DS_Store")
        let partialWrite = clipDirectory.appendingPathComponent("partial.tmp.1234")
        let finderBytes = Data("preserved finder metadata".utf8)
        let partialBytes = Data("preserved partial write".utf8)
        try finderBytes.write(to: finderMetadata)
        try partialBytes.write(to: partialWrite)
        let exports = registry(maxCount: 1)
        let firstDrag = exports.files(for: clip, kind: .text, store: store)
        XCTAssertFalse(firstDrag.isEmpty)

        now = Date(timeIntervalSince1970: 121)
        let capTrigger = ingestText("eviction trigger", into: store)
        XCTAssertFalse(exports.files(for: capTrigger, kind: .text, store: store).isEmpty)
        XCTAssertTrue(firstDrag.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        XCTAssertEqual(try Data(contentsOf: finderMetadata), finderBytes)
        XCTAssertEqual(try Data(contentsOf: partialWrite), partialBytes)

        let draggedAgain = exports.files(for: clip, kind: .text, store: store)

        _ = try assertFreshExport(
            draggedAgain,
            clip: clip,
            originalText: originalText,
            expectedName: "leftovers after eviction.txt",
            avoiding: [finderMetadata, partialWrite]
        )
        XCTAssertEqual(try Data(contentsOf: finderMetadata), finderBytes)
        XCTAssertEqual(try Data(contentsOf: partialWrite), partialBytes)
    }

    func testDeletedExportSubdirectoryRecoversOnTheFirstDrag() throws {
        let originalText = "deleted export subdirectory"
        let originalBytes = Data(originalText.utf8)
        let userBytes = Data("edited root export with a different byte count".utf8)
        let store = makeStore()
        let clip = ingestText(originalText, into: store)
        let exports = registry()
        let edited = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        try userBytes.write(to: edited)
        let firstFresh = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        let deletedDirectory = firstFresh.deletingLastPathComponent()
        XCTAssertEqual(deletedDirectory.deletingLastPathComponent().standardizedFileURL, clipDirectory(for: clip))
        try FileManager.default.removeItem(at: deletedDirectory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: clipDirectory(for: clip).path))
        XCTAssertEqual(try Data(contentsOf: edited), userBytes)

        let recovered = exports.files(for: clip, kind: .text, store: store)

        let recoveredURL = try assertFreshExport(
            recovered,
            clip: clip,
            originalBytes: originalBytes,
            sameNameAs: edited,
            avoiding: [edited, firstFresh]
        )
        XCTAssertNotEqual(recoveredURL.deletingLastPathComponent(), deletedDirectory)
        XCTAssertEqual(try Data(contentsOf: edited), userBytes)

        let reused = exports.files(for: clip, kind: .text, store: store)

        XCTAssertEqual(reused, recovered)
    }

    func testRegularFileReplacingExportSubdirectoryRecoversOnTheFirstDrag() throws {
        let originalText = "replaced export subdirectory"
        let originalBytes = Data(originalText.utf8)
        let userBytes = Data("edited root export before replacement with more bytes".utf8)
        let replacementBytes = Data("regular file replacing the export directory".utf8)
        let store = makeStore()
        let clip = ingestText(originalText, into: store)
        let exports = registry()
        let edited = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        try userBytes.write(to: edited)
        let firstFresh = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        let replacedDirectory = firstFresh.deletingLastPathComponent()
        try FileManager.default.removeItem(at: replacedDirectory)
        try replacementBytes.write(to: replacedDirectory)

        let recovered = exports.files(for: clip, kind: .text, store: store)

        let recoveredURL = try assertFreshExport(
            recovered,
            clip: clip,
            originalBytes: originalBytes,
            sameNameAs: edited,
            avoiding: [edited, firstFresh, replacedDirectory]
        )
        XCTAssertNotEqual(recoveredURL.deletingLastPathComponent(), replacedDirectory)
        XCTAssertEqual(try Data(contentsOf: replacedDirectory), replacementBytes)
        XCTAssertEqual(try Data(contentsOf: edited), userBytes)

        let reused = exports.files(for: clip, kind: .text, store: store)

        XCTAssertEqual(reused, recovered)
        XCTAssertEqual(try Data(contentsOf: replacedDirectory), replacementBytes)
    }

    // A foreign-owned directory cannot be created hermetically by this unit-test process.

    func testMaterializeItselfRefusesSymlinkRegularFileAndNonEmptyTargetDirectories() throws {
        let originalText = "materialize inner guard"
        let originalBytes = Data(originalText.utf8)
        let store = makeStore()
        let clip = ingestText(originalText, into: store)
        let fileManager = FileManager.default

        let (symlinkTarget, symlinkTargetSnapshot) = try makeEmptySymlinkTarget(
            named: "materialize-symlink-target"
        )
        let symlink = tempRoot.appendingPathComponent("materialize-symlink", isDirectory: true)
        try fileManager.createSymbolicLink(at: symlink, withDestinationURL: symlinkTarget)

        let symlinkURLs = StripExport.materialize(
            for: clip,
            kind: .text,
            store: store,
            targetDirectory: symlink,
            fileManager: fileManager
        )

        XCTAssertTrue(symlinkURLs.isEmpty)
        try assertDirectory(symlinkTarget, remains: symlinkTargetSnapshot)
        XCTAssertEqual(try fileManager.destinationOfSymbolicLink(atPath: symlink.path), symlinkTarget.path)

        let regularFile = tempRoot.appendingPathComponent("materialize-regular-file")
        let regularFileBytes = Data("target path is a regular file".utf8)
        try regularFileBytes.write(to: regularFile)

        let regularFileURLs = StripExport.materialize(
            for: clip,
            kind: .text,
            store: store,
            targetDirectory: regularFile,
            fileManager: fileManager
        )

        XCTAssertTrue(regularFileURLs.isEmpty)
        XCTAssertEqual(try Data(contentsOf: regularFile), regularFileBytes)

        let nonEmptyDirectory = tempRoot.appendingPathComponent("materialize-non-empty", isDirectory: true)
        try createDirectory(nonEmptyDirectory, permissions: 0o750)
        let existingFile = nonEmptyDirectory.appendingPathComponent("existing.txt")
        let existingBytes = Data("existing file must not be adopted".utf8)
        try existingBytes.write(to: existingFile)
        let nonEmptySnapshot = DirectorySnapshot(
            contents: try fileManager.contentsOfDirectory(atPath: nonEmptyDirectory.path),
            permissions: try permissions(of: nonEmptyDirectory)
        )

        let nonEmptyURLs = StripExport.materialize(
            for: clip,
            kind: .text,
            store: store,
            targetDirectory: nonEmptyDirectory,
            fileManager: fileManager
        )

        XCTAssertTrue(nonEmptyURLs.isEmpty)
        try assertDirectory(nonEmptyDirectory, remains: nonEmptySnapshot)
        XCTAssertEqual(try Data(contentsOf: existingFile), existingBytes)

        let realParent = tempRoot.appendingPathComponent("materialize-parent", isDirectory: true)
        try createDirectory(realParent, permissions: 0o750)
        let missingDirectory = realParent.appendingPathComponent("missing", isDirectory: true)

        let createdURLs = StripExport.materialize(
            for: clip,
            kind: .text,
            store: store,
            targetDirectory: missingDirectory,
            fileManager: fileManager
        )

        let createdFile = try XCTUnwrap(createdURLs.first)
        XCTAssertEqual(createdURLs.count, 1)
        XCTAssertEqual(createdFile.deletingLastPathComponent().standardizedFileURL, missingDirectory.standardizedFileURL)
        XCTAssertEqual(try permissions(of: missingDirectory), 0o700)
        XCTAssertEqual(try permissions(of: createdFile), 0o600)
        XCTAssertEqual(try Data(contentsOf: createdFile), originalBytes)
    }

    func testSymlinkExportRootIsRefusedWithoutTouchingTarget() throws {
        let store = makeStore()
        let clip = ingestText("symlink export root", into: store)
        let (target, snapshot) = try makeEmptySymlinkTarget(named: "root-symlink-target")
        try FileManager.default.createSymbolicLink(at: exportRoot, withDestinationURL: target)

        let urls = registry().files(for: clip, kind: .text, store: store)

        XCTAssertTrue(urls.isEmpty)
        try assertDirectory(target, remains: snapshot)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: exportRoot.path), target.path)
    }

    func testSymlinkClipDirectoryIsRefusedWithoutTouchingTarget() throws {
        let store = makeStore()
        let clip = ingestText("symlink clip directory", into: store)
        try createDirectory(exportRoot)
        let clipDirectory = clipDirectory(for: clip)
        let (target, snapshot) = try makeEmptySymlinkTarget(named: "clip-symlink-target")
        try FileManager.default.createSymbolicLink(at: clipDirectory, withDestinationURL: target)

        let urls = registry().files(for: clip, kind: .text, store: store)

        XCTAssertTrue(urls.isEmpty)
        try assertDirectory(target, remains: snapshot)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: clipDirectory.path), target.path)
    }

    func testRegularFileClipDirectoryIsRefusedWithoutChangingItsBytes() throws {
        let store = makeStore()
        let clip = ingestText("regular file clip directory", into: store)
        try createDirectory(exportRoot)
        let clipDirectory = clipDirectory(for: clip)
        let regularFileBytes = Data("clip directory path is a regular file".utf8)
        try regularFileBytes.write(to: clipDirectory)

        let urls = registry().files(for: clip, kind: .text, store: store)

        XCTAssertTrue(urls.isEmpty)
        XCTAssertEqual(try Data(contentsOf: clipDirectory), regularFileBytes)
    }

    func testExistingEntryThenSymlinkClipDirectoryIsRefusedWithoutTouchingTarget() throws {
        let store = makeStore()
        let clip = ingestText("entry then clip symlink", into: store)
        let exports = registry()
        XCTAssertFalse(exports.files(for: clip, kind: .text, store: store).isEmpty)
        let clipDirectory = clipDirectory(for: clip)
        try FileManager.default.removeItem(at: clipDirectory)
        let (target, snapshot) = try makeEmptySymlinkTarget(named: "entry-clip-symlink-target")
        try FileManager.default.createSymbolicLink(at: clipDirectory, withDestinationURL: target)

        let urls = exports.files(for: clip, kind: .text, store: store)

        XCTAssertTrue(urls.isEmpty)
        try assertDirectory(target, remains: snapshot)
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: clipDirectory.path), target.path)
    }

    func testRegularFileExportRootIsRefusedWithoutChangingItsBytes() throws {
        let store = makeStore()
        let clip = ingestText("regular file export root", into: store)
        let regularFileBytes = Data("export root path is a regular file".utf8)
        try regularFileBytes.write(to: exportRoot)

        let urls = registry().files(for: clip, kind: .text, store: store)

        XCTAssertTrue(urls.isEmpty)
        XCTAssertEqual(try Data(contentsOf: exportRoot), regularFileBytes)
    }
}
