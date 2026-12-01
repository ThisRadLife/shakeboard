//
//  AIBridge.swift
//  ShakeBoard -- the app end of the MCP bridge: an owner-only Unix socket the bundled `shakeboard-mcp` helper talks to,
//  the peer check, the service that gates + runs tool calls, and the one-time consent panel.
//
//  Socket: <data>/mcp/shakeboard.sock. The dir is 0700 and must be a real directory owned by this user (never a
//  symlink); the socket is 0600. Every connection must come from this uid (getpeereid). The peer's code is
//  then checked via its audit token: it must be THIS bundle's shakeboard-mcp and, when ShakeBoard itself is signed with a
//  Team ID, signed by that same team. The checks are hygiene -- any process running as the user can launch the
//  real helper -- so the real gates are the master switch, per-client consent, redaction and the audit log.
//

import AppKit
import SwiftUI
import Security
import Darwin

// MARK: - Socket server

enum UnixSocketLivenessProbe {
    enum State: Equatable { case live, stale, missing, unknown(Int32) }
    typealias Connect = (_ path: String) -> (result: Int32, error: Int32)

    static func classify(result: Int32, error: Int32) -> State {
        if result == 0 { return .live }
        if error == EAGAIN || error == EWOULDBLOCK || error == EINPROGRESS { return .live }
        switch error {
        case ECONNREFUSED: return .stale
        case ENOENT: return .missing
        default: return .unknown(error)
        }
    }

    static func probe(path: String, connect: Connect = liveConnect) -> State {
        let outcome = connect(path)
        return classify(result: outcome.result, error: outcome.error)
    }

    static func liveConnect(path: String) -> (result: Int32, error: Int32) {
        guard var address = UnixSocket.address(path) else { return (-1, ENAMETOOLONG) }
        let descriptor = socket(AF_UNIX, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return (-1, errno) }
        defer { close(descriptor) }
        guard fcntl(descriptor, F_SETFL, O_NONBLOCK) == 0,
              fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else { return (-1, errno) }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        let error = result == 0 ? 0 : errno
        if result == 0 {
            // Give an older server enough time to accept, protect its accepted descriptor and reply.
            // One second bounds duplicate-launch delay; a silent listener is still live when it expires.
            let deadline = ProcessInfo.processInfo.systemUptime + 1
            while true {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                guard remaining > 0 else { break }
                let milliseconds = Int32(max(1, min(1_000, Int(remaining * 1_000))))
                var pending = pollfd(fd: descriptor, events: Int16(POLLIN | POLLHUP), revents: 0)
                let ready = poll(&pending, 1, milliseconds)
                if ready > 0 {
                    var reply = [UInt8](repeating: 0, count: 4_096)
                    _ = Darwin.read(descriptor, &reply, reply.count)
                    break
                }
                if ready == 0 || errno != EINTR { break }
            }
        }
        return (result, error)
    }
}

final class AIBridgeServer {
    enum StartError: Error, CustomStringConvertible {
        case pathTooLong, unsafeDir(String), occupied, alreadyServed, socket(String)
        var description: String {
            switch self {
            case .pathTooLong: return "ShakeBoard's data folder path is too long for a local socket."
            case .unsafeDir(let why): return "ShakeBoard's AI connection folder isn't safe to use (\(why))."
            case .occupied: return "Something that isn't ShakeBoard's socket is in the way at mcp/shakeboard.sock."
            case .alreadyServed: return "Another ShakeBoard copy is already serving the local AI connection."
            case .socket(let why): return "ShakeBoard couldn't open its local AI connection (\(why))."
            }
        }
    }

    let dir: URL
    var socketPath: String { dir.appendingPathComponent(MCPBridge.socketName).path }
    private let validatePeer: (Int32) -> Bool
    private let setNoSigPipe: (Int32) -> Bool
    private let handler: (MCPBridge.Request, Int32) -> MCPBridge.Response
    var onPeerRefused: () -> Void = {}       // audited (content-free) by the service
    private let work = DispatchQueue(label: "com.thisradlife.shakeboard.ai.bridge")
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var boundDevice: dev_t?
    private var boundInode: ino_t?
    private var running = false
    private var active = 0
    static let maxConnections = 4

