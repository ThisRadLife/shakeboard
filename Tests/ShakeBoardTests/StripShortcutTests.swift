//
//  StripShortcutTests.swift
//  D3 specification for a recordable strip shortcut. Fake registration and throwaway defaults only.
//

import XCTest
import Carbon
@testable import ShakeBoard

@MainActor
final class StripShortcutTests: XCTestCase {
    private var registrar: FakeRegistrar!
    private var defaults: UserDefaults!
    private var suite: String!
    private var stripToggles = 0
    private var stackToggles = 0
    private var keys: PerchHotKeys!

    private let command = UInt32(cmdKey)
    private let shift = UInt32(shiftKey)
    private let option = UInt32(optionKey)
    private let control = UInt32(controlKey)
    private let space = UInt32(kVK_Space)
    private let k = UInt32(kVK_ANSI_K)
    private let l = UInt32(kVK_ANSI_L)

    override func setUp() {
        super.setUp()
        suite = "shakeboard.tests.strip-shortcut.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        registrar = FakeRegistrar()
        makeKeys()
    }

    override func tearDown() {
        keys = nil
        defaults.removePersistentDomain(forName: suite)
        super.tearDown()
    }

    private func makeKeys() {
        keys = PerchHotKeys(
            registrar: registrar,
            defaults: defaults,
            onToggleStrip: { [unowned self] in self.stripToggles += 1 },
            onToggleStack: { [unowned self] in self.stackToggles += 1 }
        )
    }

    private var custom: HotKeyCombo {
        HotKeyCombo(keyCode: k, modifiers: control | option)
    }

    private var registeredCombos: Set<HotKeyCombo> {
        Set(registrar.registered.map { HotKeyCombo(keyCode: $0.0, modifiers: $0.1) })
    }

    private func assertSameStoredValue(
        _ a: Any?,
        _ b: Any?,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if a == nil && b == nil { return }
        guard let a, let b else {
            XCTFail("Stored values differ: one is nil", file: file, line: line)
            return
        }
        XCTAssertTrue((a as AnyObject).isEqual(b as AnyObject), file: file, line: line)
    }

    func testDefaultStartRegistersCommandSpaceWithoutWritingPreference() {
        XCTAssertNil(defaults.object(forKey: PerchHotKeys.stripShortcutKey))
        keys.start()
        XCTAssertEqual(keys.stripShortcut, .toggleStrip)
        XCTAssertEqual(registeredCombos, [.toggleStrip])
        XCTAssertNil(defaults.object(forKey: PerchHotKeys.stripShortcutKey))
    }

    func testPerchPrefsStoresSanitizedStripShortcutWithoutWritingOnRead() {
        var prefs = PerchPrefs(defaults: defaults)
        XCTAssertEqual(prefs.stripShortcut, .toggleStrip)
        XCTAssertNil(defaults.object(forKey: PerchPrefs.stripShortcutKey))

        prefs.stripShortcut = custom
        XCTAssertEqual(defaults.dictionary(forKey: PerchPrefs.stripShortcutKey)?["keyCode"] as? Int, Int(custom.keyCode))
        XCTAssertEqual(defaults.dictionary(forKey: PerchPrefs.stripShortcutKey)?["modifiers"] as? Int, Int(custom.modifiers))
        XCTAssertEqual(PerchPrefs(defaults: defaults).stripShortcut, custom)

        defaults.set(["keyCode": Int(k), "modifiers": 0], forKey: PerchPrefs.stripShortcutKey)
        let before = defaults.object(forKey: PerchPrefs.stripShortcutKey)
        XCTAssertEqual(PerchPrefs(defaults: defaults).stripShortcut, .toggleStrip)
        assertSameStoredValue(defaults.object(forKey: PerchPrefs.stripShortcutKey), before)
    }

    func testSavedCustomShortcutRegistersInsteadOfCommandSpaceAndTogglesStrip() {
        defaults.set(custom.plist, forKey: PerchHotKeys.stripShortcutKey)
        keys.start()

        XCTAssertEqual(keys.stripShortcut, custom)
        XCTAssertEqual(registeredCombos, [custom])
        XCTAssertFalse(registrar.registered.contains { $0.0 == space && $0.1 == command })
        registrar.press(custom.keyCode, custom.modifiers)
        XCTAssertEqual(stripToggles, 1)
        XCTAssertEqual(stackToggles, 0)
    }

