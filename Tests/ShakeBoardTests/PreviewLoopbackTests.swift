//
//  PreviewLoopbackTests.swift
//  L8 regression proof for native clip previews and file-type-specific Quick Look controls.
//

import XCTest
import AppKit
import Quartz
import Darwin
@testable import ShakeBoard

private final class PreviewLoopbackServer {
    private let socketFD: Int32
    private let group = DispatchGroup()
    private let lock = NSLock()
    private var stopped = false
    private var lines: [String] = []
    let port: UInt16

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.ENOTSOCK) }
        socketFD = fd
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout.size(ofValue: yes)))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = in_port_t(0).bigEndian
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let got = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        guard got == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EIO)
        }
        port = UInt16(bigEndian: actual.sin_port)
        _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        group.enter()
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.serve()
            self?.group.leave()
        }
    }

    deinit { stop() }

    var requestLines: [String] {
        lock.lock(); defer { lock.unlock() }
        return lines
    }

    func stop() {
        lock.lock()
        let shouldStop = !stopped
        stopped = true
        lock.unlock()
        guard shouldStop else { return }
        shutdown(socketFD, SHUT_RDWR)
        Darwin.close(socketFD)
        _ = group.wait(timeout: .now() + 2)
    }

    private var shouldStop: Bool {
        lock.lock(); defer { lock.unlock() }
        return stopped
    }

    private func serve() {
        while !shouldStop {
            let client = accept(socketFD, nil, nil)
            if client < 0 {
                if errno == EAGAIN || errno == EWOULDBLOCK { usleep(10_000); continue }
                break
            }
            readAndRespond(client)
            Darwin.close(client)
        }
    }

    private func readAndRespond(_ client: Int32) {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while bytes.count < 4096, recv(client, &byte, 1, 0) == 1 {
            bytes.append(byte)
            if bytes.suffix(2) == [13, 10] { break }
        }
        let line = String(decoding: bytes, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        lock.lock(); lines.append(line); lock.unlock()

        let path = line.split(separator: " ").dropFirst().first.map(String.init) ?? ""
        let body: Data
        let status: String
        let type: String
        if path.contains(".png") {
            body = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScL3WQAAAABJRU5ErkJggg==")!
            status = "200 OK"; type = "image/png"
        } else if path.contains(".css") {
            body = Data("body { color: black; }".utf8)
            status = "200 OK"; type = "text/css"
        } else {
            body = Data("not found".utf8)
            status = "404 Not Found"; type = "text/plain"
        }
        let head = Data("HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        head.withUnsafeBytes { _ = send(client, $0.baseAddress, $0.count, 0) }
        body.withUnsafeBytes { _ = send(client, $0.baseAddress, $0.count, 0) }
    }
}

@MainActor
final class PreviewLoopbackTests: XCTestCase {
    private var tmp: URL!
    private var server: PreviewLoopbackServer!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ShakeBoardPreviewLoopback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        server = try PreviewLoopbackServer()
    }

    override func tearDownWithError() throws {
        server.stop()
        try? FileManager.default.removeItem(at: tmp)
    }

    private func ingest(_ store: ClipStore, _ reps: [RawRep]) -> Clip {
        let done = expectation(description: "ingest")
        var result: Clip?
        store.ingest(CapturedClipboard(snapshot: RawSnapshot(changeCount: 1, allTypes: [], items: [reps]),
                                       sourceBundleID: nil, sourceAppName: nil, capturedAt: Date())) { clip, _ in
            result = clip; done.fulfill()
        }
        wait(for: [done], timeout: 5)
        store.flush()
        return result!
    }

    private func poll(_ seconds: TimeInterval, until condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
    }

    func testL8_hostileStoredClipsThroughRealPanelNeverReachQuickLookOrLoopback() {
        let base = tmp.appendingPathComponent("data")
        let store = ClipStore(baseDir: base); store.load()
        let root = tmp.appendingPathComponent("preview")
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let presenter = QuickLookPanelPresenter()
        let controller = QuickLookController(presenter: presenter,
            makeTemp: { PreviewTempDir(root: root, dataDir: base) })
        defer { controller.close() }
        let host = "http://127.0.0.1:\(server.port)"
        let html = """
        <html><head><link rel="stylesheet" href="\(host)/style.css"><style>.x{background:url(\(host)/css.png)}</style></head>
        <body><img src="\(host)/img.png" srcset="\(host)/two.png 2x"><script src="\(host)/script.js"></script>
        <iframe src="\(host)/frame"></iframe><object data="\(host)/object"></object><embed src="\(host)/embed">
        <meta http-equiv="refresh" content="0;url=\(host)/refresh"><video poster="\(host)/poster.png"></video>
        <svg><image href="\(host)/svg.png"/></svg><p>Visible HTML</p></body></html>
        """
        let plain = "Copied snippet:\n<img src=\"\(host)/plain.png\">"
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVQIHWP4z8DwHwAFgAI/ScL3WQAAAABJRU5ErkJggg==")!
        let pngHex = png.map { String(format: "%02x", $0) }.joined()
        let deep = String(repeating: "{", count: 1_000) + "deep" + String(repeating: "}", count: 1_000)
        let rtf = """
        {\\rtf1\\ansi Visible RTF\\par\\par
        {\\field{\\*\\fldinst INCLUDEPICTURE "\(host)/rtf.png"}}
        {\\field{\\*\\fldinst HYPERLINK "\(host)/link"}{\\fldrslt link}}
        {\\*\\shppict{\\pict\\pngblip \(pngHex)}}{\\nonshppict{\\pict linked \(host)/shape.png}}
        {\\object{\\*\\objdata 010203}}\\par \(deep)}
        """
        let cases: [([RawRep], String, Bool)] = [
            ([RawRep(type: ClipTypes.html, data: Data(html.utf8))], "Visible HTML", false),
            ([textRep(plain)], plain, false),
            ([RawRep(type: ClipTypes.rtf, data: Data(rtf.utf8))], "Visible RTF\n\nlink\ndeep", true),
        ]

        for (reps, expected, shouldBeAttributed) in cases {
            let before = server.requestLines.count
            let clip = ingest(store, reps)
            controller.openClips([clip], store: store, owner: .shelf)
            poll(3) { controller.isShowing }
            presenter.debugPanel?.setFrameOrigin(NSPoint(x: -30_000, y: 0))
            poll(3) { server.requestLines.count > before }
            let requests = Array(server.requestLines.dropFirst(before))
            XCTAssertTrue(requests.isEmpty, requests.joined(separator: "\n"))
            XCTAssertNil(presenter.debugQuickLookItem)
            XCTAssertEqual(presenter.debugDisplayedText, expected)
            if shouldBeAttributed {
                guard let attributed = presenter.debugDisplayedAttributedText else {
                    XCTFail("RTF must be drawn through the attributed path")
                    controller.close()
                    continue
                }
                XCTAssertFalse(attributed.string.contains("\u{FFFC}"))
                attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attributes, _, _ in
                    XCTAssertNil(attributes[.attachment])
                    XCTAssertNil(attributes[.link])
                    XCTAssertNil(attributes[.cursor])
                    XCTAssertNil(attributes[.toolTip])
                }
            }
            XCTAssertFalse(presenter.debugPanel?.canBecomeKey ?? true)
            controller.close()
        }
    }

    func testL8_ownedShelfRTFStaysOnQuickLookWithoutLoopbackRequests() throws {
        let host = "http://127.0.0.1:\(server.port)"
        let file = tmp.appendingPathComponent("owned.rtf")
        let rtf = "{\\rtf1\\ansi {\\field{\\*\\fldinst INCLUDEPICTURE \"\(host)/owned.png\"}}visible}"
        try Data(rtf.utf8).write(to: file)
        let item = ShelfItem(id: UUID(), url: file, bookmark: Data(), ownedCopy: true)
        XCTAssertEqual(ShelfSafePreview.content(for: item), .quickLook(file))
        let presenter = QuickLookPanelPresenter()
        defer { presenter.close() }
        let before = server.requestLines.count
        presenter.show(PreviewSession(entries: [ShelfSafePreview.content(for: item)], index: 0))
        presenter.debugPanel?.setFrameOrigin(NSPoint(x: -30_000, y: 0))
        poll(3) { server.requestLines.count > before }
        XCTAssertTrue(Array(server.requestLines.dropFirst(before)).isEmpty)
        XCTAssertEqual(presenter.debugQuickLookItem, file)
        XCTAssertNil(presenter.debugDisplayedText)
    }
}

