import XCTest
@testable import ShakeBoard

@MainActor
final class ShelfBookmarkTests: XCTestCase {
    private enum Failure: Error { case unavailable }

    private var tempRoot: URL!
    private var defaults: UserDefaults!
    private var suiteName: String!

    override func setUpWithError() throws {
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ShakeBoardShelfBookmarkTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        suiteName = "ShakeBoardShelfBookmarkTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDownWithError() throws {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: tempRoot)
    }

    @discardableResult
    private func makeFile(_ name: String, contents: String = "x") throws -> URL {
        let url = tempRoot.appendingPathComponent(name)
        try Data(contents.utf8).write(to: url)
        return url
    }

    private func writeShelf(id: UUID, bookmark: Data, name: String) throws {
        let object: [String: Any] = [
            "version": 1,
            "items": [[
                "id": id.uuidString,
                "bookmark": bookmark.base64EncodedString(),
                "name": name,
                "ownedCopy": false,
            ]],
        ]
        let data = try JSONSerialization.data(withJSONObject: object)
        try data.write(to: tempRoot.appendingPathComponent("shelf.json"))
    }

    private func assertSafeOptions(_ options: URL.BookmarkResolutionOptions,
                                   file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertTrue(options.contains(.withoutMounting), file: file, line: line)
        XCTAssertTrue(options.contains(.withoutUI), file: file, line: line)
    }

    func testLoadResolvesBookmarksWithoutMountingOrUI() throws {
        let file = try makeFile("load.png")
        try writeShelf(id: UUID(), bookmark: Data("load-bookmark".utf8), name: file.lastPathComponent)
        var captured: URL.BookmarkResolutionOptions = []
        let model = ShelfModel(baseDir: tempRoot, defaults: defaults, bookmarkResolver: { _, options in
            captured = options
            return (file, false)
        })

        model.load()

        XCTAssertEqual(model.items.count, 1)
        assertSafeOptions(captured)
    }

    func testDragURLResolvesBookmarksWithoutMountingOrUI() throws {
        let file = try makeFile("drag.png")
        var captured: URL.BookmarkResolutionOptions = []
        let item = ShelfItem(id: UUID(), url: file, bookmark: Data("drag-bookmark".utf8))
        let model = ShelfModel(baseDir: tempRoot, defaults: defaults, bookmarkResolver: { _, options in
            captured = options
            return (file, false)
        })

        XCTAssertNotNil(model.dragURL(for: item))
        assertSafeOptions(captured)
    }

    func testOCRShelfResolveUsesBookmarkOptionsWithoutMountingOrUI() throws {
        let file = try makeFile("ocr.png")
        let item = ShelfItem(id: UUID(), url: file, bookmark: Data("ocr-bookmark".utf8))
        var captured: URL.BookmarkResolutionOptions = []

        let metadata = OCRService.readShelfMetadata(item, resolver: { _, options in
            captured = options
            return (file, false)
        })

        XCTAssertNotNil(metadata)
        assertSafeOptions(captured)
    }

    func testUnresolvableBookmarkStaysMissingAndPersistsExactBytes() throws {
        let id = UUID()
        let bookmark = Data([0, 1, 2, 3, 254, 255])
        try writeShelf(id: id, bookmark: bookmark, name: "offline-volume.png")
        var resolveCalls = 0
        let model = ShelfModel(baseDir: tempRoot, defaults: defaults, bookmarkResolver: { _, _ in
            resolveCalls += 1
            throw Failure.unavailable
        })

        model.load()

        XCTAssertEqual(model.items.map(\.id), [id])
        XCTAssertTrue(model.items[0].missing)
        XCTAssertEqual(model.items[0].bookmark, bookmark)
        resolveCalls = 0
        XCTAssertNil(model.dragURL(for: model.items[0]))
        XCTAssertEqual(resolveCalls, 0, "a greyed missing item must not trigger another resolve")

        let another = try makeFile("another.txt")
        model.add([another])
        let raw = try Data(contentsOf: tempRoot.appendingPathComponent("shelf.json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let items = try XCTUnwrap(object["items"] as? [[String: Any]])
        let stored = try XCTUnwrap(items.first { ($0["id"] as? String)?.lowercased() == id.uuidString.lowercased() })
        XCTAssertEqual(Data(base64Encoded: try XCTUnwrap(stored["bookmark"] as? String)), bookmark)
    }

    func testUnresolvableBookmarkRecoversOnLaterLoad() throws {
        let id = UUID()
        let bookmark = Data("offline".utf8)
        let recovered = try makeFile("recovered.png")
        try writeShelf(id: id, bookmark: bookmark, name: recovered.lastPathComponent)
        let unavailable = ShelfModel(baseDir: tempRoot, defaults: defaults, bookmarkResolver: { _, _ in
            throw Failure.unavailable
        })
        unavailable.load()
        XCTAssertTrue(unavailable.items[0].missing)

        let available = ShelfModel(baseDir: tempRoot, defaults: defaults, bookmarkResolver: { data, _ in
            XCTAssertEqual(data, bookmark)
            return (recovered, false)
        })
        available.load()

        XCTAssertEqual(available.items.count, 1)
        XCTAssertFalse(available.items[0].missing)
        XCTAssertEqual(available.items[0].url, recovered)
        XCTAssertEqual(available.items[0].bookmark, bookmark)
    }

    func testStaleResolvableBookmarkIsRefreshed() throws {
        let id = UUID()
        let oldBookmark = Data("stale".utf8)
        let file = try makeFile("stale.png")
        try writeShelf(id: id, bookmark: oldBookmark, name: file.lastPathComponent)
        let model = ShelfModel(baseDir: tempRoot, defaults: defaults, bookmarkResolver: { _, _ in (file, true) })

        model.load()

        XCTAssertFalse(model.items[0].missing)
        XCTAssertNotEqual(model.items[0].bookmark, oldBookmark)
        let raw = try Data(contentsOf: tempRoot.appendingPathComponent("shelf.json"))
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: raw) as? [String: Any])
        let items = try XCTUnwrap(object["items"] as? [[String: Any]])
        let stored = try XCTUnwrap(items.first)
        XCTAssertNotEqual(Data(base64Encoded: try XCTUnwrap(stored["bookmark"] as? String)), oldBookmark)
    }
}
