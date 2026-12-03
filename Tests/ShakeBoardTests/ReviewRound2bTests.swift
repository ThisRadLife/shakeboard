import XCTest
import Darwin
@testable import ShakeBoard

final class ReviewRound2bSourceGuardTests: XCTestCase {
    private func functionBody(in source: String, signature: String) throws -> [String] {
        let lines = source.components(separatedBy: .newlines)
        let start = try XCTUnwrap(lines.firstIndex { $0.hasPrefix(signature) })
        let end = try XCTUnwrap(lines.indices.dropFirst(start + 1).first { index in
            let line = lines[index]
            guard line.hasPrefix("    "), !line.hasPrefix("        ") else { return false }
            let declaration = line.dropFirst(4)
            return declaration.hasPrefix("//")
                || declaration.hasPrefix("private ")
                || declaration.hasPrefix("var ")
                || declaration.hasPrefix("func ")
                || declaration.hasPrefix("nonisolated ")
                || declaration.hasPrefix("static ")
                || declaration.hasPrefix("@")
        })
        return Array(lines[start..<end])
    }

    private func perchAppSource() throws -> String {
        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let sourceURL = repository.appendingPathComponent("Sources/ShakeBoard/PerchApp.swift")
        return try String(contentsOf: sourceURL, encoding: .utf8)
    }

    func testDidCaptureRoutesThroughImageCaptureActionAndNeverReveals() throws {
        let bodyLines = try functionBody(
            in: perchAppSource(),
            signature: "    private func didCapture("
        )
        let body = bodyLines.joined(separator: "\n")

        XCTAssertTrue(body.contains("imageCaptureAction("))
        XCTAssertFalse(body.contains("reveal("))
        XCTAssertFalse(body.contains("goHome("))
        XCTAssertFalse(body.contains("showPanel("))
        XCTAssertEqual(body.components(separatedBy: "ingestOwnedImage(").count - 1, 1)

        let ingestCase = try XCTUnwrap(bodyLines.firstIndex {
            $0.trimmingCharacters(in: .whitespaces) == "case .ingestToShelf:"
        })
        let nextCase = bodyLines.indices.dropFirst(ingestCase + 1).first {
            bodyLines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("case ")
        } ?? bodyLines.endIndex
        let ingestCaseBody = bodyLines[ingestCase..<nextCase].joined(separator: "\n")
        XCTAssertTrue(ingestCaseBody.contains("ingestOwnedImage("))
    }

    func testHidePanelDismissesTransientPrompts() throws {
        let body = try functionBody(
            in: perchAppSource(),
            signature: "    private func hidePanel("
        ).joined(separator: "\n")

        XCTAssertTrue(body.contains("dismissTransientPrompts()"))
    }

    func testSummonStripDismissesTransientPrompts() throws {
        let body = try functionBody(
            in: perchAppSource(),
            signature: "    func summonStrip("
        ).joined(separator: "\n")

        XCTAssertTrue(body.contains("dismissTransientPrompts()"))
    }

    func testRevealDismissesTransientPromptsWhenOpeningAHiddenStrip() throws {
        let bodyLines = try functionBody(
            in: perchAppSource(),
            signature: "    private func reveal("
        )
        let body = bodyLines.joined(separator: "\n")
        let dismissLine = try XCTUnwrap(bodyLines.first {
            $0.contains("dismissTransientPrompts()")
        })

        XCTAssertTrue(body.contains("dismissTransientPrompts()"))
        XCTAssertTrue(dismissLine.contains("if !shelfShown"))
    }
}

@MainActor
final class ReviewRound2bExportTests: XCTestCase {
    private var tempRoot: URL!
    private var dataRoot: URL!
    private var exportRoot: URL!
    private var now = Date(timeIntervalSince1970: 0)
    private let processID: pid_t = 7272

