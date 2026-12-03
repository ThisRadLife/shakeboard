//
//  SafePreviewTests.swift
//  L8: copied text, HTML, RTF, and links must never be rendered by Quick Look.
//

import XCTest
import AppKit
import UniformTypeIdentifiers
@testable import ShakeBoard

private final class HTMLMeasurementBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (HTMLPlainTextExtractor.Measurement, TimeInterval)?

    func store(_ value: (HTMLPlainTextExtractor.Measurement, TimeInterval)) {
        lock.lock()
        stored = value
        lock.unlock()
    }

    func load() -> (HTMLPlainTextExtractor.Measurement, TimeInterval)? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

@MainActor
final class SafePreviewTests: XCTestCase {
    private var tmp: URL!
    private var store: ClipStore!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("ShakeBoardSafePreview-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        store = ClipStore(baseDir: tmp.appendingPathComponent("data"))
        store.load()
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    private func ingest(_ items: [[RawRep]]) -> Clip {
        let done = expectation(description: "ingest")
        var result: Clip?
        store.ingest(CapturedClipboard(snapshot: RawSnapshot(changeCount: 1, allTypes: [], items: items),
                                       sourceBundleID: nil, sourceAppName: nil, capturedAt: Date())) { clip, _ in
            result = clip
            done.fulfill()
        }
        wait(for: [done], timeout: 5)
        store.flush()
        return result!
    }

    private func textFormat(_ clip: Clip, file: StaticString = #filePath, line: UInt = #line) -> TextPreviewFormat? {
        guard let source = ClipPreviewResolver.plan(for: clip, store: store).first else {
            XCTFail("missing preview plan", file: file, line: line)
            return nil
        }
        guard case .text(let text) = source.kind else {
            XCTFail("text and URL clips must be structurally routed to native text", file: file, line: line)
            return nil
        }
        return text.format
    }

    func testL8_textRoutingPrefersRTFThenPlainThenHTMLThenURLAndCarriesFallbacks() {
        let plain = textRep("exact plain")
        let html = RawRep(type: ClipTypes.html, data: Data("<b>html</b>".utf8))
        let rtf = RawRep(type: ClipTypes.rtf, data: Data("{\\rtf1 rtf}".utf8))
        let url = RawRep(type: ClipTypes.url, data: Data("https://example.invalid/".utf8))

        let all = ingest([[plain, html, rtf, url]])
        guard let planned = ClipPreviewResolver.plan(for: all, store: store).first,
              case .text(let source) = planned.kind else { return XCTFail("missing text plan") }
        XCTAssertEqual(source.format, .rtf)
        XCTAssertEqual(source.fallbacks.map(\.format), [.plainText, .html, .url])
        XCTAssertEqual(textFormat(ingest([[rtf, html]])), .rtf)
        XCTAssertEqual(textFormat(ingest([[html]])), .html)
        XCTAssertEqual(textFormat(ingest([[url]])), .url)
    }

    func testL8_everyTextAndURLCombinationAvoidsQuickLookIncludingMultipleItems() {
        let cases: [[[RawRep]]] = [
            [[textRep("plain")]],
            [[RawRep(type: ClipTypes.html, data: Data("<p>html</p>".utf8))]],
            [[RawRep(type: ClipTypes.rtf, data: Data("{\\rtf1 rtf}".utf8))]],
            [[textRep("plain"), RawRep(type: ClipTypes.html, data: Data("<b>html</b>".utf8)),
              RawRep(type: ClipTypes.rtf, data: Data("{\\rtf1 rtf}".utf8))]],
            [[RawRep(type: ClipTypes.url, data: Data("https://example.invalid/".utf8))]],
            [[RawRep(type: ClipTypes.url, data: Data("https://example.invalid/".utf8)), textRep("label")]],
            [[textRep("text"), RawRep(type: ClipTypes.png, data: imageData(2, 2, type: .png))]],
            [[textRep("one")], [textRep("two")]],
        ]

        for reps in cases {
            let clip = ingest(reps)
            let temp = PreviewTempDir(root: tmp, dataDir: tmp.appendingPathComponent("data"))!
            defer { temp.remove() }
            let entries = ClipPreviewResolver.materialize(ClipPreviewResolver.plan(for: clip, store: store), into: temp)
            XCTAssertFalse(entries.contains { $0.quickLookURL != nil }, "\(clip.kind) reached Quick Look")
            XCTAssertTrue(entries.contains { if case .text = $0 { return true }; return false })
        }
    }

    func testL8_filesRemainQuickLook() throws {
        let file = tmp.appendingPathComponent("real.pdf")
        try Data("pdf".utf8).write(to: file)
        let clip = ingest([[RawRep(type: ClipTypes.fileURL, data: Data(file.absoluteString.utf8))]])
        let temp = PreviewTempDir(root: tmp, dataDir: tmp.appendingPathComponent("data"))!
        defer { temp.remove() }
        let entries = ClipPreviewResolver.materialize(ClipPreviewResolver.plan(for: clip, store: store), into: temp)
        XCTAssertEqual(entries, [.quickLook(file)])
    }

    func testL8_textMaterializationCreatesNoQuickLookHardLink() throws {
        let file = tmp.appendingPathComponent("sidecar.bin")
        try Data("plain".utf8).write(to: file)
        let source = TextPreviewSource(url: file, format: .plainText, title: "plain.txt")
        let temp = PreviewTempDir(root: tmp, dataDir: tmp.appendingPathComponent("data"))!
        defer { temp.remove() }
        let entries = ClipPreviewResolver.materialize([PreviewSource(kind: .text(source), name: "plain.txt")], into: temp)
        XCTAssertEqual(entries, [.text(source)])
        XCTAssertTrue((try FileManager.default.contentsOfDirectory(atPath: temp.url.path)).isEmpty)
    }

    func testL8_plainTextPreservesLineBreaksAndTabs() {
        let input = "first\n\tsecond\r\nthird\tfourth \u{1F469}\u{200D}\u{1F469}"
        let source = TextPreviewSource(url: tmp.appendingPathComponent("plain.txt"),
                                       format: .plainText, title: "plain.txt")
        let text = SafeTextPreview.load(source) { _, _ in Data(input.utf8) }
        XCTAssertEqual(text, input)
    }

    func testL8_htmlScannerDropsActiveContentShowsSVGTextAndDecodesSafeEntities() {
        let html = """
        <!doctype html><head><title>secret</title><style>.x{background:url(http://bad)}</style></head>
        <p>Hello&nbsp;&amp; &#x41; &#65; &#x202E;</p><script>hidden()</script><noscript>no</noscript>
        <template>template</template><svg><text>svg</text></svg><ul><li>One</li><li>Two<br>line</li></ul>
        <!-- comment --><![CDATA[hidden]]><?instruction nope?>
        """
        XCTAssertEqual(HTMLPlainTextExtractor.extract(html), "Hello & A A\n\nsvg\nOne\nTwo\nline")
    }

    private func extractLinear(_ html: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        XCTAssertGreaterThanOrEqual(html.utf8.count, 1_900_000, file: file, line: line)
        let start = Date()
        let result = HTMLPlainTextExtractor.extract(html)
        XCTAssertLessThan(Date().timeIntervalSince(start), 3, "scanner must stay linear", file: file, line: line)
        return result
    }

    private func extractMeasuredWithDeadline(
        _ html: String,
        budgetOverride: Int? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> (HTMLPlainTextExtractor.Measurement, TimeInterval) {
        let finished = expectation(description: "measured HTML extraction finishes")
        let box = HTMLMeasurementBox()
        DispatchQueue.global(qos: .userInitiated).async {
            let start = Date()
            let measurement = HTMLPlainTextExtractor.extractMeasured(html, budgetOverride: budgetOverride)
            box.store((measurement, Date().timeIntervalSince(start)))
            finished.fulfill()
        }
        wait(for: [finished], timeout: 3)
        guard let result = box.load() else {
            XCTFail("measured HTML extraction hung for at least 3 seconds", file: file, line: line)
            return (HTMLPlainTextExtractor.Measurement(text: "", work: 0, budget: 0, exhausted: false), 3)
        }
        XCTAssertEqual(result.0.budget, budgetOverride ?? (8 * html.utf8.count + 4096),
                       "measurement must report the exact shared budget", file: file, line: line)
        XCTAssertLessThan(result.1, 3, "measured HTML extraction must finish within 3 seconds",
                          file: file, line: line)
        return result
    }

    private func assertHostileMeasurement(
        _ html: String,
        outputAtLeast minimumOutputBytes: Int,
        reason: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertGreaterThanOrEqual(html.utf8.count, 1_900_000, file: file, line: line)
        let (measurement, _) = extractMeasuredWithDeadline(html, file: file, line: line)
        XCTAssertGreaterThan(measurement.work, 0, "work must be a real measured count", file: file, line: line)
        XCTAssertLessThanOrEqual(measurement.work, measurement.budget,
                                 "the shared budget bounds all lookahead work", file: file, line: line)
        XCTAssertGreaterThanOrEqual(measurement.text.utf8.count, minimumOutputBytes, reason,
                                    file: file, line: line)
    }

    func testL8_htmlSharedBudgetBoundsRepeatedUnclosedCDATA() {
        let html = String(repeating: "<![CDATA[", count: 215_000)
        assertHostileMeasurement(
            html, outputAtLeast: html.utf8.count / 4,
            reason: "after exhaustion, the repeated unclosed CDATA openers are literal text, so most bytes remain"
        )
    }

    func testL8_htmlSharedBudgetBoundsTagsWithNoGreaterThan() {
        let html = String(repeating: "<a<a", count: 500_000)
        assertHostileMeasurement(
            html, outputAtLeast: html.utf8.count / 4,
            reason: "after exhaustion, every bare tag prefix is literal text instead of being discarded"
        )
    }

    func testL8_htmlSharedBudgetBoundsPairedQuotesWithNoTagEnd() {
        let html = String(repeating: "<a \"<a \"", count: 250_000)
        assertHostileMeasurement(
            html, outputAtLeast: html.utf8.count / 4,
            reason: "paired quotes contain no tag end, and the literal fallback preserves the remaining prefixes"
        )
    }

    func testL8_htmlSharedBudgetBoundsGreaterThanFallbackAfterNoQuoteMemo() {
        let html = String(repeating: "<a \"", count: 500_001)
        assertHostileMeasurement(
            html, outputAtLeast: html.utf8.count / 4,
            reason: "the odd final quote seeds noQuoteAfter, then the literal fallback preserves the remaining input"
        )
    }

    func testL8_htmlSharedBudgetBoundsClosingTagWithNoTagEnd() {
        let html = String(repeating: "<script>x</script", count: 112_000)
        assertHostileMeasurement(
            html, outputAtLeast: html.utf8.count / 20,
            reason: "each malformed close consumes through the next opener's greater-than, but its visible x remains"
        )
    }

    func testL8_htmlSharedBudgetBoundsMixedDistinctUnclosedConstructs() {
        let unit = "<!--open <![CDATA[open <a \"<a '<script>script-visible<style>style-visible" +
            "<title>title-visible<template>template-visible<noscript>noscript-visible<textarea>textarea-visible<a bare"
        let html = String(repeating: unit, count: 12_000)
        XCTAssertGreaterThanOrEqual(html.utf8.count, 1_900_000)
        let (measurement, _) = extractMeasuredWithDeadline(html)
        XCTAssertGreaterThan(measurement.work, 0, "work must be a real measured count")
        XCTAssertLessThanOrEqual(measurement.work, measurement.budget, "all construct types share one budget")
        XCTAssertTrue(measurement.text.contains("<![CDATA[open"), "the literal tail keeps a CDATA fragment")
        XCTAssertTrue(measurement.text.contains("<script>script-visible"),
                      "the literal tail exposes script text instead of silently hiding it")
        XCTAssertTrue(measurement.text.contains("<textarea>textarea-visible<a bare"),
                      "the literal tail keeps RCDATA and bare-tag fragments")
    }

    func testL8_htmlBudgetExhaustionEmitsDecodedLiteralRemainder() {
        let html = "<p>before &amp; normal</p><div>still normal</div>" +
            "<script>hidden becomes visible &amp; decoded <b>literal tail</b> after script"
        let (measurement, _) = extractMeasuredWithDeadline(html, budgetOverride: 64)
        XCTAssertTrue(measurement.exhausted)
        XCTAssertTrue(measurement.text.hasPrefix("before & normal\nstill normal"),
                      "content before exhaustion still follows normal tag and entity rules")
        XCTAssertTrue(measurement.text.contains("<script>hidden becomes visible & decoded <b>literal tail</b>"),
                      "the entire remainder is literal while entities still decode")
        XCTAssertTrue(measurement.text.hasSuffix("after script"))
        XCTAssertLessThanOrEqual(measurement.work, measurement.budget + 64,
                                 "one helper may discover exhaustion after a final step of at most 64 bytes")
    }

    func testL8_htmlMeasuredExtractionIsDeterministicAndMatchesExtract() {
        let html = "<div>alpha &amp; beta</div><script>hidden</script><p>omega</p>"
        let (first, _) = extractMeasuredWithDeadline(html)
        let (second, _) = extractMeasuredWithDeadline(html)
        XCTAssertEqual(first.work, second.work)
        XCTAssertEqual(first.text, second.text)
        XCTAssertEqual(HTMLPlainTextExtractor.extract(html), first.text)
    }

    func testL8_htmlOrdinaryLargeDocumentStaysFarBelowSharedBudget() {
        let unit = "<div class=\"card\" data-x='a>b'><span title=\"x>y\">Card &amp; detail</span>" +
            "<ul><li data-x='one'>First</li><li data-x=\"two\">Second</li></ul>" +
            "<table><tr><td data-x='cell'>Cell</td><td>Value</td></tr></table>" +
            "<p class='body'>Paragraph &copy; text</p><h2 data-x=\"heading\">Heading</h2>" +
            "<pre> pre line\n  second line\tend </pre>" +
            "<!-- ordinary comment --><script>const x = '<b>'; if (x > '') { ok(); }</script>" +
            "<style>.card::before { content: '>'; }</style>" +
            "<svg viewBox='0 0 10 10'><text x=\"1\" y='2'>SVG label</text></svg></div>"
        let html = "<h2>START SENTINEL</h2>" + String(repeating: unit, count: 4_200) +
            "<p>END SENTINEL &amp; done</p>"
        XCTAssertGreaterThanOrEqual(html.utf8.count, 1_900_000)
        let (measurement, _) = extractMeasuredWithDeadline(html)
        XCTAssertFalse(measurement.exhausted, "ordinary closed markup must fit the default budget")
        XCTAssertGreaterThan(measurement.work, 0, "work must be a real measured count")
        XCTAssertLessThan(measurement.work, measurement.budget / 2,
                          "ordinary markup should use well under half of the defensive budget")
        XCTAssertTrue(measurement.text.contains("START SENTINEL"))
        XCTAssertTrue(measurement.text.contains("Card & detail"))
        XCTAssertTrue(measurement.text.contains("SVG label"))
        XCTAssertTrue(measurement.text.contains("END SENTINEL & done"))
        XCTAssertFalse(measurement.text.contains("const x"), "closed script content remains hidden")
    }

    func testL8_htmlHeadIsVisibleAndVoidOrUnclosedHiddenTagsDoNotSwallowTheDocument() {
        let html = "<head>head text<title>title</title></head><script/>after<style />more<svg/><template/>tail"
        XCTAssertEqual(HTMLPlainTextExtractor.extract(html), "head textaftermoretail")
        let hostile = "<head>" + String(repeating: "x", count: 1_999_990) + "visible"
        XCTAssertTrue(extractLinear(hostile).hasSuffix("visible"))
    }

    func testL8_htmlRawTextAndRCDATAEndOnlyAtMatchingCaseInsensitiveClose() {
        let html = "<script>if (a<b && x > y) { s = \"</p>\"; }</ScRiPt>after" +
            "<style>.x::before { content: '<b>'; }</STYLE>more" +
            "<title>x <b> &amp; y</TITLE><textarea>a <b> &amp; c</TEXTAREA>tail"
        XCTAssertEqual(HTMLPlainTextExtractor.extract(html), "aftermorea <b> & ctail")
        let hostile = "<script>" + String(repeating: "if(a<b && x>y);", count: 130_000) + "</SCRIPT>visible"
        XCTAssertEqual(extractLinear(hostile), "visible")
        let unclosed = String(repeating: "<script>", count: 250_000) + "visible"
        XCTAssertTrue(extractLinear(unclosed).hasSuffix("visible"), "missing close is memoized and never hides the tail")
    }

    func testL8_htmlLiteralLessThanIsText() {
        XCTAssertEqual(HTMLPlainTextExtractor.extract("a < b and 1<2 and x <= y"), "a < b and 1<2 and x <= y")
        let hostile = String(repeating: "1<2 ", count: 500_000)
        let result = extractLinear(hostile)
        XCTAssertTrue(result.hasPrefix("1<2 1<2"))
        XCTAssertTrue(result.hasSuffix("1<2"))
    }

    func testL8_htmlQuotedGreaterThanAndUnterminatedQuotesDoNotDropTheRest() {
        XCTAssertEqual(HTMLPlainTextExtractor.extract("<a title=\"x>y\">link</a><b title='q>r'>tail</b>"),
                       "linktail")
        XCTAssertEqual(HTMLPlainTextExtractor.extract("before<a title=\"unterminated>after"), "beforeafter")
        let hostile = String(repeating: "<a title=\"", count: 200_000) + ">visible"
        XCTAssertEqual(extractLinear(hostile), "visible")
    }

    func testL8_htmlEntitiesKeepUnknownsAndDecodeHTML4Latin1CaseSensitively() {
        let names = [
            "nbsp", "iexcl", "cent", "pound", "curren", "yen", "brvbar", "sect", "uml", "copy", "ordf", "laquo",
            "not", "shy", "reg", "macr", "deg", "plusmn", "sup2", "sup3", "acute", "micro", "para", "middot",
            "cedil", "sup1", "ordm", "raquo", "frac14", "frac12", "frac34", "iquest", "Agrave", "Aacute", "Acirc",
            "Atilde", "Auml", "Aring", "AElig", "Ccedil", "Egrave", "Eacute", "Ecirc", "Euml", "Igrave", "Iacute",
            "Icirc", "Iuml", "ETH", "Ntilde", "Ograve", "Oacute", "Ocirc", "Otilde", "Ouml", "times", "Oslash",
            "Ugrave", "Uacute", "Ucirc", "Uuml", "Yacute", "THORN", "szlig", "agrave", "aacute", "acirc", "atilde",
            "auml", "aring", "aelig", "ccedil", "egrave", "eacute", "ecirc", "euml", "igrave", "iacute", "icirc",
            "iuml", "eth", "ntilde", "ograve", "oacute", "ocirc", "otilde", "ouml", "divide", "oslash", "ugrave",
            "uacute", "ucirc", "uuml", "yacute", "thorn", "yuml",
        ]
        let entities = names.map { "&\($0);" }.joined()
        let expected = String((160...255).compactMap { Unicode.Scalar($0) }.map { Character(String($0)) })
        XCTAssertEqual(HTMLPlainTextExtractor.extract(entities), expected)
        XCTAssertEqual(HTMLPlainTextExtractor.extract("&foo; & &Eacute; &eacute;"), "&foo; & \u{00C9} \u{00E9}")
        XCTAssertEqual(HTMLPlainTextExtractor.extract("&hellip;&mdash;&ndash;&lsquo;&rsquo;&ldquo;&rdquo;&euro;&trade;"),
                       "\u{2026}\u{2014}\u{2013}\u{2018}\u{2019}\u{201C}\u{201D}\u{20AC}\u{2122}")
        XCTAssertEqual(HTMLPlainTextExtractor.extract("&#0; &#x1F; &#x202E; &#x110000;"),
                       "")
        XCTAssertEqual(HTMLPlainTextExtractor.extract("a\u{202E}b\u{200B}c"), "abc")
        let hostile = String(repeating: "&unknown;", count: 212_000)
        XCTAssertTrue(extractLinear(hostile).hasPrefix("&unknown;&unknown;"))
    }

    func testL8_htmlKeepsLiteralAndNumericJoiners() {
        let family = "\u{1F469}\u{200D}\u{1F469}\u{200D}\u{1F467}"
        let persian = "\u{0644}\u{200C}\u{0627}"
        XCTAssertEqual(HTMLPlainTextExtractor.extract(family + " " + persian), family + " " + persian)

        let numeric = "\u{1F469}&#x200D;\u{1F469}&#8205;\u{1F467} " +
            "\u{0644}&#x200C;\u{0627} \u{0644}&#8204;\u{0627}"
        XCTAssertEqual(HTMLPlainTextExtractor.extract(numeric), family + " " + persian + " " + persian)
    }

    func testL8_htmlStillDropsUnsafeFormatScalars() {
        let literal = "a\u{202A}\u{202B}\u{202C}\u{202D}\u{202E}" +
            "\u{2066}\u{2067}\u{2068}\u{2069}\u{200B}\u{200E}\u{200F}" +
            "\u{2060}\u{2061}\u{2062}\u{2063}\u{2064}\u{FEFF}\u{00AD}b"
        XCTAssertEqual(HTMLPlainTextExtractor.extract(literal), "ab")
        XCTAssertEqual(HTMLPlainTextExtractor.extract("a&#x202E;&#8238;&#x200B;b"), "ab")
        XCTAssertEqual(HTMLPlainTextExtractor.extract("a&shy;b"), "a\u{00AD}b")
    }

    func testL8_htmlMismatchedAndStrayClosingTagsNeverChangeVisibility() {
        XCTAssertEqual(HTMLPlainTextExtractor.extract("</script>one<script>hidden</style>two</script>three</template>"),
                       "onethree")
        let hostile = "<script>hidden</style>" + String(repeating: "v", count: 1_999_980)
        XCTAssertTrue(extractLinear(hostile).hasSuffix("vvvv"))
    }

    func testL8_htmlBlockStructureAndPreWhitespaceArePreserved() {
        let html = "<p>one</p><p>two</p><h2>head</h2><blockquote>quote</blockquote>" +
            "<div>div</div><li>item</li><tr><td>cell</td></tr><pre> a\n\n  b\t c </pre><table>table</table>"
        XCTAssertEqual(HTMLPlainTextExtractor.extract(html),
                       "one\n\ntwo\n\nhead\n\nquote\ndiv\nitem\ncell\n a\n\n  b\t c \n\ntable")
        let body = String(repeating: " a\n\n  b\t", count: 250_000)
        let result = extractLinear("<pre>\(body)</pre>")
        XCTAssertTrue(result.hasPrefix(" a\n\n  b\t a\n\n"))
    }

    func testL8_rtfFallbackKeepsBlankLinesAndJoinersButDropsUnsafeScalars() {
        let deep = String(repeating: "{", count: 10_000) + "deep" + String(repeating: "}", count: 10_000)
        let hostile = """
        {\\rtf1\\ansi visible \\u65532? tail\\line\\line
        {\\field{\\*\\fldinst INCLUDEPICTURE "http://127.0.0.1:9/x.png"}}
        {\\field{\\*\\fldinst HYPERLINK "http://127.0.0.1:9/"}{\\fldrslt link}}\\par
        {\\*\\shppict{\\pict linked-picture}}{\\object{\\*\\objdata 010203}}
        {\\*\\bkmkstart mark}\\unknown999999999 \\u8203?\\u1?\\u8238?value \\u8205?\\u8204?\(deep)}
        """
        let text = RTFPlainTextExtractor.extract(Data(hostile.utf8))
        XCTAssertEqual(text, "visible  tail\n\nlink\nvalue \u{200D}\u{200C}deep")
        XCTAssertFalse(text?.contains("\u{FFFC}") ?? true)
        XCTAssertFalse(text?.contains("\u{200B}") ?? true)
        XCTAssertFalse(text?.contains("\u{0001}") ?? true)
        XCTAssertFalse(text?.contains("\u{202E}") ?? true)
    }

    func testL8_textReadUsesFixedBudgetAndAppendsTruncationFooter() throws {
        let file = tmp.appendingPathComponent("large.txt")
        try Data(repeating: 65, count: 400_000).write(to: file)
        let source = TextPreviewSource(url: file, format: .plainText, title: "large.txt")
        var requested = 0
        let text = SafeTextPreview.load(source) { url, limit in
            requested = limit
            return try? Data(contentsOf: url).prefix(limit)
        }
        XCTAssertEqual(requested, SafeTextPreview.plainByteLimit)
        XCTAssertEqual(text?.count, SafeTextPreview.characterLimit + SafeTextPreview.truncatedFooter.count)
        XCTAssertTrue(text?.hasSuffix(SafeTextPreview.truncatedFooter) ?? false)
    }

    func testL8_rtfParseFailureFallsBackThroughPlainHTMLAndURL() throws {
        let broken = tmp.appendingPathComponent("broken.rtf")
        let plain = tmp.appendingPathComponent("fallback.txt")
        let html = tmp.appendingPathComponent("fallback.html")
        let url = tmp.appendingPathComponent("fallback.url")
        try Data([0, 1, 2, 3]).write(to: broken)
        try Data("plain fallback".utf8).write(to: plain)
        try Data("<p>html fallback</p>".utf8).write(to: html)
        try Data("https://example.invalid/fallback".utf8).write(to: url)
        func source(_ fallbacks: [TextPreviewCandidate]) -> TextPreviewSource {
            TextPreviewSource(url: broken, format: .rtf, title: "broken.rtf", fallbacks: fallbacks)
        }
        XCTAssertEqual(SafeTextPreview.loadPayload(source([
            TextPreviewCandidate(url: plain, format: .plainText),
            TextPreviewCandidate(url: html, format: .html),
            TextPreviewCandidate(url: url, format: .url),
        ]))?.string, "plain fallback")
        XCTAssertEqual(SafeTextPreview.loadPayload(source([
            TextPreviewCandidate(url: html, format: .html),
            TextPreviewCandidate(url: url, format: .url),
        ]))?.string, "html fallback")
        XCTAssertEqual(SafeTextPreview.loadPayload(source([
            TextPreviewCandidate(url: url, format: .url),
        ]))?.string, "https://example.invalid/fallback")
        XCTAssertNil(SafeTextPreview.loadPayload(source([])))
    }

    func testL8_truncatedRTFAlwaysUsesPlainFallback() throws {
        let rtf = tmp.appendingPathComponent("large.rtf")
        let plain = tmp.appendingPathComponent("large.txt")
        let bytes = Data(("{\\rtf1 " + String(repeating: "x", count: SafeTextPreview.richByteLimit + 100) + "}").utf8)
        try bytes.write(to: rtf)
        try Data("safe fallback".utf8).write(to: plain)
        let source = TextPreviewSource(url: rtf, format: .rtf, title: "large.rtf", byteCount: bytes.count,
                                       fallbacks: [TextPreviewCandidate(url: plain, format: .plainText,
                                                                        byteCount: "safe fallback".utf8.count)])
        XCTAssertEqual(SafeTextPreview.loadPayload(source)?.string, "safe fallback")
    }

    func testL8_emptyHTMLUsesAnotherTextRepresentationOrUnavailable() throws {
        let html = tmp.appendingPathComponent("empty.html")
        let plain = tmp.appendingPathComponent("empty.txt")
        try Data("<title>hidden</title><script>hidden()</script>   \n".utf8).write(to: html)
        try Data("visible fallback".utf8).write(to: plain)
        let withFallback = TextPreviewSource(url: html, format: .html, title: "empty.html",
            fallbacks: [TextPreviewCandidate(url: plain, format: .plainText)])
        XCTAssertEqual(SafeTextPreview.loadPayload(withFallback)?.string, "visible fallback")
        XCTAssertNil(SafeTextPreview.loadPayload(TextPreviewSource(url: html, format: .html, title: "empty.html")))

        let hostile = tmp.appendingPathComponent("empty-large.html")
        try Data(("<template>" + String(repeating: " ", count: 1_999_980) + "</template>").utf8).write(to: hostile)
        let large = TextPreviewSource(url: hostile, format: .html, title: "empty-large.html",
            fallbacks: [TextPreviewCandidate(url: plain, format: .plainText)])
        let start = Date()
        XCTAssertEqual(SafeTextPreview.loadPayload(large)?.string, "visible fallback")
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }

    func testL8_rtfLoadsSanitizedAttributedFormattingAndBoundsLength() throws {
        let host = "http://127.0.0.1:9"
        let rtf = tmp.appendingPathComponent("formatted.rtf")
        let value = """
        {\\rtf1\\ansi\\deff0{\\fonttbl{\\f0 Helvetica;}{\\f1 Courier;}}
        {\\colortbl;\\red255\\green0\\blue0;}\\f0\\fs28 plain \\b bold\\b0 \\i italic\\i0 \\cf1 red\\cf0\\par
        {\\field{\\*\\fldinst HYPERLINK "\(host)/link"}{\\fldrslt linked}}
        {\\field{\\*\\fldinst INCLUDEPICTURE "\(host)/image.png"}}
        {\\*\\shppict{\\pict 010203}}{\\object{\\*\\objdata 010203}}\\f1 code}
        """
        try Data(value.utf8).write(to: rtf)
        guard case .attributed(let attributed)? = SafeTextPreview.loadPayload(
            TextPreviewSource(url: rtf, format: .rtf, title: "formatted.rtf")
        ) else { return XCTFail("RTF must load as attributed text") }
        XCTAssertTrue(attributed.string.contains("bold"))
        XCTAssertTrue(attributed.string.contains("italic"))
        XCTAssertFalse(attributed.string.contains("\u{FFFC}"))
        var unsafe = false
        attributed.enumerateAttributes(in: NSRange(location: 0, length: attributed.length)) { attributes, _, _ in
            unsafe = unsafe || attributes[.attachment] != nil || attributes[.link] != nil ||
                attributes[.cursor] != nil || attributes[.toolTip] != nil
        }
        XCTAssertFalse(unsafe)
        let bold = (attributed.attribute(.font, at: (attributed.string as NSString).range(of: "bold").location,
                                          effectiveRange: nil) as? NSFont)?.fontDescriptor.symbolicTraits
        XCTAssertTrue(bold?.contains(.bold) ?? false)
        let redIndex = (attributed.string as NSString).range(of: "red").location
        guard let red = (attributed.attribute(.foregroundColor, at: redIndex,
                                              effectiveRange: nil) as? NSColor)?.usingColorSpace(.sRGB) else {
            return XCTFail("RTF foreground color must convert to sRGB")
        }
        XCTAssertGreaterThan(red.redComponent, 0.8)
        XCTAssertLessThan(red.greenComponent, 0.3)
        XCTAssertLessThan(red.blueComponent, 0.3)
        XCTAssertGreaterThan(red.redComponent, red.greenComponent + 0.6)

        let longRTF = tmp.appendingPathComponent("long-formatted.rtf")
        try Data(("{\\rtf1 " + String(repeating: "a", count: 250_000) + "}").utf8).write(to: longRTF)
        guard case .attributed(let clipped)? = SafeTextPreview.loadPayload(
            TextPreviewSource(url: longRTF, format: .rtf, title: "long-formatted.rtf")
        ) else { return XCTFail("long RTF must remain attributed") }
        XCTAssertEqual(clipped.length, SafeTextPreview.characterLimit + SafeTextPreview.truncatedFooter.count)
        let footer = NSRange(location: SafeTextPreview.characterLimit, length: SafeTextPreview.truncatedFooter.count)
        XCTAssertNil(clipped.attribute(.link, at: footer.location, effectiveRange: nil))
    }

    func testL8_ownedRemoteCapableShelfCopiesUseSafeViewerButOriginalsRemainQuickLook() {
        let html = ["html", "htm", "xhtml"]
        let unavailable = ["mht", "mhtml", "svg", "webarchive"]
        let routed = html + unavailable + ["webloc"]
        XCTAssertEqual(ShelfSafePreview.safeViewerExtensions, Set(routed))
        for ext in html {
            let url = tmp.appendingPathComponent("owned.\(ext)")
            let owned = ShelfItem(id: UUID(), url: url, bookmark: Data(), ownedCopy: true)
            XCTAssertEqual(ShelfSafePreview.content(for: owned),
                           .text(TextPreviewSource(url: url, format: .html, title: url.lastPathComponent)))
        }
        for ext in unavailable {
            let url = tmp.appendingPathComponent("owned.\(ext)")
            let owned = ShelfItem(id: UUID(), url: url, bookmark: Data(), ownedCopy: true)
            XCTAssertEqual(ShelfSafePreview.content(for: owned), .unavailable(title: url.lastPathComponent))
        }
        let webLocation = tmp.appendingPathComponent("owned.webloc")
        let ownedWebLocation = ShelfItem(id: UUID(), url: webLocation, bookmark: Data(), ownedCopy: true)
        XCTAssertEqual(ShelfSafePreview.content(for: ownedWebLocation),
                       .text(TextPreviewSource(url: webLocation, format: .webLocation,
                                               title: webLocation.lastPathComponent)))

        for ext in routed {
            let url = tmp.appendingPathComponent("original.\(ext)")
            let original = ShelfItem(id: UUID(), url: url, bookmark: Data(), ownedCopy: false)
            XCTAssertEqual(ShelfSafePreview.content(for: original), .quickLook(url))
        }
        let quickLookExtensions = [
            "txt", "text", "md", "markdown", "xml", "eml", "rtf", "rtfd", "url", "csv", "json",
            "png", "jpg", "jpeg", "gif", "heic", "webp", "pdf",
        ]
        for ext in quickLookExtensions {
            let url = tmp.appendingPathComponent("owned.\(ext)")
            let owned = ShelfItem(id: UUID(), url: url, bookmark: Data(), ownedCopy: true)
            XCTAssertEqual(ShelfSafePreview.content(for: owned), .quickLook(url), ext)
        }
    }

    func testL8_ownedSafeViewerShelfThumbnailsNeverUseQuickLook() {
        for ext in ShelfSafePreview.safeViewerExtensions.sorted() {
            let lower = tmp.appendingPathComponent("owned.\(ext)")
            let upper = tmp.appendingPathComponent("owned.\(ext.uppercased())")
            XCTAssertFalse(ShelfThumbnails.usesQuickLook(
                for: ShelfItem(id: UUID(), url: lower, bookmark: Data(), ownedCopy: true)
            ), ext)
            XCTAssertFalse(ShelfThumbnails.usesQuickLook(
                for: ShelfItem(id: UUID(), url: upper, bookmark: Data(), ownedCopy: true)
            ), "\(ext) must be case-insensitive")
            XCTAssertTrue(ShelfThumbnails.usesQuickLook(
                for: ShelfItem(id: UUID(), url: lower, bookmark: Data(), ownedCopy: false)
            ), "bookmarked \(ext) originals keep Finder-like thumbnails")
        }

        for ext in ["png", "pdf", "txt"] {
            let url = tmp.appendingPathComponent("owned.\(ext)")
            XCTAssertTrue(ShelfThumbnails.usesQuickLook(
                for: ShelfItem(id: UUID(), url: url, bookmark: Data(), ownedCopy: true)
            ), "ordinary owned .\(ext) files keep Quick Look thumbnails")
        }
    }

    func testL8_ownedWebLocationDisplaysOnlyItsURLString() throws {
        let webLocation = tmp.appendingPathComponent("shared.webloc")
        let plist = try PropertyListSerialization.data(fromPropertyList: ["URL": "https://example.invalid/path"],
                                                       format: .xml, options: 0)
        try plist.write(to: webLocation)
        XCTAssertEqual(SafeTextPreview.load(TextPreviewSource(url: webLocation, format: .webLocation,
                                                              title: "shared.webloc")),
                       "https://example.invalid/path")
    }

    func testL8_imageRoutingRejectsDisguisedOrActiveFormats() throws {
        let fixtures: [(String, Data)] = [
            ("svg", Data("<svg><image href=\"http://127.0.0.1/x\"/></svg>".utf8)),
            ("pdf", Data("%PDF-1.4".utf8)),
            ("webarchive", Data("<?xml version=\"1.0\"?><plist><dict/></plist>".utf8)),
            ("html", Data("<img src=\"http://127.0.0.1/x\">".utf8)),
        ]
        for (name, bytes) in fixtures {
            let url = tmp.appendingPathComponent("\(name)-Image.png")
            try bytes.write(to: url)
            XCTAssertFalse(RasterPreviewValidator.isRasterImage(url), name)
        }
        let png = tmp.appendingPathComponent("real.png")
        try imageData(2, 2, type: .png).write(to: png)
        XCTAssertTrue(RasterPreviewValidator.isRasterImage(png))
    }

    func testL8_imageClipProducesQuickLookOnlyForVerifiedRasterSidecars() throws {
        func clip(bytes: Data, name: String) throws -> Clip {
            let id = UUID()
            let dir = store.payloadDir(id)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try bytes.write(to: dir.appendingPathComponent(name))
            return Clip(id: id, kind: .image, createdAt: Date(), lastUsedAt: Date(),
                        sourceBundleID: nil, sourceAppName: nil, contentHash: UUID().uuidString,
                        preview: "Image", reps: [StoredRep(item: 0, type: ClipTypes.png,
                                                            file: name, bytes: bytes.count)],
                        totalBytes: bytes.count, pixelWidth: nil, pixelHeight: nil)
        }
        let raster = try clip(bytes: imageData(2, 2, type: .png), name: "real.bin")
        let disguised = try clip(bytes: Data("<html><img src='http://127.0.0.1/x'></html>".utf8),
                                 name: "Image.png")
        for (candidate, shouldQuickLook) in [(raster, true), (disguised, false)] {
            let temp = PreviewTempDir(root: tmp, dataDir: tmp.appendingPathComponent("data"))!
            defer { temp.remove() }
            let entries = ClipPreviewResolver.materialize(ClipPreviewResolver.plan(for: candidate, store: store),
                                                           into: temp)
            XCTAssertEqual(entries.contains { $0.quickLookURL != nil }, shouldQuickLook)
            if !shouldQuickLook {
                XCTAssertTrue(entries.contains { if case .unavailable = $0 { return true }; return false })
            }
        }
    }

    func testL8_nativeTextViewIsReadOnlyPlainAndHasNoLinkOrAttachmentBehavior() {
        let view = NativeTextPreviewView(frame: NSRect(x: 0, y: 0, width: 400, height: 300))
        XCTAssertFalse(view.textView.isEditable)
        XCTAssertFalse(view.textView.isRichText)
        XCTAssertFalse(view.textView.isAutomaticLinkDetectionEnabled)
        XCTAssertFalse(view.textView.importsGraphics)
        XCTAssertEqual(view.textView.textColor, .labelColor)
    }

    private func waitForDisplay(_ presenter: QuickLookPanelPresenter, _ expected: String? = nil) {
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if let expected {
                if presenter.debugDisplayedText == expected { return }
            } else if presenter.debugDisplayedText != nil {
                return
            }
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    func testL8_plainCodeUsesMonospacedFontProseDoesNotAndRTFFormattingWins() {
        let swift = "import Foundation\nstruct Demo {\n    let value = 1\n}"
        let code = ingest([[textRep(swift)]])
        let prose = ingest([[textRep("This is ordinary prose with several words and no programming syntax.")]])
        let rtfCode = ingest([[
            RawRep(type: ClipTypes.rtf, data: Data("{\\rtf1\\ansi\\b formatted\\b0 code}".utf8)),
            textRep(swift),
        ]])
        func source(_ clip: Clip) -> TextPreviewSource {
            guard let plan = ClipPreviewResolver.plan(for: clip, store: store).first,
                  case .text(let source) = plan.kind else { fatalError("missing text source") }
            return source
        }

        let presenter = QuickLookPanelPresenter()
        defer { presenter.close() }
        presenter.show(PreviewSession(entries: [.text(source(code))], index: 0))
        waitForDisplay(presenter, swift)
        XCTAssertTrue(presenter.debugNativeView?.textView.font?.fontDescriptor.symbolicTraits.contains(.monoSpace) ?? false)

        presenter.update(PreviewSession(entries: [.text(source(prose))], index: 0))
        waitForDisplay(presenter, prose.preview)
        XCTAssertFalse(presenter.debugNativeView?.textView.font?.fontDescriptor.symbolicTraits.contains(.monoSpace) ?? true)

        let richSource = source(rtfCode)
        XCTAssertEqual(richSource.format, .rtf)
        presenter.update(PreviewSession(entries: [.text(richSource)], index: 0))
        let deadline = Date().addingTimeInterval(2)
        while presenter.debugDisplayedAttributedText == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNotNil(presenter.debugDisplayedAttributedText, "RTF formatting wins over code monospacing")
    }

    func testL8_realViewResetsRTFPlainUnavailableQuickLookAndReopenStyling() throws {
        let rtf = tmp.appendingPathComponent("styled.rtf")
        let plain = tmp.appendingPathComponent("plain.txt")
        let file = tmp.appendingPathComponent("file.pdf")
        try Data("{\\rtf1\\ansi{\\colortbl;\\red255\\green0\\blue0;}\\cf1\\b Styled\\b0}".utf8).write(to: rtf)
        try Data("plain text".utf8).write(to: plain)
        try Data("%PDF-1.4".utf8).write(to: file)
        let presenter = QuickLookPanelPresenter()
        defer { presenter.close() }
        let rich = TextPreviewSource(url: rtf, format: .rtf, title: "styled.rtf")
        let plainSource = TextPreviewSource(url: plain, format: .plainText, title: "plain.txt")

        presenter.show(PreviewSession(entries: [.text(rich)], index: 0))
        let deadline = Date().addingTimeInterval(2)
        while presenter.debugDisplayedAttributedText == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        guard let view = presenter.debugNativeView else { return XCTFail("missing native view") }
        XCTAssertEqual(view.appearance?.name, .aqua)
        XCTAssertTrue(view.drawsBackground)
        XCTAssertTrue(view.textView.drawsBackground)
        XCTAssertEqual(view.backgroundColor, .textBackgroundColor)
        view.textView.setSelectedRange(NSRange(location: min(2, view.textView.string.utf16.count), length: 0))
        view.contentView.scroll(to: NSPoint(x: 0, y: 40))

        presenter.update(PreviewSession(entries: [.text(plainSource)], index: 0))
        waitForDisplay(presenter, "plain text")
        XCTAssertNil(view.appearance)
        XCTAssertFalse(view.drawsBackground)
        XCTAssertFalse(view.textView.drawsBackground)
        let plainAttributes = view.textView.textStorage?.attributes(at: 0, effectiveRange: nil) ?? [:]
        XCTAssertEqual(plainAttributes[.foregroundColor] as? NSColor, .labelColor)
        let plainFont = plainAttributes[.font] as? NSFont
        XCTAssertEqual(plainFont, .systemFont(ofSize: NSFont.systemFontSize))
        XCTAssertFalse(plainFont?.fontDescriptor.symbolicTraits.contains(.bold) ?? true)
        XCTAssertFalse(plainFont?.fontDescriptor.symbolicTraits.contains(.italic) ?? true)
        XCTAssertNil(plainAttributes[.backgroundColor])
        XCTAssertNil(plainAttributes[.paragraphStyle])
        let fresh = NativeTextPreviewView(frame: .zero)
        XCTAssertEqual(view.textView.typingAttributes[.foregroundColor] as? NSColor,
                       fresh.textView.typingAttributes[.foregroundColor] as? NSColor)
        let typingFont = view.textView.typingAttributes[.font] as? NSFont
        XCTAssertEqual(typingFont, fresh.textView.typingAttributes[.font] as? NSFont)
        XCTAssertFalse(typingFont?.fontDescriptor.symbolicTraits.contains(.bold) ?? true)
        XCTAssertFalse(typingFont?.fontDescriptor.symbolicTraits.contains(.italic) ?? true)
        XCTAssertEqual(view.textView.selectedRange(), NSRange(location: 0, length: 0))
        XCTAssertEqual(view.contentView.bounds.origin.y, 0)

        presenter.update(PreviewSession(entries: [.unavailable(title: "gone")], index: 0))
        XCTAssertEqual(view.textView.string, "Preview unavailable")
        presenter.update(PreviewSession(entries: [.quickLook(file)], index: 0))
        XCTAssertTrue(view.isHidden)
        XCTAssertEqual(presenter.debugQuickLookItem, file)
        presenter.update(PreviewSession(entries: [.text(rich)], index: 0))
        let richAgainDeadline = Date().addingTimeInterval(2)
        while presenter.debugDisplayedAttributedText == nil && Date() < richAgainDeadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertFalse(view.isHidden)
        XCTAssertEqual(view.appearance?.name, .aqua)
        presenter.close()
        presenter.show(PreviewSession(entries: [.text(plainSource)], index: 0))
        waitForDisplay(presenter, "plain text")
        XCTAssertNil(view.appearance)
        XCTAssertNil(presenter.debugDisplayedAttributedText)
        XCTAssertFalse(view.textView.string.contains("Styled"))
    }

    func testL8_staleTextLoadCannotReplaceNewerSelection() throws {
        let loader = TextPreviewLoader()
        var displayed: [String] = []
        loader.onDisplay = { if let payload = $0 { displayed.append(payload.string) } }
        let old = tmp.appendingPathComponent("old.txt"), new = tmp.appendingPathComponent("new.txt")
        try Data("old".utf8).write(to: old)
        try Data("new".utf8).write(to: new)
        loader.load(TextPreviewSource(url: old, format: .plainText, title: "old"))
        loader.load(TextPreviewSource(url: new, format: .plainText, title: "new"))
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertEqual(displayed, ["new"])
    }

    func testL8_textExtractionRunsOffMainAndOnlyFinishedStringReturns() {
        let started = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let loader = TextPreviewLoader { _ in
            started.signal()
            _ = release.wait(timeout: .now() + 2)
            return "finished"
        }
        var displayed: String?
        loader.onDisplay = { displayed = $0?.string }
        loader.load(TextPreviewSource(url: tmp.appendingPathComponent("large.html"), format: .html, title: "large"))
        XCTAssertEqual(started.wait(timeout: .now() + 1), .success, "the background load started")
        XCTAssertNil(displayed, "main receives nothing until extraction is finished")
        release.signal()
        let deadline = Date().addingTimeInterval(1)
        while displayed == nil && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
        XCTAssertEqual(displayed, "finished")
    }

    func testL8_closedTextLoadCannotLandAndMissingPayloadFailsSoft() {
        let loader = TextPreviewLoader()
        var displayed: [String?] = []
        loader.onDisplay = { displayed.append($0?.string) }
        let missing = TextPreviewSource(url: tmp.appendingPathComponent("evicted.txt"),
                                        format: .plainText, title: "evicted.txt")
        loader.load(missing)
        loader.cancel()
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertTrue(displayed.isEmpty, "a closed preview cannot land later")

        let presenter = QuickLookPanelPresenter()
        presenter.show(PreviewSession(entries: [.text(missing)], index: 0))
        defer { presenter.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        XCTAssertNil(presenter.debugQuickLookItem)
        XCTAssertEqual(presenter.debugDisplayedText, "Preview unavailable")
    }

    func testL8_realPresenterNeverAssignsTextToQuickLook() throws {
        let file = tmp.appendingPathComponent("hostile.txt")
        try Data("<img src=\"http://127.0.0.1:9/x\">".utf8).write(to: file)
        let presenter = QuickLookPanelPresenter()
        let source = TextPreviewSource(url: file, format: .plainText, title: "hostile.txt")
        presenter.show(PreviewSession(entries: [.text(source)], index: 0))
        defer { presenter.close() }
        let deadline = Date().addingTimeInterval(1)
        while presenter.debugDisplayedText == nil && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
        XCTAssertNil(presenter.debugQuickLookItem)
        XCTAssertEqual(presenter.debugDisplayedText, "<img src=\"http://127.0.0.1:9/x\">")
        XCTAssertFalse(presenter.debugPanel?.canBecomeKey ?? true)
    }
}