    func testCorruptSavedValuesFallBackWithoutWritingBack() {
        let invalidValues: [Any] = [
            "garbage",
            ["keyCode": Int(k)],
            ["keyCode": Int(UInt32.max) + 1, "modifiers": Int(control)],
            ["keyCode": Int(k), "modifiers": 0],
            ["keyCode": Int(kVK_ANSI_V), "modifiers": Int(command)],
            ["keyCode": Int(k), "modifiers": Int(shift)],
        ]

        for value in invalidValues {
            defaults.set(value, forKey: PerchHotKeys.stripShortcutKey)
            let before = defaults.object(forKey: PerchHotKeys.stripShortcutKey)
            XCTAssertEqual(keys.stripShortcut, .toggleStrip)
            assertSameStoredValue(defaults.object(forKey: PerchHotKeys.stripShortcutKey), before)
        }

        defaults.set(custom.plist, forKey: PerchHotKeys.stackShortcutKey)
        defaults.set(custom.plist, forKey: PerchHotKeys.stripShortcutKey)
        let before = defaults.object(forKey: PerchHotKeys.stripShortcutKey)
        XCTAssertEqual(keys.stripShortcut, .toggleStrip)
        assertSameStoredValue(defaults.object(forKey: PerchHotKeys.stripShortcutKey), before)
    }

    func testOnlyInjectedDefaultsSuiteIsReadAndWritten() {
        let otherSuite = "shakeboard.tests.strip-other.\(UUID().uuidString)"
        let other = UserDefaults(suiteName: otherSuite)!
        defer { other.removePersistentDomain(forName: otherSuite) }
        other.set(custom.plist, forKey: PerchHotKeys.stripShortcutKey)

        XCTAssertEqual(keys.stripShortcut, .toggleStrip)
        XCTAssertEqual(keys.setStripShortcut(nil), .success)
        assertSameStoredValue(
            other.object(forKey: PerchHotKeys.stripShortcutKey),
            NSDictionary(dictionary: custom.plist)
        )
        XCTAssertNil(defaults.object(forKey: PerchHotKeys.stripShortcutKey))
    }

    func testSetPersistsAcrossInstancesAndResetRemovesPreference() {
        XCTAssertEqual(keys.setStripShortcut(custom), .success)
        assertSameStoredValue(
            defaults.object(forKey: PerchHotKeys.stripShortcutKey),
            NSDictionary(dictionary: custom.plist)
        )

        keys = nil
        makeKeys()
        XCTAssertEqual(keys.stripShortcut, custom)
        keys.start()
        XCTAssertEqual(keys.resetStripShortcut(), .success)
        XCTAssertNil(defaults.object(forKey: PerchHotKeys.stripShortcutKey))
        XCTAssertEqual(keys.stripShortcut, .toggleStrip)
        XCTAssertEqual(registeredCombos, [.toggleStrip])
    }

    func testTransactionalFailureKeepsOldRegistrationAndPreference() {
        keys.start()
        registrar.refuseCombinations = [custom]
        let before = defaults.object(forKey: PerchHotKeys.stripShortcutKey)

        XCTAssertEqual(keys.setStripShortcut(custom), .registrationFailed)
        assertSameStoredValue(defaults.object(forKey: PerchHotKeys.stripShortcutKey), before)
        XCTAssertFalse(keys.stripFailed)
        XCTAssertEqual(registeredCombos, [.toggleStrip])
        registrar.press(space, command)
        XCTAssertEqual(stripToggles, 1)
    }

    func testSettingCurrentShortcutIsNoOpSuccessAndLeavesItRegistered() {
        keys.start()
        let attempts = registrar.attempts.count
        XCTAssertEqual(keys.setStripShortcut(.toggleStrip), .success)
        XCTAssertEqual(registrar.attempts.count, attempts)
        XCTAssertEqual(registeredCombos, [.toggleStrip])
    }

    func testDefaultRegistrationFailureNamesEffectiveCombo() {
        registrar.refuseCombinations = [.toggleStrip]
        keys.start()
        XCTAssertTrue(keys.stripFailed)
        XCTAssertEqual(keys.failures, [ShortcutText.stripRegistrationFailure(.toggleStrip)])
    }

    func testSavedCustomRegistrationFailureDoesNotFallBackAndNamesCustomCombo() {
        defaults.set(custom.plist, forKey: PerchHotKeys.stripShortcutKey)
        registrar.refuseCombinations = [custom]
        keys.start()

        XCTAssertTrue(keys.stripFailed)
        XCTAssertTrue(registrar.registered.isEmpty)
        XCTAssertEqual(keys.failures, [ShortcutText.stripRegistrationFailure(custom)])
        XCTAssertFalse(registrar.attempts.contains { $0.0 == space && $0.1 == command })
    }

