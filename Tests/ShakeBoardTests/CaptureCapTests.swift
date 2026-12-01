import XCTest
import AppKit
import UniformTypeIdentifiers
@testable import ShakeBoard

private final class CountingTIFFProvider: NSObject, NSPasteboardItemDataProvider {
    private(set) var requests = 0
    let data: Data

    init(data: Data) { self.data = data }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem,
                    provideDataForType type: NSPasteboard.PasteboardType) {
        requests += 1
        item.setData(data, forType: type)
    }
}

@MainActor
final class CaptureCapTests: XCTestCase {
    private var tmp: URL!
    private var privatePasteboards: [NSPasteboard] = []

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ShakeBoardCaptureCap-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        privatePasteboards.forEach { $0.releaseGlobally() }
        try? FileManager.default.removeItem(at: tmp)
    }

    private func pasteboard(_ label: String) -> NSPasteboard {
        let pb = NSPasteboard(name: NSPasteboard.Name("ShakeBoard-\(label)-\(UUID().uuidString)"))
        pb.clearContents()
        privatePasteboards.append(pb)
        return pb
    }

    private func ingest(_ cap: CapturedClipboard, into store: ClipStore) -> Clip? {
        let done = expectation(description: "ingest")
        var result: Clip?
        store.ingest(cap) { clip, _ in result = clip; done.fulfill() }
        wait(for: [done], timeout: 5)
        store.flush()
        return result
    }

    func testM3_realThirtyMegabyteTIFFCapturesThroughFakeAndSystemWhileReadAllStaysCapped() throws {
        let tiff = imageData(3000, 2500, type: .tiff)
        XCTAssertGreaterThan(tiff.count, ClipLimits.maxRepBytes)
        XCTAssertLessThan(tiff.count, 35 * 1024 * 1024)

        let fake = FakePasteboard()
        let fakeStore = ClipStore(baseDir: tmp.appendingPathComponent("fake"))
        fakeStore.load()
        let fakeMonitor = ClipboardMonitor(pasteboard: fake, secureInput: { false },
                                           frontmost: { ("com.example.image", "Image App") })
        var fakeCapture: CapturedClipboard?
        fakeMonitor.onCapture = { fakeCapture = $0 }
        fake.set([[RawRep(type: ClipTypes.tiff, data: tiff)]])
        fakeMonitor.tick()
        XCTAssertNotNil(fakeCapture)
        if let fakeCapture {
            let fakeClip = ingest(fakeCapture, into: fakeStore)
            XCTAssertEqual(fakeClip?.kind, .image)
            XCTAssertEqual(fakeClip?.reps.map(\.type), [ClipTypes.png])
        }

        let native = pasteboard("big-tiff")
        let system = SystemPasteboard(native)
        let systemMonitor = ClipboardMonitor(pasteboard: system, secureInput: { false },
                                             frontmost: { ("com.example.image", "Image App") })
        let item = NSPasteboardItem()
        item.setData(tiff, forType: .tiff)
        native.clearContents()
        native.writeObjects([item])
        var systemCapture: CapturedClipboard?
        systemMonitor.onCapture = { systemCapture = $0 }
        systemMonitor.tick()
        XCTAssertEqual(systemCapture?.snapshot.items.first?.first?.data.count, tiff.count)

        let systemStore = ClipStore(baseDir: tmp.appendingPathComponent("system"))
        systemStore.load()
        if let systemCapture {
            let clip = ingest(systemCapture, into: systemStore)
            XCTAssertEqual(clip?.kind, .image)
            XCTAssertEqual(clip?.reps.map(\.type), [ClipTypes.png])
        } else {
            XCTFail("SystemPasteboard must pass the TIFF to the store")
        }

        XCTAssertTrue(system.readAll(maxItems: 20, maxRepBytes: ClipLimits.maxRepBytes,
                                     maxTotalBytes: 50 * 1024 * 1024).isEmpty)

        let stackStore = ClipStore(baseDir: tmp.appendingPathComponent("stack"))
        stackStore.load()
        let seed = ingest(CapturedClipboard(snapshot: RawSnapshot(changeCount: 1, allTypes: [ClipTypes.plainText],
                                                                  items: [[textRep("head")]]),
                                               sourceBundleID: nil, sourceAppName: nil, capturedAt: Date()),
                          into: stackStore)!
        let stack = PasteStack(store: stackStore, baseDir: tmp.appendingPathComponent("stack"))
        stack.pasteboard = { fake }
        let oldWriterPasteboard = ClipboardWriter.pasteboard
        let oldWriterMonitor = ClipboardWriter.monitor
        ClipboardWriter.pasteboard = fake
        ClipboardWriter.monitor = nil
        defer {
            ClipboardWriter.pasteboard = oldWriterPasteboard
            ClipboardWriter.monitor = oldWriterMonitor
        }
        let stackID = stack.newStack()
        XCTAssertTrue(stack.add(seed.id, to: stackID))
        fake.set([[RawRep(type: ClipTypes.tiff, data: tiff)]])
        XCTAssertTrue(stack.arm(stackID))
        stack.disarm()
        XCTAssertFalse(fake.items.contains { $0.contains { $0.type == ClipTypes.tiff } },
                       "the oversized original is not restored and arming does not crash")

        let payloadStore = ClipStore(baseDir: tmp.appendingPathComponent("payload"))
        payloadStore.load()
        let payloadID = UUID()
        let payload = payloadStore.payloadDir(payloadID)
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: true)
        let bytes = Data(repeating: 7, count: ClipLimits.maxRepBytes + 1)
        try bytes.write(to: payload.appendingPathComponent("0-0.bin"))
        let payloadClip = Clip(id: payloadID, kind: .image, createdAt: Date(), lastUsedAt: Date(),
                               sourceBundleID: nil, sourceAppName: nil, contentHash: "test", preview: "Image",
                               reps: [StoredRep(item: 0, type: ClipTypes.png, file: "0-0.bin", bytes: bytes.count)],
                               totalBytes: bytes.count, pixelWidth: 1, pixelHeight: 1)
        XCTAssertEqual(payloadStore.payload(for: payloadClip)?.first?.first?.data.count, bytes.count,
                       "stored sidecars are not subject to capture read caps")
    }

    func testM3_typeSpecificAndSnapshotCapsReportEveryDroppedType() {
        let limits = ClipReadLimits(defaultRepBytes: 4, imageRepBytes: 8, maxSnapshotBytes: 10)
        let pb = pasteboard("small-caps")
        let first = NSPasteboardItem()
        first.setData(Data(repeating: 1, count: 5), forType: .string)
        first.setData(Data(repeating: 2, count: 5), forType: .png)
        let second = NSPasteboardItem()
        second.setData(Data(repeating: 3, count: 6), forType: .tiff)
        pb.writeObjects([first, second])
        let snap = SystemPasteboard(pb).readSnapshot(allowed: ClipTypes.allowed, maxItems: 20, limits: limits)
        XCTAssertFalse(snap.items.flatMap { $0 }.contains { $0.type == ClipTypes.plainText })
        XCTAssertTrue(snap.items.flatMap { $0 }.contains { $0.type == ClipTypes.png })
        XCTAssertFalse(snap.items.flatMap { $0 }.contains { $0.type == ClipTypes.tiff },
                       "the next image would exceed the per-snapshot total")
        XCTAssertEqual(snap.droppedForSize, [ClipTypes.plainText, ClipTypes.tiff])

        let overImage = pasteboard("over-image-cap")
        let over = NSPasteboardItem()
        over.setData(Data(repeating: 4, count: 9), forType: .tiff)
        overImage.writeObjects([over])
        let dropped = SystemPasteboard(overImage).readSnapshot(allowed: ClipTypes.allowed, maxItems: 20, limits: limits)
        XCTAssertTrue(dropped.items.isEmpty)
        XCTAssertEqual(dropped.droppedForSize, [ClipTypes.tiff])

    }

    func testM3_pngPreventsLazyTIFFFetchButTIFFIsFetchedWithoutPNG() {
        let limits = ClipReadLimits(defaultRepBytes: 1024 * 1024, imageRepBytes: 1024 * 1024,
                                    maxSnapshotBytes: 2 * 1024 * 1024)
        let png = imageData(2, 2, type: .png)
        let tiff = imageData(2, 2, type: .tiff)

        let withPNG = pasteboard("lazy-with-png")
        let providerA = CountingTIFFProvider(data: tiff)
        let itemA = NSPasteboardItem()
        itemA.setData(png, forType: .png)
        itemA.setDataProvider(providerA, forTypes: [.tiff])
        withPNG.writeObjects([itemA])
        let snapA = SystemPasteboard(withPNG).readSnapshot(allowed: ClipTypes.allowed, maxItems: 20, limits: limits)
        XCTAssertEqual(snapA.items.first?.map(\.type), [ClipTypes.png])
        XCTAssertEqual(providerA.requests, 0)

        let withoutPNG = pasteboard("lazy-without-png")
        let providerB = CountingTIFFProvider(data: tiff)
        let itemB = NSPasteboardItem()
        itemB.setDataProvider(providerB, forTypes: [.tiff])
        withoutPNG.writeObjects([itemB])
        _ = SystemPasteboard(withoutPNG).readSnapshot(allowed: ClipTypes.allowed, maxItems: 20, limits: limits)
        XCTAssertEqual(providerB.requests, 1)
    }

}
