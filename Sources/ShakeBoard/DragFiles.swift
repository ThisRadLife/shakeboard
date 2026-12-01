import Foundation
import Darwin

typealias ShelfBookmarkResolver = (Data, URL.BookmarkResolutionOptions) throws -> (URL, Bool)

enum ShelfBookmark {
    static let liveResolver: ShelfBookmarkResolver = { data, options in
        var stale = false
        let url = try URL(resolvingBookmarkData: data, options: options,
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        return (url, stale)
    }

    static func resolve(_ data: Data, resolver: ShelfBookmarkResolver = liveResolver) throws -> (URL, Bool) {
        try resolver(data, [.withoutMounting, .withoutUI])
    }
}

struct DragBatchBudget: Equatable {
    var maxImageCount: Int
    var maxSourcePixels: Int

    static let standard = DragBatchBudget(maxImageCount: 64, maxSourcePixels: 800_000_000)
}

struct BatchCandidate: Equatable {
    let declaredPixels: Int
    let isRequired: Bool
    let isCached: Bool
}

typealias StripExportScheduler = (TimeInterval, @escaping () -> Void) -> Void

@MainActor
final class StripExportRegistry {
    private struct Fingerprint: Equatable {
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let inode: UInt64
    }

    private struct Export {
        var urls: [URL]
        var fingerprints: [Fingerprint]
        var lastHandout: Date
        var bytes: Int
        var gone = false
        var token = 0
    }

    let root: URL
    let processID: pid_t
    private let clock: () -> Date
    private let fileManager: FileManager
    private let isAlive: (pid_t) -> Bool
    private let scheduler: StripExportScheduler
    private let liveWindow: TimeInterval
    private let maxCount: Int
    private let maxBytes: Int
    private var exports: [UUID: Export] = [:]
    private var clearEpoch = 0

    init(root: URL, processID: pid_t = getpid(), clock: @escaping () -> Date = Date.init,
         fileManager: FileManager = .default,
         isAlive: @escaping (pid_t) -> Bool = { kill($0, 0) == 0 || errno != ESRCH },
         scheduler: @escaping StripExportScheduler = { delay, work in
             DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
         },
         liveWindow: TimeInterval = 120, maxCount: Int = 32, maxBytes: Int = 256 * 1024 * 1024) {
        self.root = root
        self.processID = processID
        self.clock = clock
        self.fileManager = fileManager
        self.isAlive = isAlive
        self.scheduler = scheduler
        self.liveWindow = liveWindow
        self.maxCount = maxCount
        self.maxBytes = maxBytes
    }

    func files(for clip: Clip, kind: CardKind, store: ClipStore) -> [URL] {
        let now = clock()
        if var export = exports[clip.id] {
            guard verifiedDirectories(for: export, clipID: clip.id) else {
                return freshExport(for: clip, kind: kind, store: store, now: now)
            }
            let states = zip(export.urls, export.fingerprints).map(fileState)
            if !states.contains(.edited) {
                let missingNames = Set(zip(export.urls, states).compactMap { url, state in
                    state == .missing ? url.lastPathComponent : nil
                })
                if !missingNames.isEmpty {
                    let target = export.urls[0].deletingLastPathComponent()
                    guard StripExport.recreateMissing(for: clip, kind: kind, store: store,
                                                      targetDirectory: target,
                                                      missingFileNames: missingNames,
                                                      fileManager: fileManager) == export.urls else {
                        return freshExport(for: clip, kind: kind, store: store, now: now)
                    }
                }
                guard let current = fingerprints(for: export.urls),
                      zip(states, zip(export.fingerprints, current)).allSatisfy({ state, pair in
                          state == .missing || pair.0 == pair.1
                      }) else {
                    return freshExport(for: clip, kind: kind, store: store, now: now)
                }
                export.fingerprints = current
                export.bytes = current.reduce(0) { $0 + Int($1.size) }
                export.lastHandout = now
                export.gone = false
                export.token += 1
                exports[clip.id] = export
                enforceCaps(now: now, protecting: clip.id)
                return export.urls
            }
            return freshExport(for: clip, kind: kind, store: store, now: now)
        }

        let clipDirectory = root.appendingPathComponent(clip.id.uuidString, isDirectory: true)
        if clip.kind == .files {
            return StripExport.materialize(for: clip, kind: kind, store: store,
                                           targetDirectory: clipDirectory, fileManager: fileManager)
        }
        if Self.isRealOwnedDirectory(clipDirectory), !directoryIsEmpty(clipDirectory) {
            return freshExport(for: clip, kind: kind, store: store, now: now)
        }
        guard prepareDirectory(root, withIntermediateDirectories: true),
              prepareDirectory(clipDirectory, withIntermediateDirectories: false) else { return [] }
        let urls = StripExport.materialize(for: clip, kind: kind, store: store,
                                           targetDirectory: clipDirectory, fileManager: fileManager)
        return register(urls, clipID: clip.id, now: now)
    }

