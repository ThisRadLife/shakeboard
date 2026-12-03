//
//  AIAuditFailureTests.swift
//  ShakeBoardTests
//

import XCTest
@testable import ShakeBoard

final class AIAuditFailureTests: XCTestCase {
    func testFailureTransitionFiresOnceAndSuccessClearsIt() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let stateLock = NSLock()
        var failAppend = true
        var changes: [Bool] = []
        let operations = AIAuditFileOperations(
            append: { _, _ in auditLocked(stateLock) { !failAppend } },
            trim: { _, _ in true },
            clear: { _ in true }
        )
        let log = AIAuditLog(dir: dir, fileOperations: operations)
        let changed = expectation(description: "failure changed")
        changed.expectedFulfillmentCount = 2
        log.onFailureChanged = { value in
            XCTAssertTrue(Thread.isMainThread)
            auditLocked(stateLock) { changes.append(value) }
            changed.fulfill()
        }

        log.append(entry(1))
        log.flush()
        XCTAssertTrue(log.appendFailed)
        log.append(entry(2))
        log.flush()
        XCTAssertTrue(log.appendFailed)
        auditLocked(stateLock) { failAppend = false }
        log.append(entry(3))
        log.flush()
        XCTAssertFalse(log.appendFailed)
        wait(for: [changed], timeout: 2)
        XCTAssertEqual(auditLocked(stateLock) { changes }, [true, false])
    }

    func testTrimFailureCountsAsAnAppendFailure() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let operations = AIAuditFileOperations(
            append: { _, _ in true },
            trim: { _, _ in false },
            clear: { _ in true }
        )
        let log = AIAuditLog(dir: dir, fileOperations: operations)
        let changed = expectation(description: "trim failure")
        log.onFailureChanged = { value in
            XCTAssertTrue(Thread.isMainThread)
            XCTAssertTrue(value)
            changed.fulfill()
        }

        log.append(entry(1))
        log.flush()
        XCTAssertTrue(log.appendFailed)
        wait(for: [changed], timeout: 2)
    }

    func testFailureDoesNotPersistIntoFreshHealthyLog() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let failing = AIAuditLog(dir: dir, fileOperations: AIAuditFileOperations(
            append: { _, _ in false }, trim: { _, _ in true }, clear: { _ in true }
        ))
        failing.append(entry(1))
        failing.flush()
        XCTAssertTrue(failing.appendFailed)

        let healthy = AIAuditLog(dir: dir, fileOperations: AIAuditFileOperations(
            append: { _, _ in true }, trim: { _, _ in true }, clear: { _ in true }
        ))
        XCTAssertFalse(healthy.appendFailed)
        healthy.append(entry(2))
        healthy.flush()
        XCTAssertFalse(healthy.appendFailed)
    }

    func testClearRemovesEntriesWithoutHidingAnActiveFailure() throws {
        let dir = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        var clearCalls = 0
        let log = AIAuditLog(dir: dir, fileOperations: AIAuditFileOperations(
            append: { _, _ in false }, trim: { _, _ in true }, clear: { _ in clearCalls += 1; return true }
        ))
        var changes = 0
        let changed = expectation(description: "failure changed")
        log.onFailureChanged = { _ in changes += 1; changed.fulfill() }
        log.append(entry(1))
        log.flush()
        XCTAssertTrue(log.appendFailed)
        wait(for: [changed], timeout: 2)
        log.clear()
        XCTAssertTrue(log.load().isEmpty)
        XCTAssertEqual(clearCalls, 1)
        XCTAssertTrue(log.appendFailed, "clearing history does not prove that the next append can succeed")
        XCTAssertEqual(changes, 1)
    }

    @MainActor
    func testServiceReturnsNormallyAndStillFiresOnAuditWhenWriteFails() throws {
        let base = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: base) }
        let audit = AIAuditLog(dir: MCPBridge.socketDir(base: base), fileOperations: AIAuditFileOperations(
            append: { _, _ in false }, trim: { _, _ in true }, clear: { _ in true }
        ))
        let suite = "shakeboard.tests.audit-service.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let invoker = AIInvoker(key: "path:/tmp/tool", label: "tool", name: "tool")
        var prefs = PerchPrefs(defaults: defaults)
        prefs.aiAccessEnabled = true
        prefs.aiClients = [invoker.key: true]
        let service = AIBridgeService(baseDir: base, audit: audit)
        service.prefs = { PerchPrefs(defaults: defaults) }
        service.snapshot = { AISnapshot(records: [], hiddenCount: 0, shelfNames: [], redactContacts: true) }
        let audited = expectation(description: "onAudit")
        var auditHooks = 0
        service.onAudit = { auditHooks += 1; audited.fulfill() }

        let response = call(service, invoker: invoker)
        XCTAssertTrue(response.ok, response.text)
        wait(for: [audited], timeout: 2)
        audit.flush()
        XCTAssertTrue(service.auditWriteFailing)
        XCTAssertEqual(auditHooks, 1)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("shakeboard-audit-failure-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func entry(_ number: Int) -> AIAuditEntry {
        AIAuditEntry(time: Date(timeIntervalSince1970: TimeInterval(number)), client: "client", tool: "tool", outcome: "ok")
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

private func auditLocked<T>(_ lock: NSLock, _ body: () -> T) -> T {
    lock.lock()
    defer { lock.unlock() }
    return body()
}
