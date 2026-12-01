import XCTest
@testable import ShakeBoard

@MainActor
final class HiddenAttributionTests: XCTestCase {
    private var tmp: URL!
    private var defaults: UserDefaults!
    private var suite: String!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ShakeBoardHiddenAttribution-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        suite = "shakeboard.tests.hidden-attribution.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suite)
        try? FileManager.default.removeItem(at: tmp)
    }

    private func monitor(_ pb: FakePasteboard, hidden: Set<String>) -> ClipboardMonitor {
        ClipboardMonitor(pasteboard: pb, secureInput: { false },
                         frontmost: { ("com.example.visible", "Visible") },
                         aiHiddenApps: { hidden })
    }

    private func ingest(_ cap: CapturedClipboard, into store: ClipStore) -> (Clip?, Bool) {
        let done = expectation(description: "ingest")
        var result: (Clip?, Bool) = (nil, false)
        store.ingest(cap) { clip, isNew in result = (clip, isNew); done.fulfill() }
        wait(for: [done], timeout: 5)
        store.flush()
        return result
    }

    func testM5_hiddenRecentlyActiveAppIsAttributedAcrossNormalAndUnstableReads() {
        let pb = FakePasteboard()
        let m = monitor(pb, hidden: ["com.example.hidden"])
        var captures: [CapturedClipboard] = []
        m.onCapture = { captures.append($0) }

        pb.set([[textRep("normal")]])
        m.noteDeactivated(bundleID: "com.example.hidden")
        m.tick()
        XCTAssertEqual(captures.first?.recentlyActiveBundleIDs, ["com.example.hidden"])
        XCTAssertEqual(captures.first?.hiddenFromAI, true)

        pb.set([[textRep("retry")]])
        m.noteDeactivated(bundleID: "com.example.hidden")
        pb.bumpOnRead = true
        m.tick()
        m.tick()
        XCTAssertEqual(captures.last?.recentlyActiveBundleIDs, ["com.example.hidden"])
        XCTAssertEqual(captures.last?.hiddenFromAI, true)

        let frontPB = FakePasteboard()
        let front = ClipboardMonitor(pasteboard: frontPB, secureInput: { false },
                                     frontmost: { ("com.example.hidden", "Hidden") },
                                     aiHiddenApps: { ["com.example.hidden"] })
        var frontCapture: CapturedClipboard?
        front.onCapture = { frontCapture = $0 }
        frontPB.set([[textRep("frontmost")]])
        front.tick()
        XCTAssertEqual(frontCapture?.hiddenFromAI, true)
    }

    func testM5_neverSaveAppStillSkipsAndVisibleAppsStayVisible() {
        let pb = FakePasteboard()
        let m = monitor(pb, hidden: ["com.example.ai-hidden"])
        var captures: [CapturedClipboard] = []
        m.onCapture = { captures.append($0) }
        pb.set([[textRep("password")]])
        m.noteDeactivated(bundleID: "com.1password.1password")
        m.tick()
        XCTAssertTrue(captures.isEmpty)
        XCTAssertEqual(m.lastSkip, .ignoredApp)

        pb.set([[textRep("ordinary")]])
        m.noteDeactivated(bundleID: "com.example.ordinary")
        m.tick()
        XCTAssertEqual(captures.count, 1)
        XCTAssertEqual(captures[0].recentlyActiveBundleIDs, ["com.example.ordinary"])
        XCTAssertFalse(captures[0].hiddenFromAI)
    }

    func testM5_newAndDedupedClipsAreHiddenBeforeCompletion() {
        let hidden = AIHiddenClips(defaults: defaults)
        let store = ClipStore(baseDir: tmp, hideFromAI: { hidden.hide($0) })
        store.load()
        let visible = CapturedClipboard(snapshot: RawSnapshot(changeCount: 1, allTypes: [ClipTypes.plainText],
                                                               items: [[textRep("same")]]),
                                        sourceBundleID: "com.example.visible", sourceAppName: "Visible",
                                        capturedAt: Date())
        let first = ingest(visible, into: store).0!
        XCTAssertFalse(hidden.isHidden(first.id))

        let hiddenCapture = CapturedClipboard(snapshot: RawSnapshot(changeCount: 2, allTypes: [ClipTypes.plainText],
                                                                     items: [[textRep("same")]]),
                                              sourceBundleID: "com.example.visible", sourceAppName: "Visible",
                                              capturedAt: Date().addingTimeInterval(1),
                                              recentlyActiveBundleIDs: ["com.example.hidden"], hiddenFromAI: true)
        let done = expectation(description: "hidden before completion")
        store.ingest(hiddenCapture) { clip, isNew in
            XCTAssertFalse(isNew)
            XCTAssertEqual(clip?.id, first.id)
            XCTAssertTrue(hidden.isHidden(first.id), "the dedupe target is marked before completion")
            let byID = Dictionary(store.clips.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            XCTAssertTrue(AIVisibility.isHidden(first, byID: byID, hiddenApps: [], hiddenClips: hidden.ids))
            done.fulfill()
        }
        wait(for: [done], timeout: 5)

        let another = CapturedClipboard(snapshot: RawSnapshot(changeCount: 3, allTypes: [ClipTypes.plainText],
                                                               items: [[textRep("new hidden")]]),
                                        sourceBundleID: "com.example.visible", sourceAppName: "Visible",
                                        capturedAt: Date().addingTimeInterval(2), hiddenFromAI: true)
        let secondDone = expectation(description: "new hidden before completion")
        store.ingest(another) { clip, isNew in
            XCTAssertTrue(isNew)
            XCTAssertTrue(clip.map { hidden.isHidden($0.id) } ?? false)
            secondDone.fulfill()
        }
        wait(for: [secondDone], timeout: 5)
    }

    func testM5_pendingWriterCaptureKeepsHiddenAttributionAndMarkSeenClearsOnlyStaleState() {
        let pb = FakePasteboard()
        let m = monitor(pb, hidden: ["com.example.hidden"])
        var captures: [CapturedClipboard] = []
        m.onCapture = { captures.append($0) }
        let oldPB = ClipboardWriter.pasteboard
        let oldMonitor = ClipboardWriter.monitor
        ClipboardWriter.pasteboard = pb
        ClipboardWriter.monitor = m
        defer { ClipboardWriter.pasteboard = oldPB; ClipboardWriter.monitor = oldMonitor }

        pb.set([[textRep("pending")]])
        m.noteDeactivated(bundleID: "com.example.hidden")
        XCTAssertNotNil(ClipboardWriter.writeString("stack head"))
        XCTAssertEqual(captures.first?.recentlyActiveBundleIDs, ["com.example.hidden"])
        XCTAssertEqual(captures.first?.hiddenFromAI, true)

        m.noteDeactivated(bundleID: "com.example.hidden")
        m.markSeen()
        pb.set([[textRep("later visible")]])
        m.tick()
        XCTAssertEqual(captures.last?.recentlyActiveBundleIDs, [])
        XCTAssertEqual(captures.last?.hiddenFromAI, false)
    }

    func testM5_hiddenShelfPersistsPrunesAndFiltersNamesByID() {
        let a = ShelfItem(id: UUID(), url: URL(fileURLWithPath: "/tmp/hidden.png"), bookmark: Data(), ownedCopy: true)
        let b = ShelfItem(id: UUID(), url: URL(fileURLWithPath: "/tmp/visible.png"), bookmark: Data(), ownedCopy: true)
        let hidden = AIHiddenShelf(defaults: defaults)
        hidden.hide(a.id)
        XCTAssertEqual(AIHiddenShelf(defaults: defaults).ids, [a.id])
        XCTAssertEqual(AIHiddenShelf.visibleNames([a, b], hiddenIDs: hidden.ids), ["visible.png"])
        let snapshot = AISnapshot(records: [], hiddenCount: 0, shelfNames: ["visible.png"], redactContacts: true)
        let fields = Set(Mirror(reflecting: snapshot).children.compactMap(\.label))
        XCTAssertEqual(fields, Set(["records", "hiddenCount", "shelfNames", "redactContacts"]))
        XCTAssertFalse(fields.contains("shelfOCR"), "no AI tool has a shelf OCR field")
        hidden.prune(keeping: [b.id])
        XCTAssertTrue(AIHiddenShelf(defaults: defaults).ids.isEmpty)
    }

    func testA5_mayPruneRequiresAuthoritativeShelfAndKnownUnheldRecovery() {
        let problems: [(String, ShelfModel.LoadProblem?)] = [
            ("none", nil),
            ("unreadable", .unreadable),
            ("setAside", .setAside("shelf.json.corrupt")),
            ("cannotSetAside", .cannotSetAside),
        ]
        for (problemName, problem) in problems {
            for held in [false, true] {
                XCTAssertEqual(
                    AIHiddenShelf.mayPrune(shelfLoadProblem: problem, recoveryHeld: held),
                    problem == nil && !held,
                    "problem=\(problemName), held=\(held)"
                )
            }
            XCTAssertFalse(
                AIHiddenShelf.mayPrune(shelfLoadProblem: problem, recoveryHeld: nil),
                "an unknown hold state must fail closed for problem=\(problemName)"
            )
        }
    }

    func testA5_nonAuthoritativeSnapshotSkipsPruneWithoutWritingDefaults() {
        let a = UUID()
        let b = UUID()
        let stored = [b.uuidString, a.uuidString]
        let cases: [(String, ShelfModel.LoadProblem?, Bool?)] = [
            ("unreadable shelf", .unreadable, false),
            ("set-aside shelf", .setAside("shelf.json.corrupt"), false),
            ("shelf cannot be set aside", .cannotSetAside, false),
            ("recovery held", nil, true),
            ("recovery state unknown", nil, nil),
        ]

        for (name, problem, held) in cases {
            defaults.set(stored, forKey: "aiHiddenShelfItems")
            let hidden = AIHiddenShelf(defaults: defaults)
            if AIHiddenShelf.mayPrune(shelfLoadProblem: problem, recoveryHeld: held) {
                hidden.prune(keeping: [])
            }
            XCTAssertEqual(hidden.ids, [a, b], name)
            XCTAssertEqual(defaults.array(forKey: "aiHiddenShelfItems") as? [String], stored,
                           "\(name) must not write defaults")
        }
    }

    func testA5_authoritativeSnapshotPrunesAndWritesDefaults() {
        let a = UUID()
        let b = UUID()
        defaults.set([b.uuidString, a.uuidString], forKey: "aiHiddenShelfItems")
        let hidden = AIHiddenShelf(defaults: defaults)

        if AIHiddenShelf.mayPrune(shelfLoadProblem: nil, recoveryHeld: false) {
            hidden.prune(keeping: [b])
        }

        XCTAssertEqual(hidden.ids, [b])
        XCTAssertEqual(defaults.array(forKey: "aiHiddenShelfItems") as? [String], [b.uuidString])
    }

    func testA5_failedShelfLoadThenRestoreKeepsNameHidden() {
        let id = UUID()
        let item = ShelfItem(id: id, url: URL(fileURLWithPath: "/tmp/private-name.png"),
                             bookmark: Data(), ownedCopy: true)
        let hidden = AIHiddenShelf(defaults: defaults)
        hidden.hide(id)

        if AIHiddenShelf.mayPrune(shelfLoadProblem: .unreadable, recoveryHeld: false) {
            hidden.prune(keeping: [])
        }
        XCTAssertEqual(hidden.ids, [id], "an empty failed load must not discard hidden attribution")
        XCTAssertEqual(AIHiddenShelf.visibleNames([], hiddenIDs: hidden.ids), [])

        XCTAssertEqual(AIHiddenShelf.visibleNames([item], hiddenIDs: hidden.ids), [],
                       "the restored shelf item must still be hidden from AI")
    }

    func testA5_unreadableHiddenShelfPreferenceFailsClosedWithoutOverwriting() {
        let item = ShelfItem(id: UUID(), url: URL(fileURLWithPath: "/tmp/private-name.png"),
                             bookmark: Data(), ownedCopy: true)
        defaults.set("not-an-array", forKey: "aiHiddenShelfItems")
        let hidden = AIHiddenShelf(defaults: defaults)

        hidden.hide(item.id)
        hidden.prune(keeping: [])

        XCTAssertEqual(hidden.visibleNames([item]), [], "unreadable attribution must hide every shelf name")
        XCTAssertEqual(defaults.object(forKey: "aiHiddenShelfItems") as? String, "not-an-array",
                       "hide and prune must not overwrite unreadable attribution")

        defaults.set(["not-a-uuid"], forKey: "aiHiddenShelfItems")
        let invalid = AIHiddenShelf(defaults: defaults)
        invalid.hide(item.id)
        invalid.prune(keeping: [])
        XCTAssertEqual(invalid.visibleNames([item]), [], "invalid UUID attribution must hide every shelf name")
        XCTAssertEqual(defaults.array(forKey: "aiHiddenShelfItems") as? [String], ["not-a-uuid"],
                       "hide and prune must not overwrite invalid UUID attribution")
    }
}