    init(dir: URL,
         validatePeer: @escaping (Int32) -> Bool,
         setNoSigPipe: @escaping (Int32) -> Bool = AIBridgeServer.liveSetNoSigPipe,
         handler: @escaping (MCPBridge.Request, Int32) -> MCPBridge.Response) {
        self.dir = dir
        self.validatePeer = validatePeer
        self.setNoSigPipe = setNoSigPipe
        self.handler = handler
    }

    static func liveSetNoSigPipe(_ descriptor: Int32) -> Bool {
        var one: Int32 = 1
        return setsockopt(
            descriptor,
            SOL_SOCKET,
            SO_NOSIGPIPE,
            &one,
            socklen_t(MemoryLayout<Int32>.size)
        ) == 0
    }

    // Creates (or re-secures) the 0700 dir, removes a stale socket of ours, binds, 0600, listens.
    static func prepareDir(_ dir: URL) throws {
        let path = dir.path
        var st = stat()
        if lstat(path, &st) != 0 {
            guard mkdir(path, 0o700) == 0 || errno == EEXIST else { throw StartError.unsafeDir("can't create it") }
            guard lstat(path, &st) == 0 else { throw StartError.unsafeDir("can't read it") }
        }
        guard (st.st_mode & S_IFMT) == S_IFDIR else { throw StartError.unsafeDir("not a plain folder") }
        guard st.st_uid == getuid() else { throw StartError.unsafeDir("owned by another user") }
        guard chmod(path, 0o700) == 0 else { throw StartError.unsafeDir("can't set permissions") }
    }

    func start() throws {
        try FileManager.default.createDirectory(at: dir.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Self.prepareDir(dir)
        let path = socketPath
        guard var addr = UnixSocket.address(path) else { throw StartError.pathTooLong }
        var st = stat()
        if lstat(path, &st) == 0 {
            guard (st.st_mode & S_IFMT) == S_IFSOCK, st.st_uid == getuid() else { throw StartError.occupied }
            // A probe connection to an older build is rejected by its peer check and audited as
            // peer_refused. The probe writes nothing, so that refusal is harmless.
            switch UnixSocketLivenessProbe.probe(path: path) {
            case .live: throw StartError.alreadyServed
            case .stale:
                var current = stat()
                guard lstat(path, &current) == 0,
                      current.st_dev == st.st_dev, current.st_ino == st.st_ino else {
                    throw StartError.socket("the socket changed during its liveness probe")
                }
                guard Darwin.unlink(path) == 0 else { throw StartError.socket("unlink errno \(errno)") }
            case .missing:
                break
            case .unknown(let code): throw StartError.socket("probe errno \(code)")
            }
        }
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw StartError.socket("socket") }
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard rc == 0 else { close(fd); throw StartError.socket("bind errno \(errno)") }
        var bound = stat()
        guard lstat(path, &bound) == 0,
              bound.st_mode & mode_t(S_IFMT) == mode_t(S_IFSOCK),
              bound.st_uid == getuid() else {
            close(fd)
            throw StartError.socket("couldn't verify the bound socket")
        }
        // The dir is already 0700, so nobody else can reach the socket in the instant before this chmod.
        guard chmod(path, 0o600) == 0, listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            Self.unlink(path, ifDevice: bound.st_dev, inode: bound.st_ino)
            throw StartError.socket("listen errno \(code)")
        }
        lock.lock()
        listenFD = fd
        boundDevice = bound.st_dev
        boundInode = bound.st_ino
        running = true
        lock.unlock()
        let t = Thread { [weak self] in self?.acceptLoop(fd) }
        t.name = "ShakeBoard AI bridge"
        t.start()
    }

    func stop() {
        lock.lock()
        let fd = listenFD
        let device = boundDevice
        let inode = boundInode
        running = false
        listenFD = -1
        boundDevice = nil
        boundInode = nil
        lock.unlock()
        if fd >= 0 { close(fd) }
        if let device, let inode { Self.unlink(socketPath, ifDevice: device, inode: inode) }
    }
    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }

    private func acceptLoop(_ fd: Int32) {
        while isRunning {
            var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let r = poll(&p, 1, 500)
            if r <= 0 { continue }
            let c = accept(fd, nil, nil)
            if c < 0 { if !isRunning { break }; continue }
            lock.lock()
            let full = active >= Self.maxConnections
            if !full { active += 1 }
            lock.unlock()
            if full { close(c); continue }
            work.async { [weak self] in
                self?.serve(c)
                close(c)
                guard let self else { return }
                self.lock.lock(); self.active -= 1; self.lock.unlock()
            }
        }
    }

    func serve(_ c: Int32) {
        guard setNoSigPipe(c) else { return }
        UnixSocket.setTimeouts(c, seconds: 5)
        guard validatePeer(c) else {
            onPeerRefused()
            _ = UnixSocket.writeAll(c, MCPBridge.Response(ok: false, text: "ShakeBoard refused this connection.", code: "peer").encode())
            return
        }
        guard let line = UnixSocket.readLine(c, limit: MCPBridge.maxRequestBytes),
              let req = MCPBridge.Request.decode(line) else {
            _ = UnixSocket.writeAll(c, MCPBridge.Response(ok: false, text: "ShakeBoard couldn't read that request.", code: "bad_request").encode())
            return
        }
        _ = UnixSocket.writeAll(c, handler(req, c).encode())
    }

    private static func unlink(_ path: String, ifDevice device: dev_t, inode: ino_t) {
        var current = stat()
        guard lstat(path, &current) == 0,
              current.st_dev == device, current.st_ino == inode else { return }
        _ = Darwin.unlink(path)
    }
}