    func testStripAndStackRejectEqualityInBothDirections() {
        XCTAssertTrue(keys.setStackShortcut(custom))
        XCTAssertEqual(keys.setStripShortcut(custom), .rejected)
        XCTAssertEqual(keys.stripShortcut, .toggleStrip)

        defaults.removeObject(forKey: PerchHotKeys.stackShortcutKey)
        defaults.set(custom.plist, forKey: PerchHotKeys.stripShortcutKey)
        XCTAssertFalse(keys.setStackShortcut(custom))
        XCTAssertNil(keys.stackShortcut)
    }

    func testStackRuleUsesCurrentCustomStripShortcut() {
        XCTAssertFalse(custom.isAllowedForStack(stripShortcut: custom))
        XCTAssertTrue(HotKeyCombo(keyCode: l, modifiers: control).isAllowedForStack(stripShortcut: custom))
        XCTAssertFalse(HotKeyCombo.toggleStrip.isAllowedForStack(stripShortcut: custom),
                       "Command-Space remains forbidden for the stack")
    }

    func testStripRulesAllowDefaultAndRejectEditingBareAndShiftOnlyCombos() {
        XCTAssertTrue(HotKeyCombo.toggleStrip.isAllowedForStrip(stackShortcut: nil))
        XCTAssertFalse(HotKeyCombo(keyCode: UInt32(kVK_ANSI_C), modifiers: command).isAllowedForStrip(stackShortcut: nil))
        XCTAssertFalse(HotKeyCombo(keyCode: UInt32(kVK_ANSI_V), modifiers: command | shift).isAllowedForStrip(stackShortcut: nil))
        XCTAssertFalse(HotKeyCombo(keyCode: UInt32(kVK_ANSI_X), modifiers: command | option).isAllowedForStrip(stackShortcut: nil))
        XCTAssertFalse(HotKeyCombo(keyCode: k, modifiers: 0).isAllowedForStrip(stackShortcut: nil))
        XCTAssertFalse(HotKeyCombo(keyCode: k, modifiers: shift).isAllowedForStrip(stackShortcut: nil))
        XCTAssertFalse(custom.isAllowedForStrip(stackShortcut: custom))
    }

    func testStripRulesRejectEveryPlainCommandEditingKeyAndRedo() {
        let reserved = [
            kVK_ANSI_A, kVK_ANSI_Z, kVK_ANSI_Q, kVK_ANSI_W, kVK_ANSI_H, kVK_ANSI_M,
            kVK_ANSI_S, kVK_ANSI_F, kVK_ANSI_N, kVK_ANSI_O, kVK_ANSI_P, kVK_ANSI_T,
            kVK_Tab, kVK_Escape, kVK_ANSI_Grave,
        ]
        for keyCode in reserved {
            XCTAssertFalse(
                HotKeyCombo(keyCode: UInt32(keyCode), modifiers: command).isAllowedForStrip(stackShortcut: nil),
                "Command-\(HotKeyCombo.keyName(UInt32(keyCode))) must stay available to apps"
            )
        }
        XCTAssertFalse(
            HotKeyCombo(keyCode: UInt32(kVK_ANSI_Z), modifiers: command | shift)
                .isAllowedForStrip(stackShortcut: nil)
        )
        XCTAssertTrue(HotKeyCombo.toggleStrip.isAllowedForStrip(stackShortcut: nil),
                      "Command-Space is the strip-only exception")
    }

    func testSuspendShortcutsUnregistersAndRestoresBoth() {
        keys.setStackShortcut(HotKeyCombo(keyCode: l, modifiers: control))
        keys.start()
        XCTAssertEqual(registrar.registered.count, 2)

        keys.suspendShortcuts(true)
        XCTAssertTrue(registrar.registered.isEmpty)
        XCTAssertEqual(Set(registrar.unregistered), Set([space, l]))

        keys.suspendShortcuts(false)
        XCTAssertEqual(Set(registrar.registered.map { HotKeyCombo(keyCode: $0.0, modifiers: $0.1) }),
                       Set([.toggleStrip, HotKeyCombo(keyCode: l, modifiers: control)]))
    }

    func testFailedStripRestoreSetsFailureAndStopClearsEverything() {
        keys.setStackShortcut(HotKeyCombo(keyCode: l, modifiers: control))
        keys.start()
        keys.suspendShortcuts(true)
        registrar.refuseCombinations = [.toggleStrip]
        keys.suspendShortcuts(false)

        XCTAssertTrue(keys.stripFailed)
        XCTAssertEqual(keys.failures, [ShortcutText.stripRegistrationFailure(.toggleStrip)])
        keys.stop()
        XCTAssertTrue(registrar.registered.isEmpty)
        XCTAssertFalse(keys.stripFailed)
        XCTAssertFalse(keys.stackFailed)
    }
}