    func release(clipsGone: Set<UUID>) {
        let now = clock()
        for id in clipsGone {
            guard var export = exports[id] else { continue }
            export.gone = true
            export.token += 1
            let token = export.token
            exports[id] = export
            let age = now.timeIntervalSince(export.lastHandout)
            if age >= liveWindow {
                removeExport(id)
                continue
            }
            let epoch = clearEpoch
            scheduler(max(0, liveWindow - age)) { [weak self] in
                guard let self, self.clearEpoch == epoch,
                      let current = self.exports[id], current.gone, current.token == token,
                      self.clock().timeIntervalSince(current.lastHandout) >= self.liveWindow else { return }
                self.removeExport(id)
            }
        }
    }

    func clear() {
        clearEpoch += 1
        exports.removeAll()
        let parent = root.deletingLastPathComponent()
        let prefix = "ShakeBoardDragOut-"
        for name in (try? fileManager.contentsOfDirectory(atPath: parent.path)) ?? [] where name.hasPrefix(prefix) {
            let suffix = name.dropFirst(prefix.count)
            guard !suffix.isEmpty, let pid = pid_t(String(suffix)), pid > 0 else { continue }
            let candidate = parent.appendingPathComponent(name, isDirectory: true)
            guard Self.isRealOwnedDirectory(candidate) else { continue }
            if pid == processID || !isAlive(pid) { removeExportRoot(candidate) }
        }
    }

    private func enforceCaps(now: Date, protecting protectedID: UUID) {
        while exports.count > maxCount || exports.values.reduce(0, { $0 + $1.bytes }) > maxBytes {
            guard let victim = exports
                .filter({ $0.key != protectedID && now.timeIntervalSince($0.value.lastHandout) >= liveWindow })
                .min(by: { $0.value.lastHandout < $1.value.lastHandout })?.key else { return }
            removeExport(victim)
        }
    }

    private func removeExport(_ id: UUID) {
        guard let export = exports.removeValue(forKey: id),
              verifiedDirectories(for: export, clipID: id) else { return }
        for (url, fingerprint) in zip(export.urls, export.fingerprints)
            where Self.fingerprint(of: url) == fingerprint {
            _ = url.path.withCString { unlink($0) }
        }
        let clipDirectory = root.appendingPathComponent(id.uuidString, isDirectory: true).standardizedFileURL
        let directories = Set(export.urls.map { $0.deletingLastPathComponent().standardizedFileURL })
            .sorted { $0.path.count > $1.path.count }
        for directory in directories where directory != clipDirectory { removeEmptyDirectory(directory) }
        removeEmptyDirectory(clipDirectory)
    }

    private func removeExportRoot(_ directory: URL) {
        guard Self.isRealOwnedDirectory(directory) else { return }
        try? fileManager.removeItem(at: directory)
    }

    private func removeEmptyDirectory(_ url: URL) {
        guard Self.isRealOwnedDirectory(url) else { return }
        _ = url.path.withCString { rmdir($0) }
    }

    private func owns(urls: [URL], clipID: UUID) -> Bool {
        guard !urls.isEmpty else { return false }
        let directory = root.appendingPathComponent(clipID.uuidString, isDirectory: true).standardizedFileURL.path
        return urls.allSatisfy { $0.standardizedFileURL.path.hasPrefix(directory + "/") }
    }

    private enum FileState: Equatable { case matching, missing, edited }

