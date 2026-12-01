//
//  UnicodeLauncherTests.swift
//  ShakeBoardTests
//

import XCTest
@testable import ShakeBoard

final class UnicodeLauncherTests: XCTestCase {
    func testCanonicalKeyAcceptsPrintableUnicodeAndRejectsForbiddenScalars() {
        let accepted = [
            "path:/tmp/proj-\u{00FC}/tool",
            "path:/tmp/\u{9879}\u{76EE}/tool",
            "path:/tmp/\u{0436}\u{0443}\u{043A}/tool",
            "path:/tmp/\u{1F680}/tool",
            "path:/tmp/cafe\u{0301}/tool"
        ]
        for key in accepted {
            XCTAssertNotNil(AIClientID.canonicalKey(key), key)
        }

        let rejected = [
            ("nul", "\u{0000}"),
            ("del", "\u{007F}"),
            ("c1", "\u{0085}"),
            ("bidi-embedding", "\u{202A}"),
            ("bidi-embedding-right", "\u{202B}"),
            ("bidi-pop-directional", "\u{202C}"),
            ("bidi-override-left", "\u{202D}"),
            ("bidi-override", "\u{202E}"),
            ("bidi-isolate", "\u{2066}"),
            ("bidi-isolate-right", "\u{2067}"),
            ("bidi-isolate-first-strong", "\u{2068}"),
            ("bidi-pop-isolate", "\u{2069}"),
            ("left-to-right-mark", "\u{200E}"),
            ("right-to-left-mark", "\u{200F}"),
            ("zero-width-space", "\u{200B}"),
            ("zero-width-non-joiner", "\u{200C}"),
            ("zero-width-joiner", "\u{200D}"),
            ("word-joiner", "\u{2060}"),
            ("function-application", "\u{2061}"),
            ("invisible-times", "\u{2062}"),
            ("invisible-separator", "\u{2063}"),
            ("invisible-plus", "\u{2064}"),
            ("byte-order-mark", "\u{FEFF}"),
            ("soft-hyphen", "\u{00AD}"),
            ("line-separator", "\u{2028}"),
            ("paragraph-separator", "\u{2029}"),
            ("newline", "\n"),
            ("carriage-return", "\r"),
            ("tab", "\t"),
            ("private-use", "\u{E000}"),
            ("unassigned", "\u{0378}"),
            ("no-break-space", "\u{00A0}"),
            ("em-space", "\u{2003}")
        ]
        for (name, scalar) in rejected {
            XCTAssertNil(AIClientID.canonicalKey("path:/tmp/a\(scalar)b"), name)
        }

        // Swift String cannot contain a surrogate scalar; malformed UTF-16 is repaired before validation.
        XCTAssertNil(Unicode.Scalar(0xD800))
        XCTAssertEqual(AIClientID.canonicalKey("path:/tmp/plain"), "path:/tmp/plain")
    }

    func testCanonicalKeyMeasuresThe1024ByteBoundaryAfterNFC() {
        // ASCII a is one byte and does not change under NFC: 1024 and 1025 bytes.
        let exactly = String(repeating: "a", count: 1024)
        let tooLong = String(repeating: "a", count: 1025)
        XCTAssertEqual(AIClientID.canonicalKey(exactly), exactly)
        XCTAssertNil(AIClientID.canonicalKey(tooLong))

        // e + U+0301 (1 + 2 bytes) composes to U+00E9 (2 bytes).
        // The inputs are 1022 + 3 = 1025 and 1023 + 3 = 1026 bytes.
        // After NFC they are 1022 + 2 = 1024 and 1023 + 2 = 1025 bytes.
        let shortensTo1024 = String(repeating: "a", count: 1022) + "e\u{0301}"
        let shortensTo1025 = String(repeating: "a", count: 1023) + "e\u{0301}"
        XCTAssertEqual(shortensTo1024.utf8.count, 1025)
        XCTAssertEqual(AIClientID.canonicalKey(shortensTo1024)?.utf8.count, 1024)
        XCTAssertEqual(shortensTo1025.utf8.count, 1026)
        XCTAssertNil(AIClientID.canonicalKey(shortensTo1025))

        // q + U+0344 (1 + 2 bytes) becomes q + U+0308 + U+0301 (1 + 2 + 2 bytes).
        // Neither mark composes with q, and each q starts a new combining sequence.
        // Inputs: 204 * 3 + 4 = 616 and 204 * 3 + 5 = 617 bytes.
        // After NFC: 204 * 5 + 4 = 1024 and 204 * 5 + 5 = 1025 bytes.
        let expanding = String(repeating: "q\u{0344}", count: 204)
        let growsTo1024 = expanding + "aaaa"
        let growsPast1024 = expanding + "aaaaa"
        XCTAssertEqual(growsTo1024.utf8.count, 616)
        XCTAssertEqual(AIClientID.canonicalKey(growsTo1024)?.utf8.count, 1024)
        XCTAssertEqual(growsPast1024.utf8.count, 617)
        XCTAssertNil(AIClientID.canonicalKey(growsPast1024))
    }

