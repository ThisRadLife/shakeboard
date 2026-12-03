//
//  SingleInstanceTests.swift
//  ShakeBoardTests -- one process per data folder and duplicate-launch behavior.
//

import AppKit
import Darwin
import XCTest
@testable import ShakeBoard

final class SingleInstanceTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/SBLock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    private func acquired(_ result: ProcessLock.AcquireResult,
                          file: StaticString = #filePath, line: UInt = #line) -> ProcessLock? {
        guard case .acquired(let lock) = result else {
            XCTFail("expected acquired", file: file, line: line)
            return nil
        }
        return lock
    }

    private func assertContended(_ result: ProcessLock.AcquireResult,
                                 file: StaticString = #filePath, line: UInt = #line) {
        guard case .contended = result else { return XCTFail("expected contended", file: file, line: line) }
    }

    private func info(_ url: URL) throws -> stat {
        var value = stat()
        guard lstat(url.path, &value) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return value
    }

    func testProcessLockContendsThenReleasesWhenOwnerDrops() {
        let path = root.appendingPathComponent("lock")
        var first: ProcessLock? = acquired(ProcessLock.acquire(at: path))
        XCTAssertNotNil(first)
        assertContended(ProcessLock.acquire(at: path))
        first = nil
        XCTAssertNotNil(acquired(ProcessLock.acquire(at: path)))
    }

    func testProcessLockIsReleasedWhenExactHelperIsSIGKILLedAndDescriptorIsCloseOnExec() throws {
        let path = root.appendingPathComponent("lock")
        let helper = Process()
        let output = Pipe()
        helper.executableURL = URL(fileURLWithPath: "/usr/bin/perl")
        helper.arguments = ["-e", "use Fcntl qw(:flock); open(my $f, '>>', $ARGV[0]) or die; "
            + "if (flock($f, LOCK_EX|LOCK_NB)) { print qq(LOCKED\\n); $|=1; sleep 60 } "
            + "else { print qq(BUSY\\n); exit 3 }", path.path]
        helper.standardOutput = output
        try helper.run()
        let pid = helper.processIdentifier
        defer {
            if helper.isRunning { _ = Darwin.kill(pid, SIGKILL) }
            helper.waitUntilExit()
        }

        let ready = expectation(description: "helper locked")
        var line = ""
        output.fileHandleForReading.readabilityHandler = { handle in
            line += String(decoding: handle.availableData, as: UTF8.self)
            if line.contains("\n") { ready.fulfill(); handle.readabilityHandler = nil }
        }
        wait(for: [ready], timeout: 2)
        XCTAssertEqual(line.trimmingCharacters(in: .whitespacesAndNewlines), "LOCKED")
        assertContended(ProcessLock.acquire(at: path))
        XCTAssertEqual(Darwin.kill(pid, SIGKILL), 0)
        helper.waitUntilExit()

        let deadline = Date().addingTimeInterval(2)
        var ours: ProcessLock?
        repeat {
            if case .acquired(let lock) = ProcessLock.acquire(at: path) { ours = lock; break }
            Thread.sleep(forTimeInterval: 0.02)
        } while Date() < deadline
        let lock = try XCTUnwrap(ours)
        XCTAssertNotEqual(fcntl(lock.descriptor, F_GETFD) & FD_CLOEXEC, 0)
    }

    func testLockPathSeparatesDataFoldersAndCreatesOverrideWithOwnerOnlyMode() throws {
        let support = root.appendingPathComponent("Support", isDirectory: true)
        let firstData = root.appendingPathComponent("A", isDirectory: true)
        let secondData = root.appendingPathComponent("B", isDirectory: true)
        let real = SingleInstanceLockPath.url(applicationSupportRoot: support, overrideDir: nil)
        let firstPath = SingleInstanceLockPath.url(applicationSupportRoot: support, overrideDir: firstData)
        let secondPath = SingleInstanceLockPath.url(applicationSupportRoot: support, overrideDir: secondData)

        XCTAssertEqual(real, support.appendingPathComponent("ShakeBoard.lock"))
        XCTAssertEqual(firstPath, firstData.appendingPathComponent(".shakeboard.lock"))
        XCTAssertEqual(secondPath, secondData.appendingPathComponent(".shakeboard.lock"))
        XCTAssertFalse(real.path.contains("/ShakeBoard/"))
        XCTAssertFalse(real.path.contains("/Perch/"))

        let first = acquired(ProcessLock.acquire(at: firstPath))
        let second = acquired(ProcessLock.acquire(at: secondPath))
        let installed = acquired(ProcessLock.acquire(at: real))
        XCTAssertNotNil(first); XCTAssertNotNil(second); XCTAssertNotNil(installed)
        assertContended(ProcessLock.acquire(at: firstPath))
        XCTAssertEqual(try info(firstData).st_mode & mode_t(0o777), mode_t(0o700))
    }

    func testProcessLockCreatesIntermediateFoldersAndRejectsRegularFileIntermediate() throws {
        let finalFolder = root.appendingPathComponent("one/two", isDirectory: true)
        let lock = acquired(ProcessLock.acquire(at: finalFolder.appendingPathComponent("lock")))
        XCTAssertNotNil(lock)
        XCTAssertEqual(try info(finalFolder).st_mode & mode_t(0o777), mode_t(0o700))

        let file = root.appendingPathComponent("file")
        try Data().write(to: file)
        guard case .failed(let reason) = ProcessLock.acquire(
            at: file.appendingPathComponent("child/lock")
        ) else {
            return XCTFail("regular-file intermediate must fail")
        }
        XCTAssertFalse(reason.isEmpty)
    }

    func testSymlinkedLockFailsWithoutChangingOrLockingTarget() throws {
        let target = root.appendingPathComponent("target")
        let path = root.appendingPathComponent("lock")
        try Data("unchanged".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: path, withDestinationURL: target)
        guard case .failed(let reason) = ProcessLock.acquire(at: path) else {
            return XCTFail("symlink must fail")
        }
        XCTAssertFalse(reason.isEmpty)
        XCTAssertEqual(try Data(contentsOf: target), Data("unchanged".utf8))
        let fd = open(target.path, O_RDWR | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { if fd >= 0 { close(fd) } }
        XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)

        let dangling = root.appendingPathComponent("dangling")
        let missing = root.appendingPathComponent("missing")
        try FileManager.default.createSymbolicLink(at: dangling, withDestinationURL: missing)
        guard case .failed = ProcessLock.acquire(at: dangling) else { return XCTFail("dangling symlink must fail") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
    }

    func testHardLinkedLockFailsWithoutChangingOtherLinkBytesOrMode() throws {
        let target = root.appendingPathComponent("target")
        let path = root.appendingPathComponent("lock")
        let expected = Data("unchanged".utf8)
        try expected.write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        XCTAssertEqual(Darwin.link(target.path, path.path), 0)
        XCTAssertEqual(try info(target).st_nlink, 2)

        guard case .failed(let reason) = ProcessLock.acquire(at: path) else {
            return XCTFail("hard-linked lock must fail")
        }

        XCTAssertEqual(reason, "the lock file has more than one link")
        XCTAssertEqual(try Data(contentsOf: target), expected)
        XCTAssertEqual(try info(target).st_mode & mode_t(0o777), mode_t(0o644))
    }

    func testUnwritableAndNonDirectoryParentsFailWithoutReportingContention() throws {
        if getuid() == 0 { throw XCTSkip("root bypasses directory write permissions") }
        let blocked = root.appendingPathComponent("blocked", isDirectory: true)
        try FileManager.default.createDirectory(at: blocked, withIntermediateDirectories: false)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: blocked.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: blocked.path) }
        guard case .failed(let reason) = ProcessLock.acquire(at: blocked.appendingPathComponent("lock")) else {
            return XCTFail("unwritable directory must fail")
        }
        XCTAssertFalse(reason.isEmpty)

        let fileParent = root.appendingPathComponent("file-parent")
        try Data().write(to: fileParent)
        guard case .failed(let secondReason) = ProcessLock.acquire(at: fileParent.appendingPathComponent("lock")) else {
            return XCTFail("regular-file parent must fail")
        }
        XCTAssertFalse(secondReason.isEmpty)
    }

    func testLockFileHygieneAndNonRegularPathFailure() throws {
        let fresh = root.appendingPathComponent("fresh")
        let first = acquired(ProcessLock.acquire(at: fresh))
        XCTAssertNotNil(first)
        let freshInfo = try info(fresh)
        XCTAssertEqual(freshInfo.st_mode & mode_t(S_IFMT), mode_t(S_IFREG))
        XCTAssertEqual(freshInfo.st_uid, getuid())
        XCTAssertEqual(freshInfo.st_mode & mode_t(0o777), mode_t(0o600))

        let existing = root.appendingPathComponent("existing")
        try Data().write(to: existing)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: existing.path)
        XCTAssertNotNil(acquired(ProcessLock.acquire(at: existing)))
        XCTAssertEqual(try info(existing).st_mode & mode_t(0o777), mode_t(0o600))

        let directory = root.appendingPathComponent("directory", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        guard case .failed = ProcessLock.acquire(at: directory) else { return XCTFail("directory lock path must fail") }
    }

    func testReplacementBetweenOpenAndFlockRetriesAndOwnsNewInode() throws {
        let path = root.appendingPathComponent("lock")
        var openedInode: ino_t?
        let lock = acquired(ProcessLock.acquire(at: path, afterOpen: { descriptor in
            var opened = stat()
            XCTAssertEqual(fstat(descriptor, &opened), 0)
            openedInode = opened.st_ino
            XCTAssertEqual(unlink(path.path), 0)
        }))
        XCTAssertNotNil(lock)
        let diskInfo = try info(path)
        XCTAssertNotEqual(openedInode, diskInfo.st_ino)
        assertContended(ProcessLock.acquire(at: path))
    }

    func testOwnerInfoRoundTripsAndMalformedTextDoesNotAffectLockState() throws {
        let path = root.appendingPathComponent("lock")
        let expected = ProcessLock.OwnerInfo(processIdentifier: getpid(), bundleURL: root.appendingPathComponent("ShakeBoard.app"))
        let lock = acquired(ProcessLock.acquire(at: path, owner: expected))
        XCTAssertNotNil(lock)
        XCTAssertEqual(ProcessLock.ownerInfo(at: path), expected)
        assertContended(ProcessLock.acquire(at: path))

        _ = lock.map { _ in }
        for text in ["", "garbage", "123\n"] {
            let malformed = root.appendingPathComponent("malformed-\(UUID().uuidString)")
            try Data(text.utf8).write(to: malformed)
            XCTAssertNil(ProcessLock.ownerInfo(at: malformed))
            let malformedLock = acquired(ProcessLock.acquire(at: malformed))
            XCTAssertNotNil(malformedLock)
            assertContended(ProcessLock.acquire(at: malformed))
        }
    }

    func testWaitPolicyPollsAtFiftyMillisecondsUntilReleaseOrThreeSecondCap() {
        var time: TimeInterval = 0
        var polls = 0
        let lock = ProcessLock.waitForLock(
            tryAcquire: {
                polls += 1
                return time >= 1.2 ? .acquired(ProcessLock.acquireForTesting(at: self.root)) : .contended
            },
            sleep: { time += $0 }, now: { time }
        )
        if case .acquired = lock {} else { XCTFail("expected eventual acquire") }
        XCTAssertEqual(time, 1.2, accuracy: 0.051)
        XCTAssertGreaterThan(polls, 20)

        time = 0; polls = 0
        let contended = ProcessLock.waitForLock(
            tryAcquire: { polls += 1; return .contended },
            sleep: { time += $0 }, now: { time }
        )
        assertContended(contended)
        XCTAssertEqual(time, 3, accuracy: 0.051)
        XCTAssertGreaterThanOrEqual(polls, 60)
        XCTAssertLessThanOrEqual(polls, 62)

        time = 0; polls = 0
        let failed = ProcessLock.waitForLock(
            tryAcquire: { polls += 1; return .failed("no flock") },
            sleep: { time += $0 }, now: { time }
        )
        guard case .failed(let reason) = failed else { return XCTFail("expected failure") }
        XCTAssertEqual(reason, "no flock")
        XCTAssertEqual(polls, 1)
        XCTAssertEqual(time, 0)
    }

    func testLaunchSeamOrdersLockBeforeEveryGuardedStepAndSourceKeepsItFirst() throws {
        var log: [String] = []
        _ = SingleInstanceLaunch.begin(
            isRunningUnitTests: false,
            acquire: { log.append("lock"); return .failed("test") },
            guardedBody: {
                log += ["migration", "preferences", "model load", "URL handler registration",
                        "temp sweeps", "AI socket start"]
            }
        )
        XCTAssertEqual(log.first, "lock")

        let source = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/ShakeBoard/PerchApp.swift")
        let text = try String(contentsOf: source, encoding: .utf8)
        let start = try XCTUnwrap(text.range(of: "func applicationWillFinishLaunching"))
        let end = try XCTUnwrap(text.range(of: "func applicationDidFinishLaunching", range: start.upperBound..<text.endIndex))
        let body = String(text[start.lowerBound..<end.lowerBound])
        let lockCall = try XCTUnwrap(body.range(of: "SingleInstanceLaunch.begin"))
        for marker in ["PerchMigration(", "model.load()", "setEventHandler"] {
            let range = try XCTUnwrap(body.range(of: marker))
            XCTAssertLessThan(lockCall.lowerBound, range.lowerBound)
        }
    }

    func testDuplicateForwardsShareWithoutShowingGracesThenTerminatesOnce() {
        let owner = copy(pid: 22, path: root.appendingPathComponent("Owner.app"))
        var forwarded = 0
        var completions: [(Result<Void, Error>) -> Void] = []
        var shown = 0
        var terminated = 0
        var time: TimeInterval = 0
        var completionTime: TimeInterval?
        var terminationTime: TimeInterval?
        var order: [String] = []
        let coordinator = DuplicateLaunchCoordinator(
            owner: owner, isLoginLaunch: { false },
            forward: { _, _, done in
                forwarded += 1
                completions.append { result in
                    completionTime = time
                    order.append("complete")
                    done(result)
                }
            },
            showOwner: { _, done in shown += 1; done(.success(())) },
            terminate: {
                terminated += 1
                terminationTime = time
                order.append("terminate")
            },
            sleep: { time += $0; completions.forEach { $0(.success(())) }; completions.removeAll() },
            now: { time }
        )
        coordinator.finish(urls: [URL(string: "shakeboard://add?dir=/tmp/one")!])
        XCTAssertEqual(forwarded, 1)
        XCTAssertEqual(shown, 0)
        XCTAssertEqual(terminated, 1)
        XCTAssertTrue(completions.isEmpty)
        XCTAssertEqual(order, ["complete", "terminate"])
        let grace = (terminationTime ?? 0) - (completionTime ?? 0)
        XCTAssertGreaterThanOrEqual(grace, 0.25 - 0.0001)
        XCTAssertLessThanOrEqual(grace, 0.25 + 0.051)

        var guarded = 0
        let result = SingleInstanceLaunch.begin(
            isRunningUnitTests: false, acquire: { .contended }, owner: { owner }, guardedBody: { guarded += 1 }
        )
        if case .duplicate = result {} else { XCTFail("expected duplicate") }
        XCTAssertEqual(guarded, 0)
    }

    func testDuplicateWithNonShakeBoardURLShowsWithoutForwardingOrGrace() {
        let owner = copy(pid: 22, path: root.appendingPathComponent("Owner.app"))
        var forwarded = 0
        var shown = 0
        var terminated = 0
        DuplicateLaunchCoordinator(
            owner: owner, isLoginLaunch: { false },
            forward: { _, _, _ in forwarded += 1 },
            showOwner: { _, done in shown += 1; done(.success(())) },
            terminate: { terminated += 1 },
            sleep: { _ in XCTFail("an immediate show must not sleep") }, now: { 0 }
        ).finish(urls: [URL(string: "https://example.com/x")!])
        XCTAssertEqual(forwarded, 0)
        XCTAssertEqual(shown, 1)
        XCTAssertEqual(terminated, 1)
    }

    func testDuplicateWithoutURLsShowsWithoutGrace() {
        let owner = copy(pid: 22, path: root.appendingPathComponent("Owner.app"))
        var shown = 0
        var terminated = 0
        DuplicateLaunchCoordinator(
            owner: owner, isLoginLaunch: { false },
            forward: { _, _, _ in XCTFail("there is no URL to forward") },
            showOwner: { _, done in shown += 1; done(.success(())) },
            terminate: { terminated += 1 },
            sleep: { _ in XCTFail("an immediate show must not sleep") }, now: { 0 }
        ).finish(urls: [])
        XCTAssertEqual(shown, 1)
        XCTAssertEqual(terminated, 1)
    }

    func testDuplicateWithMixedURLsForwardsOnlyShareWithoutShowing() {
        let owner = copy(pid: 22, path: root.appendingPathComponent("Owner.app"))
        let share = URL(string: "shakeboard://add?dir=/tmp/mixed")!
        var forwarded: [URL] = []
        var shown = 0
        DuplicateLaunchCoordinator(
            owner: owner, isLoginLaunch: { false },
            forward: { url, _, done in forwarded.append(url); done(.failure(POSIXError(.EIO))) },
            showOwner: { _, done in shown += 1; done(.success(())) },
            terminate: {}, sleep: { _ in XCTFail("a failed forward must not grace") }, now: { 0 },
            logger: { _ in }
        ).finish(urls: [URL(string: "https://example.com/x")!, share])
        XCTAssertEqual(forwarded, [share])
        XCTAssertEqual(shown, 0)
    }

    func testFailedForwardDoesNotShowOrGraceAndStillTerminates() {
        let owner = copy(pid: 22, path: root.appendingPathComponent("Owner.app"))
        var shown = 0
        var terminated = 0
        var logs: [String] = []
        DuplicateLaunchCoordinator(
            owner: owner, isLoginLaunch: { false },
            forward: { _, _, done in done(.failure(POSIXError(.EIO))) },
            showOwner: { _, done in shown += 1; done(.success(())) },
            terminate: { terminated += 1 },
            sleep: { _ in XCTFail("a failed forward must not grace") }, now: { 0 },
            logger: { logs.append($0) }
        ).finish(urls: [URL(string: "shakeboard://add?dir=/tmp/failure")!])
        XCTAssertEqual(shown, 0)
        XCTAssertEqual(terminated, 1)
        XCTAssertTrue(logs.contains { $0.contains("couldn't forward a share URL") })
    }

    func testForwardThatNeverCompletesDoesNotShowOrGracePastTheCap() {
        let owner = copy(pid: 22, path: root.appendingPathComponent("Owner.app"))
        var shown = 0
        var terminated = 0
        var time: TimeInterval = 0
        var logs: [String] = []
        DuplicateLaunchCoordinator(
            owner: owner, isLoginLaunch: { false },
            forward: { _, _, _ in },
            showOwner: { _, done in shown += 1; done(.success(())) },
            terminate: { terminated += 1 },
            sleep: { time += $0 }, now: { time }, logger: { logs.append($0) }
        ).finish(urls: [URL(string: "shakeboard://add?dir=/tmp/timeout")!])
        XCTAssertEqual(shown, 0)
        XCTAssertEqual(terminated, 1)
        XCTAssertEqual(time, 3, accuracy: 0.051)
        XCTAssertTrue(logs.contains { $0.contains("timed out") && $0.contains("forwarding") })
    }

    func testLoginDuplicateWithSuccessfulForwardGracesBeforeTerminating() {
        let owner = copy(pid: 22, path: root.appendingPathComponent("Owner.app"))
        var forwarded = 0
        var shown = 0
        var time: TimeInterval = 0
        var completion: ((Result<Void, Error>) -> Void)?
        var completionTime: TimeInterval?
        var terminationTime: TimeInterval?
        DuplicateLaunchCoordinator(
            owner: owner, isLoginLaunch: { true },
            forward: { _, _, done in
                forwarded += 1
                completion = { result in completionTime = time; done(result) }
            },
            showOwner: { _, _ in shown += 1 },
            terminate: { terminationTime = time },
            sleep: { interval in
                time += interval
                completion?(.success(()))
                completion = nil
            },
            now: { time }
        ).finish(urls: [URL(string: "shakeboard://add?dir=/tmp/login")!])
        XCTAssertEqual(forwarded, 1)
        XCTAssertEqual(shown, 0)
        let grace = (terminationTime ?? 0) - (completionTime ?? 0)
        XCTAssertGreaterThanOrEqual(grace, 0.25 - 0.0001)
        XCTAssertLessThanOrEqual(grace, 0.25 + 0.051)
    }

    func testLoginDuplicateForwardsButDoesNotShowAndTimeoutStillTerminates() {
        let owner = copy(pid: 22, path: root.appendingPathComponent("Owner.app"))
        var forwards = 0
        var shows = 0
        var terminates = 0
        var time: TimeInterval = 0
        DuplicateLaunchCoordinator(
            owner: owner, isLoginLaunch: { true },
            forward: { _, _, _ in forwards += 1 },
            showOwner: { _, _ in shows += 1 }, terminate: { terminates += 1 },
            sleep: { time += $0 }, now: { time }
        ).finish(urls: [URL(string: "shakeboard://add?dir=/tmp/two")!])
        XCTAssertEqual(forwards, 1)
        XCTAssertEqual(shows, 0)
        XCTAssertEqual(terminates, 1)
        XCTAssertGreaterThanOrEqual(time, 3)
    }

    func testTerminateWaitsForTheShowRequestCompletion() {
        let owner = copy(pid: 22, path: root.appendingPathComponent("Owner.app"))
        var showCompletion: ((Result<Void, Error>) -> Void)?
        var terminates = 0
        var time: TimeInterval = 0
        DuplicateLaunchCoordinator(
            owner: owner, isLoginLaunch: { false },
            forward: { _, _, done in done(.success(())) },
            showOwner: { _, done in showCompletion = done },
            terminate: { terminates += 1 },
            sleep: { interval in
                XCTAssertEqual(terminates, 0)
                time += interval
                showCompletion?(.success(()))
                showCompletion = nil
            },
            now: { time }
        ).finish(urls: [])
        XCTAssertEqual(terminates, 1)
        XCTAssertNil(showCompletion)
    }

    func testShowRequestThatNeverCompletesStillTerminatesAtTheCap() {
        let owner = copy(pid: 22, path: root.appendingPathComponent("Owner.app"))
        var terminates = 0
        var time: TimeInterval = 0
        var logs: [String] = []
        DuplicateLaunchCoordinator(
            owner: owner, isLoginLaunch: { false },
            forward: { _, _, done in done(.success(())) },
            showOwner: { _, _ in },
            terminate: { terminates += 1 },
            sleep: { time += $0 }, now: { time }, logger: { logs.append($0) }
        ).finish(urls: [])
        XCTAssertEqual(time, 3, accuracy: 0.051)
        XCTAssertEqual(terminates, 1)
        XCTAssertTrue(logs.contains { $0.contains("timed out") && $0.contains("show") })
    }

    func testShowFailureIsLoggedAndStillTerminatesOnce() {
        let owner = copy(pid: 22, path: root.appendingPathComponent("Owner.app"))
        var terminates = 0
        var logs: [String] = []
        DuplicateLaunchCoordinator(
            owner: owner, isLoginLaunch: { false },
            forward: { _, _, done in done(.success(())) },
            showOwner: { _, done in done(.failure(POSIXError(.EIO))) },
            terminate: { terminates += 1 },
            sleep: { _ in XCTFail("completed show must not wait") }, now: { 0 },
            logger: { logs.append($0) }
        ).finish(urls: [])
        XCTAssertEqual(terminates, 1)
        XCTAssertTrue(logs.contains { $0.contains("couldn't show the owner") })
    }

    func testNonContentionFailureRunsGuardedBodyAndRetainsReasonForSettings() {
        var steps = 0
        let result = SingleInstanceLaunch.begin(
            isRunningUnitTests: false,
            acquire: { .failed("read-only home") },
            owner: { XCTFail("failure must not seek an owner"); return nil },
            guardedBody: { steps += 1 }
        )
        guard case .unguarded(let reason) = result else { return XCTFail("expected unguarded") }
        XCTAssertEqual(reason, "read-only home")
        XCTAssertEqual(steps, 1)
    }

    func testDuplicateForwardsOnlyShakeBoardURLWithoutTouchingHandoff() throws {
        let ownerURL = root.appendingPathComponent("Owner.app")
        let owner = copy(pid: 22, path: ownerURL)
        let handoff = root.appendingPathComponent("ShakeBoardHandoff-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: handoff, withIntermediateDirectories: false)
        let payload = handoff.appendingPathComponent("keep.txt")
        try Data("keep".utf8).write(to: payload)
        let share = URL(string: "shakeboard://add?dir=\(handoff.path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!)")!
        let other = URL(string: "https://example.com")!
        var observed: [(URL, URL)] = []
        var terminated = 0
        DuplicateLaunchCoordinator(
            owner: owner, isLoginLaunch: { false },
            forward: { url, target, done in observed.append((url, target)); done(.failure(POSIXError(.EIO))) },
            showOwner: { _, done in done(.success(())) }, terminate: { terminated += 1 },
            sleep: { _ in }, now: { 0 }
        ).finish(urls: [share, other])
        XCTAssertEqual(observed.count, 1)
        XCTAssertEqual(observed.first?.0.absoluteString, share.absoluteString)
        XCTAssertEqual(observed.first?.1, ownerURL)
        XCTAssertEqual(try String(contentsOf: payload, encoding: .utf8), "keep")
        XCTAssertEqual(terminated, 1)

        DuplicateLaunchCoordinator(
            owner: nil, isLoginLaunch: { false }, forward: { _, _, _ in XCTFail("no owner") },
            showOwner: { _, _ in XCTFail("no owner") }, terminate: { terminated += 1 },
            sleep: { _ in }, now: { 0 }
        ).finish(urls: [share])
        XCTAssertTrue(FileManager.default.fileExists(atPath: payload.path))
        XCTAssertEqual(terminated, 2)
    }

    func testUnitTestHostNeverAcquiresAndHelperTargetsDoNotReferenceLock() throws {
        var acquired = 0
        var body = 0
        let result = SingleInstanceLaunch.begin(
            isRunningUnitTests: true,
            acquire: { acquired += 1; return .failed("must not run") },
            guardedBody: { body += 1 }
        )
        if case .unitTest = result {} else { XCTFail("expected unit-test decision") }
        XCTAssertEqual(acquired, 0)
        XCTAssertEqual(body, 0)

        let repository = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for relative in ["Sources/ShakeBoardMCP", "Sources/Shared"] {
            let dir = repository.appendingPathComponent(relative)
            let files = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "swift" }
            for file in files {
                let text = try String(contentsOf: file, encoding: .utf8)
                XCTAssertFalse(text.contains("ProcessLock"), file.path)
                XCTAssertFalse(text.contains("ShakeBoard.lock"), file.path)
            }
        }
    }

    func testOwnerDiscoveryUsesVerifiedLockPIDOrSoleOtherCopy() {
        let lockCopy = copy(pid: 8, path: root.appendingPathComponent("Lock.app"), date: Date(timeIntervalSince1970: 10))
        let early = copy(pid: 9, path: root.appendingPathComponent("Early.app"), date: Date(timeIntervalSince1970: 1))
        let late = copy(pid: 10, path: root.appendingPathComponent("Late.app"), date: Date(timeIntervalSince1970: 2))
        let info = ProcessLock.OwnerInfo(processIdentifier: 8, bundleURL: lockCopy.bundleURL)
        XCTAssertEqual(SingleInstanceOwnerDiscovery.owner(
            lockInfo: info, bundleIdentifier: PerchID.appBundleID,
            process: { $0 == 8 ? lockCopy : nil }, runningCopies: { [late, early] }
        ), lockCopy)

        let other = SingleInstanceRunningCopy(processIdentifier: 8, bundleIdentifier: "other.app",
                                              bundleURL: lockCopy.bundleURL, launchDate: lockCopy.launchDate)
        XCTAssertEqual(SingleInstanceOwnerDiscovery.owner(
            lockInfo: info, bundleIdentifier: PerchID.appBundleID,
            process: { _ in other }, runningCopies: { [late] }
        ), late)
        XCTAssertNil(SingleInstanceOwnerDiscovery.owner(
            lockInfo: info, bundleIdentifier: PerchID.appBundleID,
            process: { _ in other }, runningCopies: { [late, early] }
        ))
        XCTAssertNil(SingleInstanceOwnerDiscovery.owner(
            lockInfo: nil, bundleIdentifier: PerchID.appBundleID,
            process: { _ in nil }, runningCopies: { [] }
        ))
    }

    func testSingleInstanceFailureCreatesGeneralSettingsAlertAndGearAttention() {
        var input = SettingsAlerts.Inputs()
        input.singleInstanceFailure = "flock is unsupported"
        let alerts = SettingsAlerts.compute(input)
        XCTAssertEqual(alerts.count, 1)
        XCTAssertEqual(alerts.first?.id, "single-instance")
        XCTAssertEqual(alerts.first?.section, .general)
        XCTAssertTrue(alerts.first?.text.contains("flock is unsupported") == true)
        XCTAssertTrue(SettingsAlerts.needsAttention(alerts))
        input.singleInstanceFailure = nil
        XCTAssertFalse(SettingsAlerts.compute(input).contains { $0.id == "single-instance" })
    }

    private func copy(pid: pid_t, path: URL, date: Date? = nil) -> SingleInstanceRunningCopy {
        SingleInstanceRunningCopy(processIdentifier: pid, bundleIdentifier: PerchID.appBundleID,
                                  bundleURL: path, launchDate: date)
    }
}

private extension ProcessLock {
    static func acquireForTesting(at directory: URL) -> ProcessLock {
        if case .acquired(let lock) = acquire(at: directory.appendingPathComponent("wait-lock")) { return lock }
        fatalError("phase-one acquire stub unexpectedly failed")
    }
}
