import XCTest
import AppKit
import Carbon
@testable import ShakeBoard

@MainActor
final class ReviewFixExportTests: XCTestCase {
    private var tempRoot: URL!
    private var dataRoot: URL!
    private var exportRoot: URL!
    private var now = Date(timeIntervalSince1970: 0)
    private let processID: pid_t = 6262

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardReviewFixTests-\(UUID().uuidString)", isDirectory: true)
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
        store.ingest(CapturedClipboard(snapshot: snapshot, sourceBundleID: nil,
                                       sourceAppName: nil, capturedAt: now)) { clip, _ in
            result = clip
            completed.fulfill()
        }
        wait(for: [completed], timeout: 5)
        store.flush()
        return result!
    }

    private func registry(root: URL? = nil) -> StripExportRegistry {
        StripExportRegistry(root: root ?? exportRoot, processID: processID,
                            clock: { [unowned self] in self.now },
                            fileManager: .default, isAlive: { _ in false },
                            scheduler: { _, work in work() }, liveWindow: 120)
    }

    private func permissions(of url: URL) throws -> Int {
        let value = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber
        return try XCTUnwrap(value).intValue
    }

    private func makeProtectedTarget(named name: String) throws -> URL {
        let target = tempRoot.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o750])
        try FileManager.default.setAttributes([.posixPermissions: 0o750], ofItemAtPath: target.path)
        return target
    }

    func testExportRejectsSymlinkedClipDirectoryWithoutTouchingTarget() throws {
        let store = makeStore()
        let clip = ingestText("private text", into: store)
        let exports = registry()
        _ = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        let clipDirectory = exportRoot.appendingPathComponent(clip.id.uuidString, isDirectory: true)
        try FileManager.default.removeItem(at: clipDirectory)
        let target = try makeProtectedTarget(named: "clip-target")
        let originalMode = try permissions(of: target)
        try FileManager.default.createSymbolicLink(at: clipDirectory, withDestinationURL: target)

        let urls = exports.files(for: clip, kind: .text, store: store)

        XCTAssertTrue(urls.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        XCTAssertEqual(try permissions(of: target), originalMode)
        XCTAssertFalse(try FileManager.default.destinationOfSymbolicLink(atPath: clipDirectory.path).isEmpty)
    }

    func testExportRejectsSymlinkedRootWithoutTouchingTarget() throws {
        let store = makeStore()
        let clip = ingestText("private text", into: store)
        let target = try makeProtectedTarget(named: "root-target")
        let originalMode = try permissions(of: target)
        try FileManager.default.createSymbolicLink(at: exportRoot, withDestinationURL: target)

        let urls = registry().files(for: clip, kind: .text, store: store)

        XCTAssertTrue(urls.isEmpty)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
        XCTAssertEqual(try permissions(of: target), originalMode)
        XCTAssertFalse(try FileManager.default.destinationOfSymbolicLink(atPath: exportRoot.path).isEmpty)
    }

    func testExportRejectsRegularFileAtClipDirectory() throws {
        let store = makeStore()
        let clip = ingestText("private text", into: store)
        try FileManager.default.createDirectory(at: exportRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let clipPath = exportRoot.appendingPathComponent(clip.id.uuidString)
        try Data("keep".utf8).write(to: clipPath)

        let urls = registry().files(for: clip, kind: .text, store: store)

        XCTAssertTrue(urls.isEmpty)
        XCTAssertEqual(try Data(contentsOf: clipPath), Data("keep".utf8))
    }

    func testExportStillMaterializesInVerifiedDirectories() throws {
        let store = makeStore()
        let clip = ingestText("normal export", into: store)

        let url = try XCTUnwrap(registry().files(for: clip, kind: .text, store: store).first)

        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "normal export")
    }

    func testReleaseDoesNotRemoveThroughSymlinkedClipDirectory() throws {
        let store = makeStore()
        let clip = ingestText("release export", into: store)
        let exports = registry()
        _ = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        let clipDirectory = exportRoot.appendingPathComponent(clip.id.uuidString, isDirectory: true)
        try FileManager.default.removeItem(at: clipDirectory)
        let target = try makeProtectedTarget(named: "release-target")
        let targetFile = target.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: targetFile)
        let originalMode = try permissions(of: target)
        try FileManager.default.createSymbolicLink(at: clipDirectory, withDestinationURL: target)
        now = Date(timeIntervalSince1970: 200)

        exports.release(clipsGone: [clip.id])

        XCTAssertEqual(try String(contentsOf: targetFile, encoding: .utf8), "keep")
        XCTAssertEqual(try permissions(of: target), originalMode)
    }

    func testClearDoesNotRemoveThroughSymlinkedClipDirectory() throws {
        let store = makeStore()
        let clip = ingestText("clear export", into: store)
        let exports = registry()
        _ = try XCTUnwrap(exports.files(for: clip, kind: .text, store: store).first)
        let clipDirectory = exportRoot.appendingPathComponent(clip.id.uuidString, isDirectory: true)
        try FileManager.default.removeItem(at: clipDirectory)
        let target = try makeProtectedTarget(named: "clear-target")
        let targetFile = target.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: targetFile)
        let originalMode = try permissions(of: target)
        try FileManager.default.createSymbolicLink(at: clipDirectory, withDestinationURL: target)

        exports.clear()

        XCTAssertEqual(try String(contentsOf: targetFile, encoding: .utf8), "keep")
        XCTAssertEqual(try permissions(of: target), originalMode)
    }
}

final class ReviewFixImageCopyPlanTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 100)

    func testImageCopyPlanHiddenPreferenceOffDoesNothing() {
        XCTAssertEqual(AppDelegate.imageCopyPlan(showOnImageCopy: false, lastReveal: .distantPast,
                                                 now: now, stripShown: false, summoned: false), .none)
    }

    func testImageCopyPlanHiddenPreferenceOnOutsideThrottleOpensStrip() {
        XCTAssertEqual(AppDelegate.imageCopyPlan(showOnImageCopy: true, lastReveal: now.addingTimeInterval(-3),
                                                 now: now, stripShown: false, summoned: false), .openStrip)
    }

    func testImageCopyPlanHiddenPreferenceOnInsideThrottleDoesNothing() {
        XCTAssertEqual(AppDelegate.imageCopyPlan(showOnImageCopy: true, lastReveal: now.addingTimeInterval(-1),
                                                 now: now, stripShown: false, summoned: false), .none)
    }

    func testImageCopyPlanShownUnsummonedAlwaysPlacesInOpenStrip() {
        for showOnImageCopy in [false, true] {
            for elapsed in [1.0, 3.0] {
                XCTAssertEqual(
                    AppDelegate.imageCopyPlan(showOnImageCopy: showOnImageCopy,
                                              lastReveal: now.addingTimeInterval(-elapsed), now: now,
                                              stripShown: true, summoned: false),
                    .placeInOpenStrip,
                    "showOnImageCopy=\(showOnImageCopy), elapsed=\(elapsed)"
                )
            }
        }
    }

    func testImageCopyPlanSummonedDoesNothing() {
        for showOnImageCopy in [false, true] {
            XCTAssertEqual(
                AppDelegate.imageCopyPlan(showOnImageCopy: showOnImageCopy, lastReveal: .distantPast,
                                          now: now, stripShown: true, summoned: true),
                .none,
                "showOnImageCopy=\(showOnImageCopy)"
            )
        }
    }
}

@MainActor
final class ReviewFixShortcutResumeTests: XCTestCase {
    private var defaults: UserDefaults!
    private var suite: String!
    private var model: SettingsModel!
    private let stripCombo = HotKeyCombo(keyCode: UInt32(kVK_ANSI_E), modifiers: UInt32(controlKey | optionKey))
    private let stackCombo = HotKeyCombo(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(controlKey | optionKey))

    override func setUp() {
        super.setUp()
        suite = "shakeboard.tests.review-shortcut-resume.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        model = SettingsModel(defaults: defaults)
        model.actions.stripShortcut = { [stripCombo] in stripCombo }
        model.actions.stackShortcut = { [stackCombo] in stackCombo }
    }

    override func tearDown() {
        model = nil
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    func testStoppingStackRecordingReportsStripRegistrationFailure() {
        model.actions.stripShortcutFailed = { true }
        model.startRecording(.stack)

        model.stopRecording()

        XCTAssertEqual(model.recorderMessage,
                       "\(stripCombo.displayName) is taken by another app -- pick another.")
    }

    func testStoppingStripRecordingReportsStackRegistrationFailure() {
        model.actions.stackShortcutFailed = { true }
        model.startRecording(.strip)

        model.stopRecording()

        XCTAssertEqual(model.recorderMessage,
                       "\(stackCombo.displayName) is taken by another app -- pick another.")
    }

    func testStoppingRecordingWithNoRegistrationFailureClearsMessage() {
        model.startRecording(.stack)

        model.stopRecording()

        XCTAssertNil(model.recorderMessage)
    }

    func testStripRegistrationFailureWinsWhenBothShortcutsFail() {
        model.actions.stripShortcutFailed = { true }
        model.actions.stackShortcutFailed = { true }
        model.startRecording(.stack)

        model.stopRecording()

        XCTAssertEqual(model.recorderMessage,
                       "\(stripCombo.displayName) is taken by another app -- pick another.")
    }

    func testCommandWAndEscapeUseTheSameResumeFailureCheck() {
        model.actions.stripShortcutFailed = { true }

        model.startRecording(.stack)
        XCTAssertFalse(model.handleRecorderKey(keyCode: UInt16(kVK_ANSI_W), flags: [.command]))
        XCTAssertEqual(model.recorderMessage,
                       "\(stripCombo.displayName) is taken by another app -- pick another.")

        model.startRecording(.stack)
        XCTAssertTrue(model.handleRecorderKey(keyCode: UInt16(kVK_Escape), flags: []))
        XCTAssertEqual(model.recorderMessage,
                       "\(stripCombo.displayName) is taken by another app -- pick another.")
    }
}