    func testCanonicalKeyBoundsConsecutiveCombiningScalarsBeforeAndAfterNFC() {
        // q (1 byte) does not compose with U+0301 (2 bytes).
        // The eight-mark key stays 1 + 8 * 2 = 17 bytes. The nine-mark input is 1 + 9 * 2 = 19 bytes.
        let eightMarks = "q" + String(repeating: "\u{0301}", count: 8)
        XCTAssertEqual(AIClientID.canonicalKey(eightMarks)?.utf8.count, 17)
        XCTAssertNil(AIClientID.canonicalKey(eightMarks + "\u{0301}"))

        // This run counts Mn (U+0301), Mc (U+0903) and Me (U+20DD) together.
        let mixedMarks = "q" + String(repeating: "\u{0301}\u{0903}\u{20DD}", count: 3)
        XCTAssertNil(AIClientID.canonicalKey(mixedMarks))

        // NFC would shorten nine marks to eight by composing e and the first U+0301.
        XCTAssertNil(AIClientID.canonicalKey("e" + String(repeating: "\u{0301}", count: 9)))

        // Each U+0344 expands from one 2-byte mark to two 2-byte marks after q.
        // Four marks go from 1 + 4 * 2 = 9 bytes to 1 + 8 * 2 = 17 bytes (eight marks).
        // Five marks go from 1 + 5 * 2 = 11 bytes to 1 + 10 * 2 = 21 bytes (ten marks).
        let fourExpandingMarks = "q" + String(repeating: "\u{0344}", count: 4)
        let canonical = AIClientID.canonicalKey(fourExpandingMarks)
        XCTAssertEqual(canonical?.utf8.count, 17)
        XCTAssertEqual(canonical.flatMap(AIClientID.canonicalKey)?.utf8.count, 17)
        XCTAssertNil(AIClientID.canonicalKey(fourExpandingMarks + "\u{0344}"))
    }

