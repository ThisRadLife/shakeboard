//
//  SingleInstance.swift
//  ShakeBoard -- one running copy per data folder.
//

import AppKit
import Darwin
import Foundation

enum SingleInstanceLockPath {
    static func url(applicationSupportRoot: URL, overrideDir: URL?) -> URL {
        if let overrideDir {
            return overrideDir.appendingPathComponent(".shakeboard.lock")
        }
        return applicationSupportRoot.appendingPathComponent("ShakeBoard.lock")
    }
}

final class ProcessLock {
    struct OwnerInfo: Equatable {
        let processIdentifier: pid_t
        let bundleURL: URL
    }

    enum AcquireResult {
        case acquired(ProcessLock)
        case contended
        case failed(String)
    }

    let path: URL
    let descriptor: Int32

    private init(path: URL, descriptor: Int32) {
        self.path = path
        self.descriptor = descriptor
    }

    deinit {
        if descriptor >= 0 { close(descriptor) }
    }

    static func acquire(
        at path: URL,
        owner: OwnerInfo = OwnerInfo(processIdentifier: getpid(), bundleURL: Bundle.main.bundleURL),
        afterOpen: (Int32) -> Void = { _ in }
    ) -> AcquireResult {
        let parent = path.deletingLastPathComponent()
        let ancestors = parent.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: ancestors, withIntermediateDirectories: true)
        } catch {
            return .failed("couldn't create the lock folder: \(error.localizedDescription)")
        }
        var parentInfo = stat()
        if lstat(parent.path, &parentInfo) != 0 {
            let code = errno
            guard code == ENOENT, mkdir(parent.path, mode_t(0o700)) == 0,
                  chmod(parent.path, mode_t(0o700)) == 0 else {
                return .failed("couldn't create the lock folder: \(errorText(code == ENOENT ? errno : code))")
            }
        }

        for attempt in 0..<3 {
            let descriptor = open(path.path, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, mode_t(0o600))
            guard descriptor >= 0 else {
                return .failed("couldn't open the lock file: \(errorText(errno))")
            }

            var opened = stat()
            guard fstat(descriptor, &opened) == 0 else {
                let code = errno
                close(descriptor)
                return .failed("couldn't inspect the lock file: \(errorText(code))")
            }
            guard opened.st_nlink == 1 else {
                close(descriptor)
                return .failed("the lock file has more than one link")
            }
            guard opened.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
                close(descriptor)
                return .failed("the lock path is not a regular file")
            }
            guard opened.st_uid == getuid() else {
                close(descriptor)
                return .failed("the lock file is owned by another user")
            }
            if opened.st_mode & mode_t(0o7777) != mode_t(0o600),
               fchmod(descriptor, mode_t(0o600)) != 0 {
                let code = errno
                close(descriptor)
                return .failed("couldn't secure the lock file: \(errorText(code))")
            }

            if attempt == 0 { afterOpen(descriptor) }
            while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
                let code = errno
                if code == EINTR { continue }
                close(descriptor)
                if code == EWOULDBLOCK || code == EAGAIN { return .contended }
                return .failed("couldn't lock the lock file: \(errorText(code))")
            }

            var locked = stat()
            var onDisk = stat()
            guard fstat(descriptor, &locked) == 0 else {
                let code = errno
                close(descriptor)
                return .failed("couldn't re-inspect the locked file: \(errorText(code))")
            }
            let diskResult = lstat(path.path, &onDisk)
            if diskResult == 0, locked.st_dev == onDisk.st_dev, locked.st_ino == onDisk.st_ino {
                guard locked.st_nlink == 1 else {
                    close(descriptor)
                    return .failed("the lock file has more than one link")
                }
                writeOwner(owner, to: descriptor)
                return .acquired(ProcessLock(path: path, descriptor: descriptor))
            }
            let diskError = errno
            close(descriptor)
            if diskResult != 0 && diskError != ENOENT {
                return .failed("couldn't re-inspect the lock path: \(errorText(diskError))")
            }
        }
        return .failed("the lock file kept being replaced while ShakeBoard opened it")
    }

    static func ownerInfo(at path: URL) -> OwnerInfo? {
        let descriptor = open(path.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
        guard descriptor >= 0 else { return nil }
        defer { close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0,
              info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG),
              info.st_uid == getuid(), info.st_size >= 0, info.st_size <= 4096 else { return nil }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        var offset = 0
        while offset < bytes.count {
            let count = bytes.withUnsafeMutableBytes { raw in
                pread(descriptor, raw.baseAddress?.advanced(by: offset), raw.count - offset, off_t(offset))
            }
            if count > 0 { offset += count; continue }
            if count < 0 && errno == EINTR { continue }
            return nil
        }
        guard let text = String(bytes: bytes, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
        guard lines.count == 3, lines[2].isEmpty,
              let processIdentifier = pid_t(lines[0]), processIdentifier > 0,
              !lines[1].isEmpty, lines[1].first == "/" else { return nil }
        return OwnerInfo(processIdentifier: processIdentifier,
                         bundleURL: URL(fileURLWithPath: String(lines[1])))
    }

    static func waitForLock(
        tryAcquire: () -> ProcessLock.AcquireResult,
        sleep: (TimeInterval) -> Void,
        now: () -> TimeInterval,
        timeout: TimeInterval = ProcessLockWait.timeout
    ) -> ProcessLock.AcquireResult {
        let deadline = now() + timeout
        while true {
            let result = tryAcquire()
            switch result {
            case .acquired, .failed:
                return result
            case .contended:
                let remaining = deadline - now()
                guard remaining > 0 else { return .contended }
                sleep(min(ProcessLockWait.pollInterval, remaining))
            }
        }
    }

    private static func writeOwner(_ owner: OwnerInfo, to descriptor: Int32) {
        let bytes = Array("\(owner.processIdentifier)\n\(owner.bundleURL.path)\n".utf8)
        guard ftruncate(descriptor, 0) == 0 else { return }
        var offset = 0
        bytes.withUnsafeBytes { raw in
            while offset < raw.count {
                let count = pwrite(descriptor, raw.baseAddress?.advanced(by: offset), raw.count - offset, off_t(offset))
                if count > 0 { offset += count; continue }
                if count < 0 && errno == EINTR { continue }
                break
            }
        }
    }

    private static func errorText(_ code: Int32) -> String {
        String(cString: strerror(code))
    }
}

enum ProcessLockWait {
    static let pollInterval: TimeInterval = 0.05
    static let timeout: TimeInterval = 3
}

struct SingleInstanceRunningCopy: Equatable {
    let processIdentifier: pid_t
    let bundleIdentifier: String
    let bundleURL: URL
    let launchDate: Date?
}

enum SingleInstanceOwnerDiscovery {
    static func owner(
        lockInfo: ProcessLock.OwnerInfo?,
        bundleIdentifier: String,
        process: (pid_t) -> SingleInstanceRunningCopy?,
        runningCopies: () -> [SingleInstanceRunningCopy]
    ) -> SingleInstanceRunningCopy? {
        if let lockInfo,
           let candidate = process(lockInfo.processIdentifier),
           candidate.bundleIdentifier == bundleIdentifier {
            return candidate
        }
        let candidates = runningCopies()
            .filter { $0.bundleIdentifier == bundleIdentifier && $0.processIdentifier != getpid() }
        return candidates.count == 1 ? candidates[0] : nil
    }
}

enum SingleInstanceLaunch {
    enum Decision {
        case unitTest
        case acquired(ProcessLock)
        case duplicate(SingleInstanceRunningCopy?)
        case unguarded(String)
    }

    static func begin(
        isRunningUnitTests: Bool,
        acquire: () -> ProcessLock.AcquireResult,
        owner: () -> SingleInstanceRunningCopy? = { nil },
        guardedBody: () -> Void
    ) -> Decision {
        guard !isRunningUnitTests else { return .unitTest }
        switch acquire() {
        case .acquired(let lock):
            guardedBody()
            return .acquired(lock)
        case .contended: return .duplicate(owner())
        case .failed(let reason):
            guardedBody()
            return .unguarded(reason)
        }
    }
}

final class DuplicateLaunchCoordinator {
    typealias Forward = (_ url: URL, _ ownerBundleURL: URL,
                         _ completion: @escaping (Result<Void, Error>) -> Void) -> Void
    typealias ShowOwner = (_ ownerBundleURL: URL,
                           _ completion: @escaping (Result<Void, Error>) -> Void) -> Void

    static let forwardGrace: TimeInterval = 0.25

    private let owner: SingleInstanceRunningCopy?
    private let isLoginLaunch: () -> Bool
    private let forward: Forward
    private let showOwner: ShowOwner
    private let terminate: () -> Void
    private let sleep: (TimeInterval) -> Void
    private let now: () -> TimeInterval
    private let logger: (String) -> Void

    init(
        owner: SingleInstanceRunningCopy?,
        isLoginLaunch: @escaping () -> Bool,
        forward: @escaping Forward,
        showOwner: @escaping ShowOwner,
        terminate: @escaping () -> Void,
        sleep: @escaping (TimeInterval) -> Void,
        now: @escaping () -> TimeInterval,
        logger: @escaping (String) -> Void = { NSLog("%@", $0) }
    ) {
        self.owner = owner
        self.isLoginLaunch = isLoginLaunch
        self.forward = forward
        self.showOwner = showOwner
        self.terminate = terminate
        self.sleep = sleep
        self.now = now
        self.logger = logger
    }

    func finish(urls: [URL], timeout: TimeInterval = 3) {
        let deadline = now() + timeout
        let shareURLs = urls.filter { $0.scheme?.lowercased() == PerchID.scheme }
        guard let owner else {
            if urls.contains(where: { $0.scheme?.lowercased() == PerchID.scheme }) {
                logger("ShakeBoard duplicate launch: couldn't identify the owner; leaving the share handoff untouched")
            }
            terminate()
            return
        }

        let state = PendingState()
        for url in shareURLs {
            state.addForward()
            forward(url, owner.bundleURL) { [logger] result in
                let succeeded: Bool
                switch result {
                case .success:
                    succeeded = true
                case .failure(let error):
                    succeeded = false
                    logger("ShakeBoard duplicate launch: couldn't forward a share URL: \(error)")
                }
                state.completeForward(succeeded: succeeded)
            }
        }
        if !isLoginLaunch() && shareURLs.isEmpty {
            state.addShow()
            showOwner(owner.bundleURL) { [logger] result in
                if case .failure(let error) = result {
                    logger("ShakeBoard duplicate launch: couldn't show the owner: \(error)")
                }
                state.completeShow()
            }
        }

        while state.hasPending {
            let remaining = deadline - now()
            guard remaining > 0 else {
                let pending = state.pending
                if pending.forwards > 0 {
                    logger("ShakeBoard duplicate launch: timed out forwarding share URLs; leaving handoffs untouched")
                }
                if pending.show {
                    logger("ShakeBoard duplicate launch: timed out waiting for the show request")
                }
                break
            }
            sleep(min(ProcessLockWait.pollInterval, remaining))
        }
        if state.didForwardSucceed {
            // Forward completion is not delivery; the URL reaches the owner a few ms later, as the old show step allowed.
            let graceEnd = min(now() + Self.forwardGrace, deadline)
            while now() < graceEnd {
                sleep(min(ProcessLockWait.pollInterval, graceEnd - now()))
            }
        }
        terminate()
    }

    private final class PendingState {
        private let lock = NSLock()
        private var forwardCount = 0
        private var forwardSucceeded = false
        private var showPending = false

        var hasPending: Bool {
            lock.lock(); defer { lock.unlock() }
            return forwardCount > 0 || showPending
        }
        var pending: (forwards: Int, show: Bool) {
            lock.lock(); defer { lock.unlock() }
            return (forwardCount, showPending)
        }
        var didForwardSucceed: Bool {
            lock.lock(); defer { lock.unlock() }
            return forwardSucceeded
        }
        func addForward() { lock.lock(); forwardCount += 1; lock.unlock() }
        func completeForward(succeeded: Bool) {
            lock.lock()
            forwardCount = max(0, forwardCount - 1)
            forwardSucceeded = forwardSucceeded || succeeded
            lock.unlock()
        }
        func addShow() { lock.lock(); showPending = true; lock.unlock() }
        func completeShow() { lock.lock(); showPending = false; lock.unlock() }
    }
}

enum SingleInstanceLive {
    static func process(_ pid: pid_t) -> SingleInstanceRunningCopy? {
        guard let application = NSRunningApplication(processIdentifier: pid),
              let bundleIdentifier = application.bundleIdentifier,
              let bundleURL = application.bundleURL else { return nil }
        return SingleInstanceRunningCopy(processIdentifier: pid, bundleIdentifier: bundleIdentifier,
                                         bundleURL: bundleURL, launchDate: application.launchDate)
    }

    static func runningCopies() -> [SingleInstanceRunningCopy] {
        NSWorkspace.shared.runningApplications.compactMap { process($0.processIdentifier) }
    }

    static func forward(_ url: URL, to ownerBundleURL: URL,
                        completion: @escaping (Result<Void, Error>) -> Void) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = false
        NSWorkspace.shared.open([url], withApplicationAt: ownerBundleURL, configuration: configuration) { _, error in
            if let error { completion(.failure(error)) } else { completion(.success(())) }
        }
    }

    static func show(_ ownerBundleURL: URL, completion: @escaping (Result<Void, Error>) -> Void) {
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.createsNewApplicationInstance = false
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: ownerBundleURL, configuration: configuration) { _, error in
            if let error { completion(.failure(error)) } else { completion(.success(())) }
        }
    }
}