// MARK: - Peer check + invoker identity

enum AIPeerCheck {
    static var expectedHelper: URL? {
        CodeIdentity.ownExecutable?.deletingLastPathComponent().appendingPathComponent("shakeboard-mcp")
            .resolvingSymlinksInPath().standardizedFileURL
    }
    static func sameUser(_ fd: Int32) -> Bool { CodeIdentity.sameUser(fd) }
    static func allowed(sameUser: Bool, peerPath: URL?, expected: URL?, teamOK: Bool) -> Bool {
        CodeIdentity.allowed(sameUser: sameUser, peerPath: peerPath, expected: expected, teamOK: teamOK)
    }
    static func validate(_ fd: Int32) -> Bool { CodeIdentity.verifyPeer(fd, expected: expectedHelper) }
}

// Who launched the helper -- Claude Code, Codex, or something else. Consent is keyed by THIS (the parent's
// verified code signature: Team ID + signing identifier, else its executable path), never by the client name the
// MCP client reports about itself, so another program can't inherit Claude Code's "Allow" by claiming its name.
//
// Threat model: this is a "which AI tool did the user approve" guard, NOT a wall against malicious code running as
// the user -- such code can read ShakeBoard's data folder directly. So the launcher identity is best-effort (a parent
// pid can in theory be reused between lookups; an interpreter like node or python is one identity for every script
// it runs), and the panel says exactly what was verified.
struct AIInvoker: Equatable {
    let key: String       // consent key: "team:<TEAM>:<identifier>" or "path:<executable>"
    let label: String     // shown in the consent panel and Settings
    var name: String = "" // short verified name for the panel headline and the audit log

    init(key: String, label: String, name: String = "") {
        self.key = AIClientID.canonicalKey(key) ?? ""
        self.label = AIDisplayText.sanitized(label, maxLength: 300)
        self.name = name.isEmpty ? "" : AIDisplayText.sanitized(name, maxLength: 100)
    }

    // Only the system's own shells (SIP-protected paths) are skipped -- never "anything named zsh".
    static let shells: Set<String> = ["/bin/sh", "/bin/bash", "/bin/zsh", "/bin/dash", "/bin/ksh", "/bin/tcsh",
                                      "/bin/csh", "/usr/bin/env", "/usr/bin/login"]