    func testL10CanonicalKeyRejectsDefaultIgnorableScalars() {
        let defaultIgnorables: [(String, String)] = [
            ("combining-grapheme-joiner", "\u{034F}"),
            ("variation-selector-1", "\u{FE00}"),
            ("variation-selector-2", "\u{FE01}"),
            ("variation-selector-3", "\u{FE02}"),
            ("variation-selector-4", "\u{FE03}"),
            ("variation-selector-5", "\u{FE04}"),
            ("variation-selector-6", "\u{FE05}"),
            ("variation-selector-7", "\u{FE06}"),
            ("variation-selector-8", "\u{FE07}"),
            ("variation-selector-9", "\u{FE08}"),
            ("variation-selector-10", "\u{FE09}"),
            ("variation-selector-11", "\u{FE0A}"),
            ("variation-selector-12", "\u{FE0B}"),
            ("variation-selector-13", "\u{FE0C}"),
            ("variation-selector-14", "\u{FE0D}"),
            ("variation-selector-15", "\u{FE0E}"),
            ("variation-selector-16", "\u{FE0F}"),
            ("mongolian-free-variation-selector-1", "\u{180B}"),
            ("mongolian-free-variation-selector-2", "\u{180C}"),
            ("mongolian-free-variation-selector-3", "\u{180D}"),
            ("mongolian-vowel-separator", "\u{180E}"),
            ("mongolian-free-variation-selector-4", "\u{180F}"),
            ("hangul-choseong-filler", "\u{115F}"),
            ("hangul-jungseong-filler", "\u{1160}"),
            ("hangul-filler", "\u{3164}"),
            ("braille-pattern-blank", "\u{2800}"),
            ("zero-width-space", "\u{200B}"),
            ("zero-width-non-joiner", "\u{200C}"),
            ("zero-width-joiner", "\u{200D}"),
            ("left-to-right-mark", "\u{200E}"),
            ("right-to-left-mark", "\u{200F}"),
            ("word-joiner", "\u{2060}"),
            ("byte-order-mark", "\u{FEFF}")
        ]

        for (name, scalar) in defaultIgnorables {
            XCTAssertNil(AIClientID.canonicalKey("path:/tmp/a\(scalar)b/tool"), name)
        }

        let ordinaryCombining = "path:/tmp/cafe\u{0301}/tool"
        XCTAssertNotNil(AIClientID.canonicalKey(ordinaryCombining))
        XCTAssertNotNil(AIClientID.canonicalKey("path:/tmp/q" + String(repeating: "\u{0301}", count: 8)))
    }

    func testL10DisplayTextDropsDefaultIgnorablesBeforeAndAfterNFC() {
        let defaultIgnorables = [
            "\u{034F}", "\u{FE00}", "\u{FE0F}", "\u{180B}", "\u{180F}",
            "\u{115F}", "\u{1160}", "\u{3164}", "\u{2800}", "\u{200B}",
            "\u{200C}", "\u{200D}", "\u{200E}", "\u{200F}", "\u{2060}", "\u{FEFF}"
        ]

        for scalar in defaultIgnorables {
            let input = "a\(scalar)b"
            XCTAssertEqual(AIDisplayText.sanitized(input), "ab")
            XCTAssertEqual(AIDisplayText.sanitized(input.precomposedStringWithCanonicalMapping), "ab")
        }
        XCTAssertEqual(AIDisplayText.sanitized(defaultIgnorables.joined()), AIDisplayText.placeholder)
        XCTAssertEqual(AIDisplayText.sanitized("ab\u{034F}c"), "abc")
        XCTAssertEqual(AIDisplayText.sanitized("launcher"), AIDisplayText.sanitized("laun\u{034F}cher"),
                       "display text that differs only by an invisible scalar must look identical")
        XCTAssertEqual(AIDisplayText.sanitized("Cafe\u{0301}"), "Caf\u{00E9}",
                       "ordinary combining marks remain accepted")
    }

    func testASCIIValidityIsUnchangedWhileUnicodeExtendsIt() {
        let valid = [" ", "~", "path:/tmp/tool", "team:T:id", String(repeating: "a", count: 1024)]
        let invalid = ["", "\u{0000}", "\u{001F}", "\u{007F}", "a\nb", String(repeating: "a", count: 1025)]
        for key in valid {
            XCTAssertTrue(AIClientID.isValidKey(key), key)
            XCTAssertEqual(AIClientID.canonicalKey(key), key)
        }
        for key in invalid {
            XCTAssertFalse(AIClientID.isValidKey(key), key)
            XCTAssertNil(AIClientID.canonicalKey(key), key)
        }
        XCTAssertEqual(AIClientID.canonicalKey("path:/tmp/\u{9879}\u{76EE}"), "path:/tmp/\u{9879}\u{76EE}")
    }