    private func fileState(_ pair: (URL, Fingerprint)) -> FileState {
        var info = stat()
        guard lstat(pair.0.path, &info) == 0 else { return errno == ENOENT ? .missing : .edited }
        return Self.fingerprint(info) == pair.1 ? .matching : .edited
    }

    private func freshExport(for clip: Clip, kind: CardKind, store: ClipStore, now: Date) -> [URL] {
        exports.removeValue(forKey: clip.id)
        let clipDirectory = root.appendingPathComponent(clip.id.uuidString, isDirectory: true)
        guard prepareDirectory(root, withIntermediateDirectories: true),
              prepareDirectory(clipDirectory, withIntermediateDirectories: false) else { return [] }
        guard let target = createFreshDirectory(in: clipDirectory) else { return [] }
        let urls = StripExport.materialize(for: clip, kind: kind, store: store,
                                           targetDirectory: target, fileManager: fileManager)
        return register(urls, clipID: clip.id, now: now)
    }

    private func createFreshDirectory(in clipDirectory: URL) -> URL? {
        while true {
            let target = clipDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let result = target.path.withCString { mkdir($0, 0o700) }
            if result == 0 {
                try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: target.path)
                return Self.isRealOwnedDirectory(target) ? target : nil
            }
            guard errno == EEXIST else { return nil }
        }
    }

    private func directoryIsEmpty(_ url: URL) -> Bool {
        guard let contents = try? fileManager.contentsOfDirectory(atPath: url.path) else { return false }
        return contents.isEmpty
    }

    private func register(_ urls: [URL], clipID: UUID, now: Date) -> [URL] {
        guard owns(urls: urls, clipID: clipID), let recorded = fingerprints(for: urls) else { return urls }
        let nextToken = (exports[clipID]?.token ?? 0) + 1
        exports[clipID] = Export(urls: urls, fingerprints: recorded, lastHandout: now,
                                 bytes: recorded.reduce(0) { $0 + Int($1.size) },
                                 gone: false, token: nextToken)
        enforceCaps(now: now, protecting: clipID)
        return urls
    }

    private func fingerprints(for urls: [URL]) -> [Fingerprint]? {
        let recorded = urls.compactMap(Self.fingerprint(of:))
        return recorded.count == urls.count ? recorded : nil
    }

    private func verifiedDirectories(for export: Export, clipID: UUID) -> Bool {
        guard owns(urls: export.urls, clipID: clipID), Self.isRealOwnedDirectory(root) else { return false }
        let clipDirectory = root.appendingPathComponent(clipID.uuidString, isDirectory: true).standardizedFileURL
        guard Self.isRealOwnedDirectory(clipDirectory) else { return false }
        return export.urls.allSatisfy { url in
            let directory = url.deletingLastPathComponent().standardizedFileURL
            return directory == clipDirectory
                || (directory.deletingLastPathComponent() == clipDirectory && Self.isRealOwnedDirectory(directory))
        }
    }

    private func prepareDirectory(_ url: URL, withIntermediateDirectories: Bool) -> Bool {
        var info = stat()
        if lstat(url.path, &info) == 0 {
            guard Self.isRealOwnedDirectory(url) else { return false }
            try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
            return true
        }
        guard errno == ENOENT,
              (try? fileManager.createDirectory(at: url,
                                                withIntermediateDirectories: withIntermediateDirectories,
                                                attributes: [.posixPermissions: 0o700])) != nil else { return false }
        try? fileManager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
        return Self.isRealOwnedDirectory(url)
    }

    private static func fingerprint(of url: URL) -> Fingerprint? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { return nil }
        return fingerprint(info)
    }

    private static func fingerprint(_ info: stat) -> Fingerprint {
        Fingerprint(size: Int64(info.st_size),
                    modifiedSeconds: Int64(info.st_mtimespec.tv_sec),
                    modifiedNanoseconds: Int64(info.st_mtimespec.tv_nsec),
                    inode: UInt64(info.st_ino))
    }

    private static func isRealOwnedDirectory(_ url: URL) -> Bool {
        var info = stat()
        return lstat(url.path, &info) == 0
            && info.st_mode & mode_t(S_IFMT) == mode_t(S_IFDIR)
            && info.st_uid == getuid()
    }

}
