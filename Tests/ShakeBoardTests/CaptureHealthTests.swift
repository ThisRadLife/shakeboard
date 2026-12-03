import XCTest
import UniformTypeIdentifiers
@testable import ShakeBoard

@MainActor
final class CaptureHealthTests: XCTestCase {
    private func warnings(_ health: CaptureHealth, at seconds: TimeInterval,
                          access: PasteboardAccessStatus = .alwaysAllow,
                          enabled: Bool = true) -> [CaptureHealth.Warning] {
        health.warnings(at: Date(timeIntervalSince1970: seconds), accessStatus: access, isEnabled: enabled)
    }

    func testM4_stateMachineSecureInputBoundaryResetNeutralAndClockRegression() {
        var h = CaptureHealth()
        h.record(.secureInputBlocked, at: Date(timeIntervalSince1970: 100))
        XCTAssertFalse(warnings(h, at: 200).contains(.secureInput))
        h.record(.secureInputBlocked, at: Date(timeIntervalSince1970: 160))
        XCTAssertFalse(warnings(h, at: 160).contains(.secureInput), "exactly 60 seconds is not enough")
        h.record(.captured, at: Date(timeIntervalSince1970: 161))
        h.record(.secureInputBlocked, at: Date(timeIntervalSince1970: 200))
        h.record(.neutralRead, at: Date(timeIntervalSince1970: 230))
        h.record(.secureInputBlocked, at: Date(timeIntervalSince1970: 260.001))
        XCTAssertTrue(warnings(h, at: 260.001).contains(.secureInput))
        XCTAssertTrue(warnings(h, at: 199).contains(.secureInput), "a regressed clock does not corrupt established state")
        h.record(.captured, at: Date(timeIntervalSince1970: 261))
        XCTAssertFalse(warnings(h, at: 261).contains(.secureInput))
    }

    func testM4_stateMachineUnstableIsThreeConsecutiveAndAnyProcessedCopyResets() {
        var h = CaptureHealth()
        h.record(.unstableRead, at: Date(timeIntervalSince1970: 1))
        h.record(.unstableRead, at: Date(timeIntervalSince1970: 2))
        XCTAssertFalse(warnings(h, at: 2).contains(.unstableReads))
        h.record(.neutralRead, at: Date(timeIntervalSince1970: 3))
        h.record(.unstableRead, at: Date(timeIntervalSince1970: 4))
        h.record(.unstableRead, at: Date(timeIntervalSince1970: 5))
        h.record(.unstableRead, at: Date(timeIntervalSince1970: 6))
        XCTAssertTrue(warnings(h, at: 6).contains(.unstableReads))
        h.record(.captured, at: Date(timeIntervalSince1970: 7))
        XCTAssertFalse(warnings(h, at: 7).contains(.unstableReads))
    }

    func testM4_stateMachineOversizeWarnsImmediatelyAndCapturedClearsEveryEventWarning() {
        var h = CaptureHealth()
        h.record(.oversizeImageDropped, at: Date(timeIntervalSince1970: 1))
        XCTAssertEqual(warnings(h, at: 1), [.oversizeImage])
        h.setEnabled(false)
        XCTAssertTrue(warnings(h, at: 1, enabled: false).isEmpty)
        h.setEnabled(true)
        XCTAssertTrue(warnings(h, at: 1, enabled: true).isEmpty)
        h.record(.oversizeImageDropped, at: Date(timeIntervalSince1970: 1.5))
        h.record(.captured, at: Date(timeIntervalSince1970: 2))
        XCTAssertTrue(warnings(h, at: 2).isEmpty)
    }

    func testM4_pasteboardDeniedIsCurrentAccessOnlyAndWarningReadsAreIdempotent() {
        let h = CaptureHealth()
        let cases: [(PasteboardAccessStatus, Bool)] = [
            (.notRequested, false), (.ask, false), (.alwaysAllow, false),
            (.alwaysDeny, true), (.checkInSystemSettings, false),
        ]
        for (status, denied) in cases {
            XCTAssertEqual(warnings(h, at: 1, access: status).contains(.pasteboardDenied), denied)
            XCTAssertEqual(warnings(h, at: 1, access: status).contains(.pasteboardDenied), denied)
        }
        XCTAssertFalse(warnings(h, at: 1, access: .alwaysDeny, enabled: false).contains(.pasteboardDenied))
    }