@MainActor
final class QuickLookNetworkControlTests: XCTestCase {
    private var tmp: URL!
    private var server: PreviewLoopbackServer!

    override func setUpWithError() throws {
        guard ProcessInfo.processInfo.environment["SHAKEBOARD_QL_CONTROL"] == "1" else {
            throw XCTSkip("set SHAKEBOARD_QL_CONTROL=1 to run the Quick Look network control")
        }
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ShakeBoardQLControl-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        server = try PreviewLoopbackServer()
    }

    override func tearDownWithError() throws {
        server?.stop()
        if let tmp { try? FileManager.default.removeItem(at: tmp) }
    }

    /// These opt-in controls document the observed macOS file-type boundary. HTML and web locations fetch;
    /// a real text file containing HTML syntax does not. Product safety does not depend on that boundary.
    private func preview(_ url: URL, expectingRequest: Bool) -> [String] {
        let panel = PreviewPanel(contentRect: NSRect(x: -30_000, y: 0, width: 600, height: 400),
                                 styleMask: [.nonactivatingPanel, .borderless], backing: .buffered, defer: false)
        let view = QLPreviewView(frame: panel.contentView?.bounds ?? .zero, style: .normal)!
        panel.contentView = view
        panel.orderFrontRegardless()
        let before = server.requestLines.count
        view.previewItem = url as NSURL
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            if expectingRequest && server.requestLines.count > before { break }
            RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        }
        let requests = Array(server.requestLines.dropFirst(before))
        view.previewItem = nil
        panel.orderOut(nil)
        return requests
    }

    func testControl_realQuickLookFetchesHostileHTML() throws {
        let host = "http://127.0.0.1:\(server.port)"
        let url = tmp.appendingPathComponent("control.html")
        let contents = "<html><img src=\"\(host)/html.png\"><link rel=\"stylesheet\" href=\"\(host)/style.css\"></html>"
        try Data(contents.utf8).write(to: url)
        XCTAssertFalse(preview(url, expectingRequest: true).isEmpty)
    }

    func testControl_realQuickLookFetchesWebLocationTarget() throws {
        let url = tmp.appendingPathComponent("control.webloc")
        let plist = try PropertyListSerialization.data(
            fromPropertyList: ["URL": "http://127.0.0.1:\(server.port)/webloc"], format: .xml, options: 0)
        try plist.write(to: url)
        XCTAssertFalse(preview(url, expectingRequest: true).isEmpty)
    }

    func testControl_realQuickLookDoesNotFetchBareHTMLInRealTextFile() throws {
        let host = "http://127.0.0.1:\(server.port)"
        let url = tmp.appendingPathComponent("control.txt")
        try Data("Copied snippet:\n<img src=\"\(host)/text.png\">".utf8).write(to: url)
        XCTAssertTrue(preview(url, expectingRequest: false).isEmpty)
    }
}