    // From the helper's connection: its parent (skipping up to 5 wrapper shells, e.g. `sh -c` launchers).
    static func from(fd: Int32) -> AIInvoker? {
        guard let helper = CodeIdentity.peerPID(fd), var pid = CodeIdentity.parentPID(of: helper) else { return nil }
        for _ in 0..<6 {
            guard let code = CodeIdentity.code(pid: pid), let path = CodeIdentity.path(code) else { return nil }
            if shells.contains(path.path), let up = CodeIdentity.parentPID(of: pid) { pid = up; continue }
            // Re-check the parent link after reading the code: if the process changed under us, fail closed.
            guard let again = CodeIdentity.code(pid: pid), CodeIdentity.path(again) == path else { return nil }
            return identity(code: code, path: path)
        }
        return nil
    }
    static func identity(code: SecCode, path: URL) -> AIInvoker {
        if let s = CodeIdentity.signer(code) {
            return AIInvoker(key: "team:\(s.team):\(s.identifier)", label: "\(s.identifier), signed by team \(s.team)",
                             name: friendly(s.identifier, fallback: path.lastPathComponent))
        }
        return AIInvoker(key: "path:\(path.path)", label: "not signed by a developer: \(path.path)",
                         name: path.lastPathComponent)
    }
    // Known signing identifiers get a friendly name (verified via the signature, unlike the MCP client name).
    static func friendly(_ identifier: String, fallback: String) -> String {
        switch identifier {
        case "com.anthropic.claude-code": return "Claude Code"
        case "codex": return "Codex"
        default: return fallback
        }
    }
}

enum AIDisplayText {
    static let placeholder = "[not available]"

    static func sanitized(_ text: String, maxLength: Int = 200) -> String {
        var output = ""
        var lastWasSpace = false
        for scalar in text.unicodeScalars {
            guard !isUnsafeInvisible(scalar) else { continue }
            switch scalar.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .surrogate, .privateUse, .unassigned:
                continue
            default:
                break
            }
            if CharacterSet.whitespacesAndNewlines.contains(scalar) {
                if !lastWasSpace {
                    output.append(" ")
                    lastWasSpace = true
                }
            } else {
                output.unicodeScalars.append(scalar)
                lastWasSpace = false
            }
        }
        var canonical = ""
        for scalar in output.precomposedStringWithCanonicalMapping.unicodeScalars
            where !isUnsafeInvisible(scalar) {
            canonical.unicodeScalars.append(scalar)
        }
        canonical = canonical.trimmingCharacters(in: .whitespacesAndNewlines)
        let bounded = String(canonical.prefix(max(1, maxLength)))
        return bounded.isEmpty ? String(placeholder.prefix(max(1, maxLength))) : bounded
    }

    private static func isUnsafeInvisible(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isDefaultIgnorableCodePoint || scalar.value == 0x2800
    }
}

struct AIConsentStrings: Equatable {
    let name: String
    let detail: String
    let reported: String

    static func sanitized(name: String, detail: String, reported: String) -> AIConsentStrings {
        AIConsentStrings(
            name: AIDisplayText.sanitized(name, maxLength: 100),
            detail: AIDisplayText.sanitized(detail, maxLength: 300),
            reported: AIDisplayText.sanitized(reported, maxLength: 100)
        )
    }
}

// MARK: - Service (gate + run + audit)

@MainActor
final class AIBridgeService {
    let audit: AIAuditLog
    private var limiters: [String: AIRateLimiter] = [:]     // per verified invoker, charged only once allowed
    static let maxOpenPrompts = 3
    private(set) var startError: String?
    private var server: AIBridgeServer?
    private let dir: URL
    private var asking: Set<String> = []

    // Wired by AppDelegate.
    var prefs: () -> PerchPrefs = { PerchPrefs(defaults: PerchPaths.defaults) }
    var setConsent: (_ key: String, _ label: String, _ allowed: Bool) -> Void = { _, _, _ in }
    var snapshot: () -> AISnapshot = { AISnapshot(records: [], hiddenCount: 0, shelfNames: [], redactContacts: true) }
    var askConsent: (_ client: String, _ invoker: AIInvoker, _ done: @escaping (Bool) -> Void) -> Void = { _, _, _ in }
    var onAudit: () -> Void = {}
    var validatePeer: (Int32) -> Bool = AIPeerCheck.validate
    var clock: () -> Date = Date.init

    init(baseDir: URL = PerchPaths.base, audit: AIAuditLog? = nil) {
        dir = MCPBridge.socketDir(base: baseDir)
        self.audit = audit ?? AIAuditLog(dir: dir)
    }

