//
//  CaptureAlertTests.swift
//  Settings warnings for clipboard capture health and AI audit-log writes.
//

import XCTest
@testable import ShakeBoard

final class CaptureAlertTests: XCTestCase {
    private let denied = SettingsAlert(
        id: "capture-denied",
        section: .clipboard,
        text: "ShakeBoard can't read the clipboard because pasteboard access is set to Deny, so new copies are not being saved. Allow ShakeBoard in System Settings > Privacy & Security > Pasteboard.",
        action: .openPasteboardSettings
    )
    private let secureInput = SettingsAlert(
        id: "capture-secure-input",
        section: .clipboard,
        text: "ShakeBoard hasn't saved your last copies because macOS Secure Input is on (a password field or Terminal's Secure Keyboard Entry can leave it on). Close the password field or turn off Secure Keyboard Entry, then copy again."
    )
    private let unstable = SettingsAlert(
        id: "capture-unstable",
        section: .clipboard,
        text: "ShakeBoard couldn't read your last few copies because the clipboard kept changing. Another app may be rewriting it. Copy again once it settles."
    )
    private let oversize = SettingsAlert(
        id: "capture-oversize",
        section: .clipboard,
        text: "The last image you copied was too large for ShakeBoard to save. Copy a smaller image or crop it, then copy again."
    )
    private let audit = SettingsAlert(
        id: "ai-audit-failed",
        section: .privacy,
        text: "ShakeBoard couldn't write the AI request log, so recent requests may be missing from it. Check disk space and the permissions on ShakeBoard's data folder."
    )

    private var captureCases: [(CaptureHealth.Warning, SettingsAlert)] {
        [
            (.pasteboardDenied, denied),
            (.secureInput, secureInput),
            (.unstableReads, unstable),
            (.oversizeImage, oversize),
        ]
    }

    func testEachCaptureWarningProducesItsExactFailureRowAndLightsAttention() {
        for (warning, expected) in captureCases {
            var inputs = SettingsAlerts.Inputs()
            inputs.captureWarnings = [warning]

            let alerts = SettingsAlerts.compute(inputs)

            XCTAssertEqual(alerts, [expected], "warning: \(warning)")
            XCTAssertEqual(alerts.first?.severity, .failure, "warning: \(warning)")
            XCTAssertTrue(SettingsAlerts.needsAttention(alerts), "warning: \(warning)")
        }
    }

    func testCaptureRowsAreAbsentWhenTheirWarningsAreAbsent() {
        for (warning, expected) in captureCases {
            var inputs = SettingsAlerts.Inputs()
            inputs.captureWarnings = CaptureHealth.Warning.allCases.filter { $0 != warning }

            let alerts = SettingsAlerts.compute(inputs)

            XCTAssertFalse(alerts.contains { $0.id == expected.id }, "warning: \(warning)")
            XCTAssertEqual(alerts.count, captureCases.count - 1, "the other warning rows should remain")
        }
    }

    func testAuditWriteFailureProducesItsExactFailureRowOnlyWhenForwardedForAI() {
        var inputs = SettingsAlerts.Inputs()
        inputs.aiAuditWriteFailing = true

        let enabledAlerts = SettingsAlerts.compute(inputs)

        XCTAssertEqual(enabledAlerts, [audit])
        XCTAssertEqual(enabledAlerts.first?.severity, .failure)
        XCTAssertTrue(SettingsAlerts.needsAttention(enabledAlerts))

        inputs.aiAuditWriteFailing = false
        XCTAssertFalse(SettingsAlerts.compute(inputs).contains { $0.id == audit.id },
                       "AI-off alert inputs must not forward an audit failure flag")
    }

    func testCaptureRowsFollowPausedAndUseRequiredOrder() {
        var inputs = SettingsAlerts.Inputs()
        inputs.capturePaused = true
        inputs.captureWarnings = [.oversizeImage, .unstableReads, .secureInput, .pasteboardDenied]

        let alerts = SettingsAlerts.compute(inputs)

        XCTAssertEqual(alerts.map(\.id), [
            "paused",
            "capture-denied",
            "capture-secure-input",
            "capture-unstable",
            "capture-oversize",
        ])
    }

    func testAuditRowFollowsAIBridgeRow() {
        var inputs = SettingsAlerts.Inputs()
        inputs.aiBridgeError = "Bridge unavailable"
        inputs.aiAuditWriteFailing = true

        XCTAssertEqual(SettingsAlerts.compute(inputs).map(\.id), ["aibridge", "ai-audit-failed"])
    }

    func testPausedNoticeDoesNotLightDotButEveryCaptureWarningDoes() {
        var inputs = SettingsAlerts.Inputs()
        inputs.capturePaused = true
        let paused = SettingsAlerts.compute(inputs)
        XCTAssertEqual(paused.map(\.id), ["paused"])
        XCTAssertFalse(SettingsAlerts.needsAttention(paused))

        for (warning, _) in captureCases {
            inputs.captureWarnings = [warning]
            XCTAssertTrue(SettingsAlerts.needsAttention(SettingsAlerts.compute(inputs)), "warning: \(warning)")
        }
    }

    func testCombinedCaptureAndAuditFailuresAllAppear() {
        var inputs = SettingsAlerts.Inputs()
        inputs.captureWarnings = CaptureHealth.Warning.allCases
        inputs.aiAuditWriteFailing = true

        let alerts = SettingsAlerts.compute(inputs)

        XCTAssertEqual(alerts.map(\.id), [
            "capture-denied",
            "capture-secure-input",
            "capture-unstable",
            "capture-oversize",
            "ai-audit-failed",
        ])
        XCTAssertTrue(alerts.allSatisfy { $0.severity == .failure })
        XCTAssertTrue(SettingsAlerts.needsAttention(alerts))
    }

    func testNewAlertTextIsASCIIAndDoesNotLeakExampleContentOrAppNames() {
        var inputs = SettingsAlerts.Inputs()
        inputs.captureWarnings = CaptureHealth.Warning.allCases
        inputs.aiAuditWriteFailing = true
        let rows = SettingsAlerts.compute(inputs)
        let banned = ["Safari", "Notes", "Preview", "Project Falcon", "customer-secret"]

        XCTAssertEqual(rows.count, captureCases.count + 1)
        for row in rows {
            XCTAssertTrue(row.text.unicodeScalars.allSatisfy { $0.value < 128 }, row.id)
            for word in banned {
                XCTAssertFalse(row.text.localizedCaseInsensitiveContains(word), "\(row.id) contains \(word)")
            }
        }
    }
}

@MainActor
final class CaptureAlertActionTests: XCTestCase {
    func testOpenPasteboardAlertActionReachesItsSettingsAction() {
        let suite = "shakeboard.tests.capture-alert-action.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let model = SettingsModel(defaults: defaults)
        var openCount = 0
        model.actions.openPasteboardSettings = { openCount += 1 }

        model.performAlertAction(.openPasteboardSettings)

        XCTAssertEqual(openCount, 1)
    }
}
