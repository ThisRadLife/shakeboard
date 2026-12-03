//
//  RecoveryHold.swift
//  ShakeBoard -- persistent guard for clipboard-history recovery.
//

import Combine
import Darwin
import Foundation

enum RecoveryHoldReadResult {
    case missing
    case data(Data)
    case unreadable
}

struct RecoveryHoldIO {
    var read: (URL) -> RecoveryHoldReadResult
    var write: (Data, URL) throws -> Void
    var remove: (URL) throws -> Void

    static let live = RecoveryHoldIO(
        read: { url in
            let fd = url.path.withCString { open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
            guard fd >= 0 else { return errno == ENOENT ? .missing : .unreadable }
            defer { _ = close(fd) }

            var info = stat()
            guard fstat(fd, &info) == 0,
                  (info.st_mode & S_IFMT) == S_IFREG,
                  info.st_size >= 0, info.st_size <= 64 * 1024,
                  info.st_uid == geteuid(),
                  (info.st_mode & 0o077) == 0 else { return .unreadable }

            var data = Data()
            var buffer = [UInt8](repeating: 0, count: 8 * 1024)
            while true {
                let count = Darwin.read(fd, &buffer, buffer.count)
                if count == 0 { return .data(data) }
                if count < 0 {
                    if errno == EINTR { continue }
                    return .unreadable
                }
                guard data.count + count <= 64 * 1024 else { return .unreadable }
                data.append(contentsOf: buffer.prefix(count))
            }
        },
        write: { data, url in
            let temp = url.deletingLastPathComponent()
                .appendingPathComponent(".recovery-hold.\(UUID().uuidString).tmp")
            var fd = temp.path.withCString {
                open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            }
            guard fd >= 0 else { throw RecoveryHoldIOError.posix(errno) }
            var tempExists = true
            defer {
                if fd >= 0 { _ = close(fd) }
                if tempExists { _ = temp.path.withCString { unlink($0) } }
            }

            try data.withUnsafeBytes { raw in
                var offset = 0
                while offset < raw.count {
                    let written = Darwin.write(fd, raw.baseAddress!.advanced(by: offset), raw.count - offset)
                    if written < 0 {
                        if errno == EINTR { continue }
                        throw RecoveryHoldIOError.posix(errno)
                    }
                    guard written > 0 else { throw RecoveryHoldIOError.posix(EIO) }
                    offset += written
                }
            }
            guard fsync(fd) == 0 else { throw RecoveryHoldIOError.posix(errno) }
            guard close(fd) == 0 else {
                fd = -1
                throw RecoveryHoldIOError.posix(errno)
            }
            fd = -1
            let renamed = temp.path.withCString { source in
                url.path.withCString { destination in rename(source, destination) }
            }
            guard renamed == 0 else { throw RecoveryHoldIOError.posix(errno) }
            tempExists = false

            var info = stat()
            let inspected = url.path.withCString { lstat($0, &info) }
            guard inspected == 0,
                  (info.st_mode & S_IFMT) == S_IFREG,
                  (info.st_mode & 0o777) == 0o600 else { throw RecoveryHoldIOError.invalidDestination }
        },
        remove: { url in
            let result = url.path.withCString { unlink($0) }
            if result != 0, errno != ENOENT { throw RecoveryHoldIOError.posix(errno) }
        }
    )
}

private enum RecoveryHoldIOError: Error {
    case posix(Int32)
    case invalidDestination
}

@MainActor
final class RecoveryHold: ObservableObject {
    enum FailClosed: Equatable { case unreadable, unwritable }

    static let fileName = "recovery-hold.json"

    @Published private(set) var setAsideNames: [String] = []
    @Published private(set) var failClosed: FailClosed?
    @Published private(set) var releaseFailed = false

    private struct File: Codable {
        var version: Int
        var created: Date
        var setAside: [String]
    }

    var isHeld: Bool { !setAsideNames.isEmpty || failClosed != nil }
    let url: URL
    private let io: RecoveryHoldIO

    init(baseDir: URL, io: RecoveryHoldIO = .live) {
        url = baseDir.appendingPathComponent(Self.fileName)
        self.io = io
    }

    func load() {
        releaseFailed = false
        switch io.read(url) {
        case .missing:
            setAsideNames = []
            failClosed = nil
        case .unreadable:
            setAsideNames = []
            failClosed = .unreadable
        case .data(let data):
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            guard let file = try? decoder.decode(File.self, from: data), file.version <= 1 else {
                setAsideNames = []
                failClosed = .unreadable
                return
            }
            var seen = Set<String>()
            let valid = file.setAside.filter { Self.validName($0) && seen.insert($0).inserted }
            guard !valid.isEmpty else {
                setAsideNames = []
                failClosed = .unreadable
                return
            }
            setAsideNames = Array(valid.prefix(50))
            failClosed = nil
        }
    }

    @discardableResult
    func place(_ setAsideName: String) -> Bool {
        guard Self.validName(setAsideName) else { return false }
        if setAsideNames.contains(setAsideName) { return true }
        guard failClosed != .unreadable else { return false }
        guard setAsideNames.count < 50 else { return isHeld }

        setAsideNames.append(setAsideName)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        do {
            let data = try encoder.encode(File(version: 1, created: Date(), setAside: setAsideNames))
            try io.write(data, url)
            if failClosed == .unwritable { failClosed = nil }
            return true
        } catch {
            failClosed = .unwritable
            return false
        }
    }

    @discardableResult
    func release() -> Bool {
        do {
            try io.remove(url)
            setAsideNames = []
            failClosed = nil
            releaseFailed = false
            return true
        } catch {
            releaseFailed = true
            return false
        }
    }

    private static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 200 && !name.contains("/") && !name.contains("\0")
    }
}
