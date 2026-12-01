//
//  AIBridgeSocketProbeTests.swift
//  ShakeBoardTests -- live, stale and replaced AI bridge sockets.
//

import Darwin
import XCTest
@testable import ShakeBoard

final class AIBridgeSocketProbeTests: XCTestCase {
    private var root: URL!
    private var servers: [AIBridgeServer] = []

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/tmp/SBSock-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    override func tearDownWithError() throws {
        servers.forEach { $0.stop() }
        servers.removeAll()
        if FileManager.default.fileExists(atPath: root.path) {
            try FileManager.default.removeItem(at: root)
        }
    }

    private func server(at dir: URL) -> AIBridgeServer {
        let value = AIBridgeServer(
            dir: dir,
            validatePeer: { _ in true },
            handler: { _, _ in MCPBridge.Response(ok: true, text: "ok", code: "ok") }
        )
        servers.append(value)
        return value
    }

    private func info(_ path: String) throws -> stat {
        var value = stat()
        guard lstat(path, &value) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        return value
    }

    private func connectSocket(_ path: String) -> Int32 {
        guard var address = UnixSocket.address(path) else { return -1 }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        if result != 0 { close(fd); return -1 }
        return fd
    }

    private func leaveStaleSocket(at path: String) throws {
        guard var address = UnixSocket.address(path) else { throw POSIXError(.ENAMETOOLONG) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        defer { close(fd) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    private func rawListener(at path: String) throws -> Int32 {
        guard var address = UnixSocket.address(path) else { throw POSIXError(.ENAMETOOLONG) }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        return fd
    }

    func testSecondServerRefusesLiveSocketWithoutReplacingItAndFirstStillAccepts() throws {
        let dir = root.appendingPathComponent("mcp", isDirectory: true)
        let first = server(at: dir)
        try first.start()
        let before = try info(first.socketPath)
        let second = server(at: dir)
        XCTAssertThrowsError(try second.start()) { error in
            guard let startError = error as? AIBridgeServer.StartError,
                  case .alreadyServed = startError else {
                return XCTFail("expected alreadyServed, got \(error)")
            }
        }
        let after = try info(first.socketPath)
        XCTAssertEqual(after.st_dev, before.st_dev)
        XCTAssertEqual(after.st_ino, before.st_ino)
        let client = connectSocket(first.socketPath)
        XCTAssertGreaterThanOrEqual(client, 0)
        if client >= 0 { close(client) }
    }

    func testStaleSocketIsReplacedButFilesDirectoriesAndSymlinksStayOccupied() throws {
        let staleDir = root.appendingPathComponent("stale", isDirectory: true)
        try AIBridgeServer.prepareDir(staleDir)
        let stalePath = staleDir.appendingPathComponent(MCPBridge.socketName).path
        try leaveStaleSocket(at: stalePath)
        let stale = server(at: staleDir)
        try stale.start()
        XCTAssertTrue(stale.isRunning)

        for kind in ["file", "directory", "symlink"] {
            let dir = root.appendingPathComponent(kind, isDirectory: true)
            try AIBridgeServer.prepareDir(dir)
            let path = dir.appendingPathComponent(MCPBridge.socketName)
            switch kind {
            case "file": try Data("keep".utf8).write(to: path)
            case "directory": try FileManager.default.createDirectory(at: path, withIntermediateDirectories: false)
            default:
                let target = root.appendingPathComponent("symlink-target")
                if !FileManager.default.fileExists(atPath: target.path) { try Data("keep".utf8).write(to: target) }
                try FileManager.default.createSymbolicLink(at: path, withDestinationURL: target)
            }
            let candidate = server(at: dir)
            XCTAssertThrowsError(try candidate.start()) { error in
                guard let startError = error as? AIBridgeServer.StartError,
                      case .occupied = startError else {
                    return XCTFail("\(kind) should be occupied, got \(error)")
                }
            }
        }
    }

    func testSocketProbeClassifiesLiveRefusedMissingFullBacklogAndUnexpectedErrors() {
        XCTAssertEqual(UnixSocketLivenessProbe.classify(result: 0, error: 0), .live)
        XCTAssertEqual(UnixSocketLivenessProbe.classify(result: -1, error: ECONNREFUSED), .stale)
        XCTAssertEqual(UnixSocketLivenessProbe.classify(result: -1, error: ENOENT), .missing)
        XCTAssertEqual(UnixSocketLivenessProbe.classify(result: -1, error: EAGAIN), .live)
        XCTAssertEqual(UnixSocketLivenessProbe.classify(result: -1, error: EWOULDBLOCK), .live)
        XCTAssertEqual(UnixSocketLivenessProbe.classify(result: -1, error: EINPROGRESS), .live)
        XCTAssertEqual(UnixSocketLivenessProbe.classify(result: -1, error: EACCES), .unknown(EACCES))
        XCTAssertEqual(UnixSocketLivenessProbe.probe(path: "/tmp/unused", connect: { _ in (-1, EIO) }), .unknown(EIO))
    }

    func testClientThatConnectsAndClosesImmediatelyDoesNotKillTheProcess() throws {
        let dir = root.appendingPathComponent("early-close", isDirectory: true)
        let value = AIBridgeServer(
            dir: dir,
            validatePeer: { _ in false },
            handler: { _, _ in
                XCTFail("a refused peer must not reach the handler")
                return MCPBridge.Response(ok: true, text: "unexpected", code: "unexpected")
            }
        )
        servers.append(value)
        try value.start()

        var earlyClosedConnections = 0
        var attempts = 0
        while earlyClosedConnections < 12 && attempts < 10_000 {
            attempts += 1
            let client = connectSocket(value.socketPath)
            if client >= 0 {
                earlyClosedConnections += 1
                close(client)
            }
        }
        XCTAssertGreaterThanOrEqual(earlyClosedConnections, 12)
        Thread.sleep(forTimeInterval: 0.3)

        XCTAssertTrue(value.isRunning)
        let client = connectSocket(value.socketPath)
        XCTAssertGreaterThanOrEqual(client, 0)
        guard client >= 0 else { return }
        defer { close(client) }
        UnixSocket.setTimeouts(client, seconds: 2)
        let line = UnixSocket.readLine(client, limit: MCPBridge.maxResponseBytes)
        XCTAssertEqual(line.flatMap(MCPBridge.Response.decode)?.code, "peer")
    }

    func testServeRefusesToTouchADescriptorWhoseNoSigpipeFlagCannotBeSet() throws {
        var refusedPair = [Int32](repeating: -1, count: 2)
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &refusedPair), 0)
        defer { refusedPair.forEach { if $0 >= 0 { close($0) } } }
        var refusedValidated = false
        var refusedHandled = false
        let refused = AIBridgeServer(
            dir: root.appendingPathComponent("refused", isDirectory: true),
            validatePeer: { _ in refusedValidated = true; return true },
            setNoSigPipe: { _ in false },
            handler: { _, _ in
                refusedHandled = true
                return MCPBridge.Response(ok: true, text: "unexpected")
            }
        )

        refused.serve(refusedPair[0])

        XCTAssertFalse(refusedValidated)
        XCTAssertFalse(refusedHandled)
        var byte: UInt8 = 0
        errno = 0
        let received = recv(refusedPair[1], &byte, 1, MSG_DONTWAIT)
        let receiveError = errno
        XCTAssertEqual(received, -1)
        XCTAssertTrue(receiveError == EAGAIN || receiveError == EWOULDBLOCK)

        var acceptedPair = [Int32](repeating: -1, count: 2)
        XCTAssertEqual(socketpair(AF_UNIX, SOCK_STREAM, 0, &acceptedPair), 0)
        defer { acceptedPair.forEach { if $0 >= 0 { close($0) } } }
        var acceptedValidated = false
        var acceptedHandled = false
        let accepted = AIBridgeServer(
            dir: root.appendingPathComponent("accepted", isDirectory: true),
            validatePeer: { _ in acceptedValidated = true; return true },
            setNoSigPipe: { _ in true },
            handler: { _, _ in
                acceptedHandled = true
                return MCPBridge.Response(ok: true, text: "ok", code: "ok")
            }
        )
        let request = MCPBridge.Request(
            client: "test",
            clientVersion: "",
            tool: "shakeboard_stats",
            args: [:]
        ).encode()!
        XCTAssertTrue(UnixSocket.writeAll(acceptedPair[1], request))

        accepted.serve(acceptedPair[0])

        XCTAssertTrue(acceptedValidated)
        XCTAssertTrue(acceptedHandled)
        let line = UnixSocket.readLine(acceptedPair[1], limit: MCPBridge.maxResponseBytes)
        XCTAssertEqual(line.flatMap(MCPBridge.Response.decode)?.code, "ok")
    }

    func testProbeStaysConnectedUntilTheServerHasReplied() throws {
        let path = root.appendingPathComponent("delayed.sock").path
        let listener = try rawListener(at: path)
        defer { close(listener) }
        let serverDone = expectation(description: "raw server replied")
        let resultLock = NSLock()
        var noSignalPipeResult: Int32?

        DispatchQueue.global().async {
            var pending = pollfd(fd: listener, events: Int16(POLLIN), revents: 0)
            guard poll(&pending, 1, 1_000) > 0 else {
                serverDone.fulfill()
                return
            }
            Thread.sleep(forTimeInterval: 0.2)
            let client = accept(listener, nil, nil)
            guard client >= 0 else {
                serverDone.fulfill()
                return
            }
            defer { close(client); serverDone.fulfill() }
            var one: Int32 = 1
            let result = setsockopt(
                client,
                SOL_SOCKET,
                SO_NOSIGPIPE,
                &one,
                socklen_t(MemoryLayout<Int32>.size)
            )
            resultLock.lock()
            noSignalPipeResult = result
            resultLock.unlock()
            guard result == 0 else { return }
            let reply = Data("ok\n".utf8)
            _ = reply.withUnsafeBytes { raw in
                Darwin.write(client, raw.baseAddress, raw.count)
            }
        }

        XCTAssertEqual(UnixSocketLivenessProbe.probe(path: path), .live)
        wait(for: [serverDone], timeout: 2)
        resultLock.lock()
        let result = noSignalPipeResult
        resultLock.unlock()
        XCTAssertEqual(result, 0)
    }

    func testProbeAgainstServerThatNeverRepliesTimesOutLiveAndClosesCleanly() throws {
        let path = root.appendingPathComponent("silent.sock").path
        let listener = try rawListener(at: path)
        defer { close(listener) }
        let start = ProcessInfo.processInfo.systemUptime

        XCTAssertEqual(UnixSocketLivenessProbe.probe(path: path), .live)

        let elapsed = ProcessInfo.processInfo.systemUptime - start
        XCTAssertGreaterThan(elapsed, 0.75)
        XCTAssertLessThan(elapsed, 5)
    }

    func testStopOnlyUnlinksTheSocketInodeThatServerBound() throws {
        let dir = root.appendingPathComponent("replace", isDirectory: true)
        let first = server(at: dir)
        try first.start()
        XCTAssertEqual(unlink(first.socketPath), 0)
        let replacement = server(at: dir)
        try replacement.start()
        let replacementInfo = try info(replacement.socketPath)

        first.stop()

        let after = try info(replacement.socketPath)
        XCTAssertEqual(after.st_dev, replacementInfo.st_dev)
        XCTAssertEqual(after.st_ino, replacementInfo.st_ino)
        let client = connectSocket(replacement.socketPath)
        XCTAssertGreaterThanOrEqual(client, 0)
        if client >= 0 { close(client) }
    }
}