    func testPrefsCanonicalizeNFDKeysAndSanitizeLabels() {
        let suite = "shakeboard.tests.unicode-prefs.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let nfd = "path:/tmp/projects-u\u{0308}/tool"
        let nfc = "path:/tmp/projects-\u{00FC}/tool"
        XCTAssertEqual(nfd, nfc)
        XCTAssertFalse(nfd.utf8.elementsEqual(nfc.utf8))
        defaults.set([nfd: true], forKey: "aiClients")
        defaults.set([nfd: "Tool\u{202E}\u{200B} Name"], forKey: "aiClientLabels")

        var prefs = PerchPrefs(defaults: defaults)
        XCTAssertEqual(prefs.aiClients, [nfc: true])
        XCTAssertEqual(prefs.aiClientLabels, [nfc: "Tool Name"])
        XCTAssertEqual(prefs.aiClients.keys.first.map { Array($0.utf8) }, Array(nfc.utf8))
        XCTAssertEqual(prefs.aiClientLabels.keys.first.map { Array($0.utf8) }, Array(nfc.utf8))

        // Swift String equality collapses the two spellings. NSString keys preserve both.
        let clients = NSMutableDictionary()
        clients.setObject(true, forKey: nfd as NSString)
        clients.setObject(false, forKey: nfc as NSString)
        let labels = NSMutableDictionary()
        labels.setObject("Other Tool", forKey: nfd as NSString)
        labels.setObject("Canonical\u{202E} Tool", forKey: nfc as NSString)

        // U+0341 decomposes to U+0301. Neither of these two spellings is NFC.
        let legacy = "path:/tmp/e\u{0301}/other"
        let legacyAlias = "path:/tmp/e\u{0341}/other"
        clients.setObject(true, forKey: legacy as NSString)
        clients.setObject(false, forKey: legacyAlias as NSString)
        labels.setObject("Legacy", forKey: legacy as NSString)
        labels.setObject("Alias", forKey: legacyAlias as NSString)
        defaults.set(clients, forKey: "aiClients")
        defaults.set(labels, forKey: "aiClientLabels")
        XCTAssertEqual((defaults.object(forKey: "aiClients") as? NSDictionary)?.count, 4)
        XCTAssertEqual((defaults.object(forKey: "aiClientLabels") as? NSDictionary)?.count, 4)
        XCTAssertEqual(prefs.aiClients, [nfc: false],
                       "an already-canonical entry wins a normalization collision")
        XCTAssertEqual(prefs.aiClientLabels, [nfc: "Canonical Tool"])

        prefs.aiClients = [nfd: false]
        prefs.aiClientLabels = [nfd: "Cafe\u{0301}"]
        XCTAssertEqual(prefs.aiClients, [nfc: false])
        XCTAssertEqual(prefs.aiClientLabels, [nfc: "Caf\u{00E9}"])
        let storedClients = defaults.object(forKey: "aiClients") as? NSDictionary
        let storedLabels = defaults.object(forKey: "aiClientLabels") as? NSDictionary
        XCTAssertEqual((storedClients?.allKeys.first as? String).map { Array($0.utf8) }, Array(nfc.utf8))
        XCTAssertEqual((storedLabels?.allKeys.first as? String).map { Array($0.utf8) }, Array(nfc.utf8))
    }

    @MainActor
    func testUnicodeUnsignedLauncherConsentPersistsAcrossNFCAndNFD() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("shakeboard-unicode-svc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: MCPBridge.socketDir(base: base), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let suite = "shakeboard.tests.unicode-service.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var prefs = PerchPrefs(defaults: defaults)
        prefs.aiAccessEnabled = true

        let nfdPath = "/tmp/projects-\u{0075}\u{0308}/tool"
        let nfcPath = "/tmp/projects-\u{00FC}/tool"
        let nfdInvoker = AIInvoker(key: "path:\(nfdPath)", label: "not signed: \(nfdPath)", name: "tool")
        let nfcInvoker = AIInvoker(key: "path:\(nfcPath)", label: "not signed: \(nfcPath)", name: "tool")
        XCTAssertEqual(Array(nfdInvoker.key.utf8), Array("path:\(nfcPath)".utf8))
        let service = AIBridgeService(baseDir: base)
        service.prefs = { PerchPrefs(defaults: defaults) }
        service.snapshot = { AISnapshot(records: [], hiddenCount: 0, shelfNames: [], redactContacts: true) }
        var asks = 0
        var decision: ((Bool) -> Void)?
        service.askConsent = { _, _, done in asks += 1; decision = done }
        service.setConsent = { key, label, allowed in
            var current = PerchPrefs(defaults: defaults)
            var clients = current.aiClients
            clients[key] = allowed
            current.aiClients = clients
            var labels = current.aiClientLabels
            labels[key] = label
            current.aiClientLabels = labels
        }

        XCTAssertEqual(call(service, invoker: nfdInvoker).code, "pending")
        XCTAssertEqual(asks, 1)
        decision?(true)
        XCTAssertTrue(call(service, invoker: nfcInvoker).ok)
        XCTAssertTrue(call(service, invoker: nfdInvoker).ok)
        XCTAssertEqual(asks, 1)
        for index in 0..<28 {
            XCTAssertTrue(call(service, invoker: index.isMultiple(of: 2) ? nfcInvoker : nfdInvoker).ok)
        }
        XCTAssertEqual(call(service, invoker: nfcInvoker).code, "rate_limited")
    }