    func start() {
        guard server == nil else { return }
        let s = AIBridgeServer(dir: dir, validatePeer: { [weak self] fd in
            // Read on the bridge queue; the closure itself is immutable after start.
            (self?.peerValidator ?? AIPeerCheck.validate)(fd)
        }, handler: { [weak self] req, fd in
            guard let self else { return MCPBridge.Response(ok: false, text: "ShakeBoard is shutting down.", code: "error") }
            return self.handleOffMain(req, invoker: AIInvoker.from(fd: fd))
        })
        peerValidator = validatePeer
        s.onPeerRefused = { [weak self] in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self?.record(AIAuditEntry(time: Date(), client: "unverified-process", tool: "-", outcome: "peer_refused"))
                }
            }
        }
        do { try s.start(); server = s; startError = nil }
        catch { startError = "\(error)"; NSLog("ShakeBoard AI bridge: \(error)") }
    }
    func stop() { server?.stop(); server = nil }
    var isListening: Bool { server?.isRunning ?? false }
    var auditWriteFailing: Bool { audit.appendFailed }
    nonisolated(unsafe) private var peerValidator: (Int32) -> Bool = AIPeerCheck.validate

    private enum Prep { case respond(MCPBridge.Response, AIAuditEntry); case run(AISnapshot, String) }

    // Called on the bridge queue: decide + snapshot on main, run the tool (disk reads, redaction) off main.
    nonisolated func handleOffMain(_ req: MCPBridge.Request, invoker: AIInvoker?) -> MCPBridge.Response {
        let prep: Prep = DispatchQueue.main.sync { MainActor.assumeIsolated { self.prepare(req, invoker: invoker) } }
        switch prep {
        case .respond(let resp, let entry):
            DispatchQueue.main.async { MainActor.assumeIsolated { self.record(entry) } }
            return resp
        case .run(let snap, let client):
            let out = AIToolEngine.run(tool: req.tool, args: req.args, snapshot: snap)
            let entry = AIAuditEntry(time: Date(), client: client, tool: req.tool, outcome: out.ok ? "ok" : "bad_request",
                                     items: out.items, redactions: out.redactions, bytes: out.text.utf8.count)
            DispatchQueue.main.async { MainActor.assumeIsolated { self.record(entry) } }
            return MCPBridge.Response(ok: out.ok, text: out.text, code: out.ok ? "ok" : "bad_request")
        }
    }

    private func prepare(_ req: MCPBridge.Request, invoker: AIInvoker?) -> Prep {
        let reported = AIDisplayText.sanitized(AIClientID.normalize(req.client), maxLength: 100)
        let canonicalKey = invoker.flatMap { AIClientID.canonicalKey($0.key) }
        let identifiedInvoker = canonicalKey == nil ? nil : invoker
        // Headline + audit use the VERIFIED launcher; the self-reported MCP client name is only a fallback label.
        // Audit identity is never the caller's own claim: an unidentified launcher is logged as such.
        let client = AIDisplayText.sanitized(identifiedInvoker.map { $0.name.isEmpty ? "unnamed-launcher" : $0.name } ?? "unidentified")
        let name = AIDisplayText.sanitized(
            identifiedInvoker.map { $0.name.isEmpty ? AIClientID.displayName(reported) : $0.name } ?? AIClientID.displayName(reported),
            maxLength: 100
        )
        let tool = MCPTools.names.contains(req.tool) ? req.tool : "unknown"
        let p = prefs()
        func refuse(_ code: String, _ msg: String) -> Prep {
            .respond(MCPBridge.Response(ok: false, text: msg, code: code),
                     AIAuditEntry(time: clock(), client: client, tool: tool, outcome: code))
        }
        guard p.aiAccessEnabled else {
            return refuse("disabled", AIGate.decide(enabled: false, consent: nil, rateOK: { true }, clientName: name).message)
        }
        guard let invoker = identifiedInvoker, let key = canonicalKey else {
            return refuse("unidentified", "ShakeBoard couldn't tell which app launched shakeboard-mcp, so it can't ask for permission.")
        }
        let safeInvoker = AIInvoker(key: key, label: invoker.label, name: invoker.name)
        let now = clock()
        let decision = AIGate.decide(enabled: true, consent: p.aiClients[key], rateOK: {
            let l = self.limiters[key] ?? AIRateLimiter()
            self.limiters[key] = l
            return l.allow(now: now)
        }, clientName: name)
        switch decision {
        case .refuse(let code, let msg): return refuse(code, msg)
        case .askUser(let msg):
            if !asking.contains(key) {
                // A burst of new identities can't stack up panels.
                guard asking.count < Self.maxOpenPrompts else {
                    return refuse("busy", "ShakeBoard is already asking about other apps. Try again in a moment.")
                }
                asking.insert(key)
                askConsent(reported, safeInvoker) { [weak self] allow in
                    self?.asking.remove(key)
                    self?.setConsent(key, AIDisplayText.sanitized("\(name) -- \(safeInvoker.label)"), allow)
                }
            }
            return refuse("pending", msg)
        case .run:
            guard tool != "unknown" else { return refuse("bad_request", "Unknown tool.") }
            return .run(snapshot(), client)
        }
    }

    private func record(_ e: AIAuditEntry) { audit.append(e); onAudit() }
}