    override func setUpWithError() throws {
        now = Date(timeIntervalSince1970: 0)
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardReviewRound2b-\(UUID().uuidString)", isDirectory: true)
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

    private func registry() -> StripExportRegistry {
        StripExportRegistry(
            root: exportRoot,
            processID: processID,
            clock: { [unowned self] in self.now },
            fileManager: .default,
            isAlive: { _ in false },
            scheduler: { _, work in work() },
            liveWindow: 120
        )
    }

    private func permissions(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try XCTUnwrap(attributes[.posixPermissions] as? NSNumber).intValue
    }

    private func assertSecureRecreation(_ recreated: [URL], original: [URL], clip: Clip,
                                        bytes: Data, file: StaticString = #filePath,
                                        line: UInt = #line) throws {
        let url = try XCTUnwrap(recreated.first, file: file, line: line)
        let originalURL = try XCTUnwrap(original.first, file: file, line: line)
        let clipDirectory = exportRoot.appendingPathComponent(clip.id.uuidString, isDirectory: true)
            .standardizedFileURL
        let containingDirectory = url.deletingLastPathComponent().standardizedFileURL

        XCTAssertTrue(FileManager.default.fileExists(atPath: url.path), file: file, line: line)
        XCTAssertEqual(url.lastPathComponent, originalURL.lastPathComponent, file: file, line: line)
        XCTAssertEqual(try Data(contentsOf: url), bytes, file: file, line: line)
        XCTAssertEqual(try permissions(of: url), 0o600, file: file, line: line)
        XCTAssertEqual(try permissions(of: exportRoot), 0o700, file: file, line: line)
        XCTAssertEqual(try permissions(of: clipDirectory), 0o700, file: file, line: line)
        XCTAssertTrue(
            containingDirectory == clipDirectory
                || containingDirectory.deletingLastPathComponent() == clipDirectory,
            "export must stay inside root/<clip-id>",
            file: file,
            line: line
        )
        XCTAssertEqual(try permissions(of: containingDirectory), 0o700, file: file, line: line)
    }

    func testDeletedClipDirectoryIsRecreatedWithSecureOriginalExport() throws {
        let text = "deleted clip directory"
        let store = makeStore()
        let clip = ingestText(text, into: store)
        let exports = registry()
        let original = exports.files(for: clip, kind: .text, store: store)
        let clipDirectory = exportRoot.appendingPathComponent(clip.id.uuidString, isDirectory: true)
        try FileManager.default.removeItem(at: clipDirectory)

        let recreated = exports.files(for: clip, kind: .text, store: store)

        try assertSecureRecreation(recreated, original: original, clip: clip, bytes: Data(text.utf8))
    }

    func testDeletedExportRootIsRecreatedWithSecureOriginalExport() throws {
        let text = "deleted export root"
        let store = makeStore()
        let clip = ingestText(text, into: store)
        let exports = registry()
        let original = exports.files(for: clip, kind: .text, store: store)
        try FileManager.default.removeItem(at: exportRoot)

        let recreated = exports.files(for: clip, kind: .text, store: store)

        try assertSecureRecreation(recreated, original: original, clip: clip, bytes: Data(text.utf8))
    }

    func testSymlinkReplacingDeletedClipDirectoryIsRejectedWithoutTouchingTarget() throws {
        let store = makeStore()
        let clip = ingestText("symlink guard", into: store)
        let exports = registry()
        _ = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        let clipDirectory = exportRoot.appendingPathComponent(clip.id.uuidString, isDirectory: true)
        try FileManager.default.removeItem(at: clipDirectory)
        let target = tempRoot.appendingPathComponent("symlink-target", isDirectory: true)
        try FileManager.default.createDirectory(
            at: target,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o750]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: target.path)
        let sentinel = target.appendingPathComponent("keep.txt")
        let sentinelBytes = Data("keep".utf8)
        try sentinelBytes.write(to: sentinel)
        let targetMode = try permissions(of: target)
        try FileManager.default.createSymbolicLink(at: clipDirectory, withDestinationURL: target)

        let urls = exports.files(for: clip, kind: .text, store: store)

        XCTAssertTrue(urls.isEmpty)
        XCTAssertEqual(try Data(contentsOf: sentinel), sentinelBytes)
        XCTAssertEqual(try permissions(of: target), targetMode)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["keep.txt"])
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: clipDirectory.path), target.path)
    }

    func testFurtherDragReusesExportRecreatedAfterClipDirectoryDeletion() throws {
        let store = makeStore()
        let clip = ingestText("reuse recreated export", into: store)
        let exports = registry()
        _ = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        let clipDirectory = exportRoot.appendingPathComponent(clip.id.uuidString, isDirectory: true)
        try FileManager.default.removeItem(at: clipDirectory)
        let recreated = exports.files(for: clip, kind: .text, store: store)

        let reused = exports.files(for: clip, kind: .text, store: store)

        XCTAssertFalse(recreated.isEmpty)
        XCTAssertEqual(reused, recreated)
        XCTAssertTrue(reused.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    func testReplacementPreservingSizeBytesAndExactMtimeStillCountsAsEditedByInode() throws {
        let text = "inode-only replacement"
        let originalBytes = Data(text.utf8)
        let store = makeStore()
        let clip = ingestText(text, into: store)
        let exports = registry()
        let originalURL = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)

        var originalStat = stat()
        XCTAssertEqual(lstat(originalURL.path, &originalStat), 0)
        let originalSize = originalStat.st_size
        let originalMtime = originalStat.st_mtimespec
        let originalInode = originalStat.st_ino

        let replacementURL = originalURL.deletingLastPathComponent()
            .appendingPathComponent("replacement-\(UUID().uuidString).tmp")
        try originalBytes.write(to: replacementURL)
        let times = [originalMtime, originalMtime]
        let timestampResult = replacementURL.path.withCString { path in
            times.withUnsafeBufferPointer { buffer in
                utimensat(AT_FDCWD, path, buffer.baseAddress, 0)
            }
        }
        XCTAssertEqual(timestampResult, 0)

        var replacementStat = stat()
        XCTAssertEqual(lstat(replacementURL.path, &replacementStat), 0)
        guard replacementStat.st_mtimespec.tv_sec == originalMtime.tv_sec,
              replacementStat.st_mtimespec.tv_nsec == originalMtime.tv_nsec else {
            throw XCTSkip(
                "Filesystem rounded the replacement mtime; exact inode-only replacement cannot be tested"
            )
        }
        XCTAssertEqual(replacementStat.st_mtimespec.tv_sec, originalMtime.tv_sec)
        XCTAssertEqual(replacementStat.st_mtimespec.tv_nsec, originalMtime.tv_nsec)

        let renameResult = replacementURL.path.withCString { source in
            originalURL.path.withCString { destination in
                Darwin.rename(source, destination)
            }
        }
        XCTAssertEqual(renameResult, 0)

        var replacedStat = stat()
        XCTAssertEqual(lstat(originalURL.path, &replacedStat), 0)
        XCTAssertNotEqual(replacedStat.st_ino, originalInode)
        XCTAssertEqual(replacedStat.st_size, originalSize)
        XCTAssertEqual(replacedStat.st_mtimespec.tv_sec, originalMtime.tv_sec)
        XCTAssertEqual(replacedStat.st_mtimespec.tv_nsec, originalMtime.tv_nsec)

        let freshURL = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        let clipDirectory = exportRoot.appendingPathComponent(clip.id.uuidString, isDirectory: true)
            .standardizedFileURL
        let freshDirectory = freshURL.deletingLastPathComponent().standardizedFileURL

        XCTAssertNotEqual(freshURL, originalURL)
        XCTAssertEqual(freshURL.lastPathComponent, originalURL.lastPathComponent)
        XCTAssertEqual(try Data(contentsOf: freshURL), originalBytes)
        XCTAssertNotEqual(freshDirectory, originalURL.deletingLastPathComponent().standardizedFileURL)
        XCTAssertEqual(freshDirectory.deletingLastPathComponent(), clipDirectory)
        XCTAssertTrue(FileManager.default.fileExists(atPath: originalURL.path))
        var retainedReplacementStat = stat()
        XCTAssertEqual(lstat(originalURL.path, &retainedReplacementStat), 0)
        XCTAssertEqual(retainedReplacementStat.st_ino, replacedStat.st_ino)
        var freshStat = stat()
        XCTAssertEqual(lstat(freshURL.path, &freshStat), 0)
        XCTAssertNotEqual(freshStat.st_ino, retainedReplacementStat.st_ino)
    }
}