    @MainActor
    func testForbiddenLauncherKeyFailsClosedWithoutShowingConsent() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("shakeboard-forbidden-svc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: MCPBridge.socketDir(base: base), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let suite = "shakeboard.tests.forbidden-service.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var prefs = PerchPrefs(defaults: defaults)
        prefs.aiAccessEnabled = true
        let service = AIBridgeService(baseDir: base)
        service.prefs = { PerchPrefs(defaults: defaults) }
        var asked = false
        service.askConsent = { _, _, _ in asked = true }
        let invoker = AIInvoker(key: "team:TEAM:bad\u{202E}identifier", label: "bad", name: "bad")

        XCTAssertEqual(call(service, invoker: invoker).code, "unidentified")
        XCTAssertFalse(asked)
    }

    func testConsentDisplayStringsAreSanitizedDefensively() {
        let shown = AIConsentStrings.sanitized(
            name: "Co\u{202E}d\u{200B}ex",
            detail: "signed\u{00A0}\u{2003}by\u{E000} team",
            reported: "\u{202E}\u{200B}"
        )
        XCTAssertEqual(shown.name, "Codex")
        XCTAssertEqual(shown.detail, "signed by team")
        XCTAssertEqual(shown.reported, AIDisplayText.placeholder)
        XCTAssertEqual(Array(AIDisplayText.sanitized("Cafe\u{0301}").utf8), Array("Caf\u{00E9}".utf8))
        XCTAssertLessThanOrEqual(AIDisplayText.sanitized(String(repeating: "x", count: 500), maxLength: 40).count, 40)
    }

    @MainActor
    func testAuditClientNameIsSanitized() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("shakeboard-audit-name-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: MCPBridge.socketDir(base: base), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }
        let suite = "shakeboard.tests.audit-name.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let invoker = AIInvoker(key: "path:/tmp/tool", label: "tool", name: "Co\u{202E}d\u{200B}ex")
        var prefs = PerchPrefs(defaults: defaults)
        prefs.aiAccessEnabled = true
        prefs.aiClients = [invoker.key: true]
        let service = AIBridgeService(baseDir: base)
        service.prefs = { PerchPrefs(defaults: defaults) }
        service.snapshot = { AISnapshot(records: [], hiddenCount: 0, shelfNames: [], redactContacts: true) }

        XCTAssertTrue(call(service, invoker: invoker).ok)
        let deadline = Date().addingTimeInterval(2)
        while service.audit.load().isEmpty, Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        service.audit.flush()
        XCTAssertEqual(service.audit.load().first?.client, "Codex")
    }

    @MainActor
    private func call(_ service: AIBridgeService, invoker: AIInvoker) -> MCPBridge.Response {
        let finished = expectation(description: "service call")
        var response: MCPBridge.Response!
        DispatchQueue.global().async {
            response = service.handleOffMain(
                MCPBridge.Request(client: "reported", clientVersion: "", tool: "shakeboard_stats", args: [:]),
                invoker: invoker
            )
            finished.fulfill()
        }
        wait(for: [finished], timeout: 5)
        return response
    }
}