    func testM4_monitorSecureInputCountsOnlyEligibleCopies() {
        let pb = FakePasteboard()
        var now = Date(timeIntervalSince1970: 100)
        var secure = true
        let m = ClipboardMonitor(pasteboard: pb, secureInput: { secure },
                                 frontmost: { ("com.example.front", "Front") }, clock: { now })

        pb.set([[textRep("first")]])
        m.tick()
        XCTAssertFalse(m.captureWarnings().contains(.secureInput))

        now.addTimeInterval(61)
        pb.set([[textRep("secret marker")]], extra: ["org.nspasteboard.ConcealedType"])
        m.tick()
        pb.set([[textRep("ignored")]])
        m.noteDeactivated(bundleID: "com.1password.1password")
        m.tick()
        _ = pb.write([[textRep("shakeboard write")]])
        m.tick()
        pb.set([[RawRep(type: "com.example.not-allowed", data: Data([1]))]])
        m.tick()
        pb.set([])
        m.tick()
        XCTAssertFalse(m.captureWarnings().contains(.secureInput))

        pb.set([[textRep("second eligible")]])
        m.tick()
        XCTAssertTrue(m.captureWarnings().contains(.secureInput))
        secure = false
        pb.set([[textRep("good")]])
        m.tick()
        XCTAssertFalse(m.captureWarnings().contains(.secureInput))
    }

    func testM4_monitorUnstableOversizeDeniedAndPauseIntegration() {
        let pb = FakePasteboard()
        let limits = ClipReadLimits(defaultRepBytes: 4, imageRepBytes: 8, maxSnapshotBytes: 16)
        let m = ClipboardMonitor(pasteboard: pb, secureInput: { false }, frontmost: { (nil, nil) },
                                 readLimits: limits)

        for i in 0..<3 {
            pb.set([[textRep("unstable \(i)")]])
            pb.bumpEveryRead = true
            m.tick()
        }
        pb.bumpEveryRead = false
        XCTAssertTrue(m.captureWarnings().contains(.unstableReads))

        pb.set([[textRep("fit")]])
        pb.bumpOnRead = true
        m.tick()
        m.tick()
        XCTAssertFalse(m.captureWarnings().contains(.unstableReads))

        pb.set([[RawRep(type: ClipTypes.plainText, data: Data(repeating: 1, count: 5))]])
        m.tick()
        XCTAssertFalse(m.captureWarnings().contains(.oversizeImage), "oversized text is not an image warning")
        pb.set([[RawRep(type: ClipTypes.tiff, data: Data(repeating: 1, count: 9))]])
        m.tick()
        XCTAssertTrue(m.captureWarnings().contains(.oversizeImage))
        pb.set([[textRep("good")]])
        m.tick()
        XCTAssertFalse(m.captureWarnings().contains(.oversizeImage))

        pb.accessStatus = .alwaysDeny
        XCTAssertTrue(m.captureWarnings().contains(.pasteboardDenied))
        pb.accessStatus = .alwaysAllow
        XCTAssertFalse(m.captureWarnings().contains(.pasteboardDenied))
        m.isEnabled = false
        XCTAssertTrue(m.captureWarnings().isEmpty)
        m.isEnabled = true
        XCTAssertTrue(m.captureWarnings().isEmpty, "pausing resets event history")
    }