// MARK: - Consent panel

// A small floating, NON-activating panel: it never takes the keyboard from the app you're in (a stray Return
// can't approve), and there's no default button.
@MainActor
final class AIConsentPanel {
    private var panel: NSPanel?
    private var queue: [(name: String, detail: String, reported: String, done: (Bool) -> Void)] = []

    func ask(name: String, detail: String, reported: String, done: @escaping (Bool) -> Void) {
        let strings = AIConsentStrings.sanitized(name: name, detail: detail, reported: reported)
        queue.append((strings.name, strings.detail, strings.reported, done))
        if panel == nil { showNext() }
    }

    private func showNext() {
        guard let next = queue.first else { panel?.orderOut(nil); panel = nil; return }
        let view = AIConsentView(name: next.name, detail: next.detail, reported: next.reported) { [weak self] allow in
            guard let self else { return }
            let item = self.queue.removeFirst()
            item.done(allow)
            self.panel?.orderOut(nil); self.panel = nil
            self.showNext()
        }
        let p = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 420, height: 230),
                        styleMask: [.titled, .nonactivatingPanel, .fullSizeContentView], backing: .buffered, defer: false)
        p.titlebarAppearsTransparent = true
        p.titleVisibility = .hidden
        p.isFloatingPanel = true
        p.level = .floating
        p.hidesOnDeactivate = false
        p.isReleasedWhenClosed = false
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.contentView = NSHostingView(rootView: view)
        if let screen = NSScreen.main {
            let vf = screen.visibleFrame
            p.setFrameOrigin(NSPoint(x: vf.maxX - 440, y: vf.maxY - 250))
        }
        p.orderFrontRegardless()
        panel = p
    }

    // Dev: write the panel's own rendering (scripts can't screen-record).
    func snapshot(to url: URL) {
        guard let v = panel?.contentView, let png = DebugSnapshot.png(of: v) else { return }
        try? png.write(to: url)
    }
}

struct AIConsentView: View {
    let name: String        // verified (code signature) name of the program that launched shakeboard-mcp
    let detail: String      // what was verified
    let reported: String    // what the MCP client says it is (unverified)
    let decide: (Bool) -> Void
    var body: some View {
        let strings = AIConsentStrings.sanitized(name: name, detail: detail, reported: reported)
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Image(systemName: "hand.raised.fill").font(.system(size: 22)).foregroundStyle(Color.accentColor)
                Text("Allow \(strings.name) to read your clipboard history?").font(.system(size: 14, weight: .semibold))
                    .fixedSize(horizontal: false, vertical: true)
            }
            Text("\(strings.name) asked ShakeBoard for your copies through ShakeBoard's AI connection. It can search and read them; "
                 + "ShakeBoard replaces the passwords, keys and tokens it recognizes with [REDACTED] (best effort). It can't "
                 + "change or delete anything. Every request is logged in Settings > Privacy & AI, where you can revoke this.")
                .font(.system(size: 12)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            Text("Verified: \(strings.detail)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.secondary)
                .lineLimit(2).truncationMode(.middle)
            Text("Says it is: \(strings.reported) (not verified)").font(.system(size: 10, design: .monospaced)).foregroundStyle(.tertiary)
                .lineLimit(1).truncationMode(.middle)
            HStack {
                Spacer()
                Button("Don't Allow") { decide(false) }
                Button("Allow") { decide(true) }
            }
        }
        .padding(18)
        .frame(width: 420)
    }
}