    func testM4_ingestRejectReportsPixelCapOnlyAndNormalCaptureDoesNotReject() {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("ShakeBoardReject-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = ClipStore(baseDir: base)
        store.load()
        let oldCap = ClipLimits.maxImagePixels
        defer { ClipLimits.maxImagePixels = oldCap }
        ClipLimits.maxImagePixels = 1

        let image = RawRep(type: ClipTypes.png, data: imageData(2, 2, type: .png))
        let rejected = expectation(description: "rejected")
        var reasons: [ClipStore.IngestRejectReason] = []
        store.ingest(CapturedClipboard(snapshot: RawSnapshot(changeCount: 1, allTypes: [ClipTypes.png], items: [[image]]),
                                       sourceBundleID: nil, sourceAppName: nil, capturedAt: Date()),
                     onReject: {
                         XCTAssertTrue(Thread.isMainThread)
                         reasons.append($0)
                     }) { clip, _ in
            XCTAssertNil(clip)
            XCTAssertEqual(reasons, [.imageTooLarge], "onReject runs before completion")
            rejected.fulfill()
        }
        wait(for: [rejected], timeout: 5)
        XCTAssertEqual(reasons, [.imageTooLarge])

        ClipLimits.maxImagePixels = oldCap
        let accepted = expectation(description: "accepted")
        reasons = []
        store.ingest(CapturedClipboard(snapshot: RawSnapshot(changeCount: 2, allTypes: [ClipTypes.plainText],
                                                              items: [[textRep("normal")]]),
                                       sourceBundleID: nil, sourceAppName: nil, capturedAt: Date()),
                     onReject: { reasons.append($0) }) { clip, _ in
            XCTAssertNotNil(clip)
            accepted.fulfill()
        }
        wait(for: [accepted], timeout: 5)
        XCTAssertTrue(reasons.isEmpty)
    }

    func testM3M4_ingestRejectClassifiesDroppedOversizeImageBesideEmptyText() {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardDroppedImageReject-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = ClipStore(baseDir: base)
        store.load()
        let snapshot = RawSnapshot(
            changeCount: 1,
            allTypes: [ClipTypes.plainText, ClipTypes.tiff],
            items: [[RawRep(type: ClipTypes.plainText, data: Data())]],
            droppedForSize: [ClipTypes.tiff]
        )
        let completed = expectation(description: "empty retained rep rejected")
        var reasons: [ClipStore.IngestRejectReason] = []

        store.ingest(CapturedClipboard(snapshot: snapshot, sourceBundleID: nil,
                                       sourceAppName: nil, capturedAt: Date()),
                     onReject: { reasons.append($0) }) { clip, _ in
            XCTAssertNil(clip)
            XCTAssertEqual(reasons, [.imageTooLarge])
            completed.fulfill()
        }

        wait(for: [completed], timeout: 5)
    }

    func testM3M4_monitorKeepsOversizeWarningAfterRejectedEmptyTextButNotValidText() {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardDroppedImageMonitor-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: base) }
        let store = ClipStore(baseDir: base)
        store.load()
        let pb = FakePasteboard()
        let limits = ClipReadLimits(defaultRepBytes: 8, imageRepBytes: 8, maxSnapshotBytes: 16)
        let monitor = ClipboardMonitor(pasteboard: pb, secureInput: { false },
                                       frontmost: { (nil, nil) }, readLimits: limits)

        let rejected = expectation(description: "empty text rejected")
        monitor.onCapture = { captured in
            store.ingest(captured, onReject: { monitor.noteIngestRejected($0) }) { clip, _ in
                XCTAssertNil(clip)
                rejected.fulfill()
            }
        }
        pb.set([[
            RawRep(type: ClipTypes.plainText, data: Data()),
            RawRep(type: ClipTypes.tiff, data: Data(repeating: 1, count: 9))
        ]])
        monitor.tick()
        wait(for: [rejected], timeout: 5)
        XCTAssertTrue(monitor.captureWarnings().contains(.oversizeImage),
                      "the ingest rejection must restore the warning cleared by the provisional capture")

        let accepted = expectation(description: "valid text accepted")
        monitor.onCapture = { captured in
            store.ingest(captured, onReject: { monitor.noteIngestRejected($0) }) { clip, _ in
                XCTAssertEqual(clip?.kind, .text)
                accepted.fulfill()
            }
        }
        pb.set([[
            textRep("valid"),
            RawRep(type: ClipTypes.tiff, data: Data(repeating: 1, count: 9))
        ]])
        monitor.tick()
        wait(for: [accepted], timeout: 5)
        XCTAssertFalse(monitor.captureWarnings().contains(.oversizeImage),
                       "a valid non-image clip must not warn merely because an image rep was dropped")
    }
}
