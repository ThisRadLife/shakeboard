//
//  SafePreview.swift
//  ShakeBoard -- typed preview content and the native text-preview seam.
//
import AppKit
import Foundation
import ImageIO

enum TextPreviewFormat: Equatable {
    case plainText
    case html
    case rtf
    case url
    case webLocation
}

struct TextPreviewCandidate: Equatable {
    let url: URL
    let format: TextPreviewFormat
    let byteCount: Int?

    init(url: URL, format: TextPreviewFormat, byteCount: Int? = nil) {
        self.url = url
        self.format = format
        self.byteCount = byteCount
    }
}

struct TextPreviewSource: Equatable {
    let primary: TextPreviewCandidate
    let fallbacks: [TextPreviewCandidate]
    let title: String
    let classificationClip: Clip?

    init(url: URL, format: TextPreviewFormat, title: String, byteCount: Int? = nil,
         fallbacks: [TextPreviewCandidate] = [], classificationClip: Clip? = nil) {
        primary = TextPreviewCandidate(url: url, format: format, byteCount: byteCount)
        self.fallbacks = fallbacks
        self.title = title
        self.classificationClip = classificationClip
    }

    init(primary: TextPreviewCandidate, fallbacks: [TextPreviewCandidate] = [], title: String,
         classificationClip: Clip? = nil) {
        self.primary = primary
        self.fallbacks = fallbacks
        self.title = title
        self.classificationClip = classificationClip
    }

    var url: URL { primary.url }
    var format: TextPreviewFormat { primary.format }
}

enum TextPreviewPayload {
    case plain(String, isCode: Bool)
    case attributed(NSAttributedString)

    var string: String {
        switch self {
        case .plain(let value, _): return value
        case .attributed(let value): return value.string
        }
    }
}

enum PreviewContent: Equatable {
    case quickLook(URL)
    case text(TextPreviewSource)
    case unavailable(title: String)

    var quickLookURL: URL? {
        guard case .quickLook(let url) = self else { return nil }
        return url
    }

    var title: String {
        switch self {
        case .quickLook(let url): return url.lastPathComponent
        case .text(let source): return source.title
        case .unavailable(let title): return title
        }
    }
}

enum SafeTextPreview {
    static let plainByteLimit = 256 * 1024
    static let richByteLimit = 2 * 1024 * 1024
    static let characterLimit = 200_000
    static let truncatedFooter = "\n\n... preview truncated"

    static func load(_ source: TextPreviewSource) -> String? {
        load(source) { url, limit in
            guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
            defer { try? handle.close() }
            return try? handle.read(upToCount: limit)
        }
    }

    static func loadPayload(_ source: TextPreviewSource) -> TextPreviewPayload? {
        for candidate in [source.primary] + source.fallbacks {
            guard let data = read(candidate) else { continue }
            switch candidate.format {
            case .rtf:
                guard !bytesWereTruncated(candidate, data: data),
                      let parsed = try? NSAttributedString(
                        data: data,
                        options: [.documentType: NSAttributedString.DocumentType.rtf],
                        documentAttributes: nil
                      ) else { continue }
                let sanitized = NSMutableAttributedString(attributedString: parsed)
                sanitize(sanitized)
                bound(sanitized)
                return .attributed(NSAttributedString(attributedString: sanitized))
            case .plainText, .url:
                let text = bounded(String(decoding: data, as: UTF8.self),
                                   truncatedBytes: bytesWereTruncated(candidate, data: data))
                return .plain(text, isCode: isCode(text, source: source))
            case .html:
                let extracted = HTMLPlainTextExtractor.extract(String(decoding: data, as: UTF8.self))
                guard !extracted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
                return .plain(bounded(extracted, truncatedBytes: bytesWereTruncated(candidate, data: data)),
                              isCode: false)
            case .webLocation:
                guard let value = webLocationURL(data), !value.isEmpty else { continue }
                return .plain(bounded(value, truncatedBytes: bytesWereTruncated(candidate, data: data)),
                              isCode: false)
            }
        }
        return nil
    }

    static func load(_ source: TextPreviewSource, read: (URL, Int) -> Data?) -> String? {
        let limit = source.format == .plainText || source.format == .url || source.format == .webLocation
            ? plainByteLimit : richByteLimit
        guard let data = read(source.url, limit) else { return nil }

        let text: String?
        switch source.format {
        case .plainText, .url:
            text = String(decoding: data, as: UTF8.self)
        case .html:
            text = HTMLPlainTextExtractor.extract(String(decoding: data, as: UTF8.self))
        case .rtf:
            text = RTFPlainTextExtractor.extract(data)
        case .webLocation:
            text = webLocationURL(data)
        }
        guard let text else { return nil }
        let clipped = String(text.prefix(characterLimit))
        let fileSize = try? source.url.resourceValues(forKeys: [.fileSizeKey]).fileSize
        let bytesWereTruncated = fileSize.map { $0 > data.count } ?? (data.count >= limit)
        return text.count > characterLimit || bytesWereTruncated ? clipped + truncatedFooter : clipped
    }

    private static func read(_ candidate: TextPreviewCandidate) -> Data? {
        let limit = candidate.format == .plainText || candidate.format == .url || candidate.format == .webLocation
            ? plainByteLimit : richByteLimit
        guard let handle = try? FileHandle(forReadingFrom: candidate.url) else { return nil }
        defer { try? handle.close() }
        return try? handle.read(upToCount: limit)
    }

    private static func bytesWereTruncated(_ candidate: TextPreviewCandidate, data: Data) -> Bool {
        if let byteCount = candidate.byteCount { return byteCount > data.count }
        if let size = try? candidate.url.resourceValues(forKeys: [.fileSizeKey]).fileSize { return size > data.count }
        let limit = candidate.format == .plainText || candidate.format == .url || candidate.format == .webLocation
            ? plainByteLimit : richByteLimit
        return data.count >= limit
    }

    private static func bounded(_ value: String, truncatedBytes: Bool) -> String {
        let clipped = String(value.prefix(characterLimit))
        return value.count > characterLimit || truncatedBytes ? clipped + truncatedFooter : clipped
    }

    private static func isCode(_ value: String, source: TextPreviewSource) -> Bool {
        guard let clip = source.classificationClip else { return false }
        return ClipClassifier.kind(of: clip, head: String(value.prefix(characterLimit))).isCode
    }

    private static let safeAttributedKeys: Set<NSAttributedString.Key> = [
        .font, .foregroundColor, .backgroundColor, .paragraphStyle, .underlineStyle, .underlineColor,
        .strikethroughStyle, .strikethroughColor, .strokeColor, .strokeWidth, .shadow, .ligature, .kern,
        .baselineOffset, .superscript, .expansion, .obliqueness,
    ]

    private static func sanitize(_ value: NSMutableAttributedString) {
        let full = NSRange(location: 0, length: value.length)
        var removals: [(NSAttributedString.Key, NSRange)] = []
        value.enumerateAttributes(in: full, options: []) { attributes, range, _ in
            for key in attributes.keys where !safeAttributedKeys.contains(key) { removals.append((key, range)) }
        }
        for (key, range) in removals { value.removeAttribute(key, range: range) }
        let string = value.string as NSString
        var ranges: [NSRange] = []
        var search = NSRange(location: 0, length: string.length)
        while search.length > 0 {
            let found = string.range(of: "\u{FFFC}", options: [], range: search)
            guard found.location != NSNotFound else { break }
            ranges.append(found)
            let next = found.location + found.length
            search = NSRange(location: next, length: string.length - next)
        }
        for range in ranges.reversed() { value.deleteCharacters(in: range) }
    }

    private static func bound(_ value: NSMutableAttributedString) {
        guard value.length > characterLimit else { return }
        value.deleteCharacters(in: NSRange(location: characterLimit, length: value.length - characterLimit))
        value.append(NSAttributedString(string: truncatedFooter, attributes: [:]))
    }

    private static func webLocationURL(_ data: Data) -> String? {
        guard let plist = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil),
              let dictionary = plist as? [String: Any], let value = dictionary["URL"] as? String else { return nil }
        return value
    }
}

enum HTMLPlainTextExtractor {
    struct Measurement {
        let text: String
        let work: Int
        let budget: Int
        let exhausted: Bool
    }

    static func extractMeasured(_ html: String, budgetOverride: Int? = nil) -> Measurement {
        let input = Array(html.utf8)
        let limit = budgetOverride ?? (8 * input.count + 4096)
        var budget = WorkBudget(limit: limit)
        var output = Output(bytes: [], pendingSpace: false, pendingBreaks: 0, inPre: false, trailingNewlines: 0)
        output.bytes.reserveCapacity(input.count)
        var missingCloseTags: Set<TagName> = []
        var noQuoteAfter: Set<UInt8> = []
        var missingCommentEnd = false
        var missingCDATAEnd = false
        var i = 0

        while i < input.count {
            guard input[i] == 60 else {
                if input[i] == 38, let entity = decodeEntity(input, at: i, budget: &budget) {
                    if let scalar = entity.scalar { output.append(scalar) }
                    i = entity.next
                } else {
                    if budget.exhausted { break }
                    i = appendLiteral(input, at: i, output: &output)
                }
                continue
            }
            guard i + 1 < input.count, let lead = budget.inspect(input, at: i + 1) else {
                if budget.exhausted { break }
                output.append(input[i]); i += 1; continue
            }
            guard isTagLead(lead) else { output.append(input[i]); i += 1; continue }
            if hasPrefix(input, at: i, needle: commentOpen, budget: &budget) {
                if !missingCommentEnd,
                   let end = find(input, from: i + commentOpen.count, needle: commentClose, budget: &budget) {
                    i = end + commentClose.count
                    continue
                }
                if budget.exhausted { break }
                missingCommentEnd = true; output.append(input[i]); i += 1; continue
            }
            if budget.exhausted { break }
            if hasPrefix(input, at: i, needle: cdataOpen, budget: &budget) {
                if !missingCDATAEnd,
                   let end = find(input, from: i + cdataOpen.count, needle: cdataClose, budget: &budget) {
                    i = end + cdataClose.count
                    continue
                }
                if budget.exhausted { break }
                missingCDATAEnd = true; output.append(input[i]); i += 1; continue
            }
            if budget.exhausted { break }
            guard let end = tagEnd(input, from: i, noQuoteAfter: &noQuoteAfter, budget: &budget) else {
                if budget.exhausted { break }
                output.append(input[i]); i += 1; continue
            }
            if lead == 33 || lead == 63 { i = end + 1; continue }
            guard let tag = parseTag(input, from: i + 1, to: end, budget: &budget) else {
                if budget.exhausted { break }
                output.append(input[i]); i += 1; continue
            }
            let selfClosing = isSelfClosing(input, from: i, to: end, budget: &budget)
            if budget.exhausted { break }
            if !tag.closing, !selfClosing, tag.name.isHidden, !missingCloseTags.contains(tag.name) {
                if let close = findClosingTag(input, name: tag.name, from: end + 1, budget: &budget),
                   let closeEnd = tagEnd(input, from: close, noQuoteAfter: &noQuoteAfter, budget: &budget) {
                    i = closeEnd + 1
                    continue
                }
                if budget.exhausted { break }
                missingCloseTags.insert(tag.name)
            }
            if !tag.closing, !selfClosing, tag.name == .textarea, !missingCloseTags.contains(tag.name) {
                if let close = findClosingTag(input, name: tag.name, from: end + 1, budget: &budget),
                   let closeEnd = tagEnd(input, from: close, noQuoteAfter: &noQuoteAfter, budget: &budget) {
                    i = appendRCDATA(input, from: end + 1, to: close, budget: &budget, output: &output)
                    if budget.exhausted { break }
                    i = closeEnd + 1
                    continue
                }
                if budget.exhausted { break }
                missingCloseTags.insert(tag.name)
            }
            if tag.name.isHeavyBlock {
                let wasPre = output.inPre
                if tag.name == .pre { output.inPre = !tag.closing && !selfClosing }
                output.boundary(2, trimSpaces: !wasPre)
            } else if tag.name.isLightBlock {
                output.boundary(1)
            }
            i = end + 1
        }

        if budget.exhausted {
            // inspect() stops before the first over-budget byte, so lookahead exceeds the limit by 0 bytes.
            // Literal fallback uses only bounded entity probes (at most 33 bytes), within the tests' +64 slack.
            appendLiteralRemainder(input, from: i, output: &output)
        }
        return Measurement(text: String(decoding: output.bytes, as: UTF8.self),
                           work: budget.work, budget: budget.limit, exhausted: budget.exhausted)
    }

    private static let commentOpen: [UInt8] = [60, 33, 45, 45]
    private static let commentClose: [UInt8] = [45, 45, 62]
    private static let cdataOpen: [UInt8] = [60, 33, 91, 67, 68, 65, 84, 65, 91]
    private static let cdataClose: [UInt8] = [93, 93, 62]

    private enum TagName: Hashable {
        case title, style, script, template, noscript, textarea
        case p, h1, h2, h3, h4, h5, h6, blockquote, pre, table
        case br, div, li, tr
        case other

        private static let titleBytes: [UInt8] = [116, 105, 116, 108, 101]
        private static let styleBytes: [UInt8] = [115, 116, 121, 108, 101]
        private static let scriptBytes: [UInt8] = [115, 99, 114, 105, 112, 116]
        private static let templateBytes: [UInt8] = [116, 101, 109, 112, 108, 97, 116, 101]
        private static let noscriptBytes: [UInt8] = [110, 111, 115, 99, 114, 105, 112, 116]
        private static let textareaBytes: [UInt8] = [116, 101, 120, 116, 97, 114, 101, 97]
        private static let paragraphBytes: [UInt8] = [112]
        private static let blockquoteBytes: [UInt8] = [98, 108, 111, 99, 107, 113, 117, 111, 116, 101]
        private static let preBytes: [UInt8] = [112, 114, 101]
        private static let tableBytes: [UInt8] = [116, 97, 98, 108, 101]
        private static let divBytes: [UInt8] = [100, 105, 118]

        var isHidden: Bool {
            switch self {
            case .title, .style, .script, .template, .noscript: return true
            default: return false
            }
        }

        var isHeavyBlock: Bool {
            switch self {
            case .p, .h1, .h2, .h3, .h4, .h5, .h6, .blockquote, .pre, .table: return true
            default: return false
            }
        }

        var isLightBlock: Bool {
            switch self {
            case .br, .div, .li, .tr: return true
            default: return false
            }
        }

        var ascii: [UInt8] {
            switch self {
            case .title: return Self.titleBytes
            case .style: return Self.styleBytes
            case .script: return Self.scriptBytes
            case .template: return Self.templateBytes
            case .noscript: return Self.noscriptBytes
            case .textarea: return Self.textareaBytes
            case .p: return Self.paragraphBytes
            case .blockquote: return Self.blockquoteBytes
            case .pre: return Self.preBytes
            case .table: return Self.tableBytes
            case .div: return Self.divBytes
            default: return []
            }
        }
    }

    private struct WorkBudget {
        let limit: Int
        var work = 0
        var exhausted = false

        init(limit: Int) { self.limit = max(0, limit) }

        mutating func inspect(_ bytes: [UInt8], at index: Int) -> UInt8? {
            guard work < limit else { exhausted = true; return nil }
            work += 1
            return bytes[index]
        }
    }
    private static let namedEntities: [String: Unicode.Scalar] = {
        let latin1Names = [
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
        var pairs = zip(latin1Names, (160...255).compactMap { Unicode.Scalar($0) }).map { ($0.0, $0.1) }
        pairs.append(contentsOf: [
            ("amp", "&"), ("apos", "'"), ("gt", ">"), ("lt", "<"), ("quot", "\""),
            ("hellip", "\u{2026}"), ("mdash", "\u{2014}"), ("ndash", "\u{2013}"),
            ("lsquo", "\u{2018}"), ("rsquo", "\u{2019}"), ("ldquo", "\u{201C}"), ("rdquo", "\u{201D}"),
            ("euro", "\u{20AC}"), ("trade", "\u{2122}"),
        ] as [(String, Unicode.Scalar)])
        return Dictionary(pairs, uniquingKeysWith: { first, _ in first })
    }()

    private struct Output {
        var bytes: [UInt8] = []
        var pendingSpace = false
        var pendingBreaks = 0
        var inPre = false
        var trailingNewlines = 0

        mutating func append(_ byte: UInt8) {
            if inPre {
                flushBreaks()
                bytes.append(byte)
                trailingNewlines = byte == 10 ? trailingNewlines + 1 : 0
            } else if byte == 32 || byte == 9 || byte == 10 || byte == 13 || byte == 12 {
                pendingSpace = !bytes.isEmpty
            } else {
                flushBreaks()
                if pendingSpace, !bytes.isEmpty, bytes.last != 10 { bytes.append(32) }
                pendingSpace = false
                bytes.append(byte)
                trailingNewlines = 0
            }
        }

        mutating func append(_ scalar: Unicode.Scalar) {
            if scalar.value == 0x00A0, !inPre, !bytes.isEmpty {
                pendingSpace = true
                return
            }
            flushBreaks()
            if pendingSpace, !bytes.isEmpty, bytes.last != 10 { bytes.append(32) }
            pendingSpace = false
            bytes.append(contentsOf: String(scalar).utf8)
            trailingNewlines = 0
        }

        mutating func boundary(_ count: Int, trimSpaces: Bool = true) {
            if trimSpaces, pendingBreaks == 0 { while bytes.last == 32 || bytes.last == 9 { bytes.removeLast() } }
            pendingSpace = false
            guard !bytes.isEmpty else { pendingBreaks = 0; return }
            pendingBreaks = pendingBreaks == 0 ? count : min(pendingBreaks, count)
        }

        mutating func flushBreaks() {
            guard pendingBreaks > 0 else { return }
            if trailingNewlines < pendingBreaks {
                bytes.append(contentsOf: repeatElement(UInt8(10), count: pendingBreaks - trailingNewlines))
                trailingNewlines = pendingBreaks
            }
            pendingBreaks = 0
        }
    }

    static func extract(_ html: String) -> String {
        extractMeasured(html).text
    }

    private static func parseTag(
        _ bytes: [UInt8], from start: Int, to end: Int, budget: inout WorkBudget
    ) -> (name: TagName, closing: Bool)? {
        var p = start
        while p < end {
            guard let byte = budget.inspect(bytes, at: p) else { return nil }
            guard byte == 32 || byte == 9 || byte == 10 || byte == 13 else { break }
            p += 1
        }
        guard p < end, let first = budget.inspect(bytes, at: p) else { return nil }
        let closing = first == 47
        if closing { p += 1 }
        let nameStart = p
        while p < end {
            guard let byte = budget.inspect(bytes, at: p) else { return nil }
            guard isNameByte(byte) else { break }
            p += 1
        }
        guard p > nameStart else { return nil }
        guard let name = classifyTagName(bytes, from: nameStart, to: p, budget: &budget) else { return nil }
        return (name, closing)
    }

    private static func isNameByte(_ byte: UInt8) -> Bool {
        (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || (byte >= 48 && byte <= 57)
    }

    private static func classifyTagName(
        _ bytes: [UInt8], from start: Int, to end: Int, budget: inout WorkBudget
    ) -> TagName? {
        let length = end - start
        switch length {
        case 1:
            if nameEquals(bytes, from: start, to: end, TagName.p.ascii, budget: &budget) { return .p }
        case 2:
            guard let first = budget.inspect(bytes, at: start),
                  let second = budget.inspect(bytes, at: start + 1) else { return nil }
            if asciiLower(first) == 104 {
                switch second {
                case 49: return .h1
                case 50: return .h2
                case 51: return .h3
                case 52: return .h4
                case 53: return .h5
                case 54: return .h6
                default: break
                }
            }
            if asciiLower(first) == 98, asciiLower(second) == 114 { return .br }
            if asciiLower(first) == 108, asciiLower(second) == 105 { return .li }
            if asciiLower(first) == 116, asciiLower(second) == 114 { return .tr }
        case 3:
            if nameEquals(bytes, from: start, to: end, TagName.pre.ascii, budget: &budget) { return .pre }
            if budget.exhausted { return nil }
            if nameEquals(bytes, from: start, to: end, TagName.div.ascii, budget: &budget) { return .div }
        case 5:
            if nameEquals(bytes, from: start, to: end, TagName.title.ascii, budget: &budget) { return .title }
            if budget.exhausted { return nil }
            if nameEquals(bytes, from: start, to: end, TagName.style.ascii, budget: &budget) { return .style }
            if budget.exhausted { return nil }
            if nameEquals(bytes, from: start, to: end, TagName.table.ascii, budget: &budget) { return .table }
        case 6:
            if nameEquals(bytes, from: start, to: end, TagName.script.ascii, budget: &budget) { return .script }
        case 8:
            if nameEquals(bytes, from: start, to: end, TagName.template.ascii, budget: &budget) { return .template }
            if budget.exhausted { return nil }
            if nameEquals(bytes, from: start, to: end, TagName.noscript.ascii, budget: &budget) { return .noscript }
            if budget.exhausted { return nil }
            if nameEquals(bytes, from: start, to: end, TagName.textarea.ascii, budget: &budget) { return .textarea }
        case 10:
            if nameEquals(bytes, from: start, to: end, TagName.blockquote.ascii, budget: &budget) { return .blockquote }
        default:
            break
        }
        return budget.exhausted ? nil : .other
    }

    private static func nameEquals(
        _ bytes: [UInt8], from start: Int, to end: Int, _ needle: [UInt8], budget: inout WorkBudget
    ) -> Bool {
        guard end - start == needle.count else { return false }
        for offset in needle.indices {
            guard let byte = budget.inspect(bytes, at: start + offset) else { return false }
            if asciiLower(byte) != needle[offset] { return false }
        }
        return true
    }

    private static func decodeEntity(
        _ bytes: [UInt8], at start: Int, budget: inout WorkBudget
    ) -> (scalar: Unicode.Scalar?, next: Int)? {
        let cap = min(bytes.count, start + 34)
        var semicolon: Int?
        var p = start + 1
        while p < cap {
            guard let byte = budget.inspect(bytes, at: p) else { return nil }
            if byte == 59 { semicolon = p; break }
            p += 1
        }
        guard let semicolon else { return nil }
        return decodeEntityBody(bytes, from: start + 1, to: semicolon, next: semicolon + 1)
    }

    private static func decodeEntityLiteral(_ bytes: [UInt8], at start: Int) -> (scalar: Unicode.Scalar?, next: Int)? {
        let cap = min(bytes.count, start + 34)
        var semicolon: Int?
        var p = start + 1
        while p < cap {
            if bytes[p] == 59 { semicolon = p; break }
            p += 1
        }
        guard let semicolon else { return nil }
        return decodeEntityBody(bytes, from: start + 1, to: semicolon, next: semicolon + 1)
    }

    private static func decodeEntityBody(
        _ bytes: [UInt8], from start: Int, to end: Int, next: Int
    ) -> (scalar: Unicode.Scalar?, next: Int)? {
        let body = String(decoding: bytes[start..<end], as: UTF8.self)
        if body.hasPrefix("#x") || body.hasPrefix("#X") {
            let scalar = UInt32(body.dropFirst(2), radix: 16).flatMap(Unicode.Scalar.init)
            return (scalar.flatMap { isSafe($0) ? $0 : nil }, next)
        } else if body.hasPrefix("#") {
            let scalar = UInt32(body.dropFirst()).flatMap(Unicode.Scalar.init)
            return (scalar.flatMap { isSafe($0) ? $0 : nil }, next)
        }
        guard let scalar = namedEntities[body] else { return nil }
        return (scalar, next)
    }

    private static func isSafe(_ scalar: Unicode.Scalar) -> Bool {
        let category = scalar.properties.generalCategory
        return category != .control &&
            (category != .format || scalar.value == 0x200C || scalar.value == 0x200D)
    }

    private static func appendLiteral(_ bytes: [UInt8], at start: Int, output: inout Output) -> Int {
        let first = bytes[start]
        if first < 0x80 {
            if first >= 0x20 || first == 0x09 || first == 0x0A || first == 0x0C || first == 0x0D {
                output.append(first)
            }
            return start + 1
        }
        let length: Int
        if first < 0xE0 { length = 2 }
        else if first < 0xF0 { length = 3 }
        else { length = 4 }
        let end = min(start + length, bytes.count)
        guard let scalar = String(decoding: bytes[start..<end], as: UTF8.self).unicodeScalars.first,
              isSafe(scalar) else { return end }
        output.append(scalar)
        return end
    }

    private static func isTagLead(_ byte: UInt8) -> Bool {
        (byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122) || byte == 47 || byte == 33 || byte == 63
    }

    private static func tagEnd(
        _ bytes: [UInt8], from start: Int, noQuoteAfter: inout Set<UInt8>, budget: inout WorkBudget
    ) -> Int? {
        var p = start + 1
        while p < bytes.count {
            guard let byte = budget.inspect(bytes, at: p) else { return nil }
            if byte == 34 || byte == 39 {
                if noQuoteAfter.contains(byte) {
                    return firstIndex(bytes, from: p, of: 62, budget: &budget)
                }
                if let quoteEnd = firstIndex(bytes, from: p + 1, of: byte, budget: &budget) {
                    p = quoteEnd + 1
                    continue
                }
                if budget.exhausted { return nil }
                noQuoteAfter.insert(byte)
                return firstIndex(bytes, from: p, of: 62, budget: &budget)
            }
            if byte == 62 { return p }
            p += 1
        }
        return nil
    }

    private static func firstIndex(
        _ bytes: [UInt8], from start: Int, of target: UInt8, budget: inout WorkBudget
    ) -> Int? {
        var p = start
        while p < bytes.count {
            guard let byte = budget.inspect(bytes, at: p) else { return nil }
            if byte == target { return p }
            p += 1
        }
        return nil
    }

    private static func isSelfClosing(
        _ bytes: [UInt8], from start: Int, to end: Int, budget: inout WorkBudget
    ) -> Bool {
        var p = end
        while p > start {
            guard let byte = budget.inspect(bytes, at: p - 1) else { return false }
            guard byte == 32 || byte == 9 || byte == 10 || byte == 13 else { return byte == 47 }
            p -= 1
        }
        return false
    }

    private static func findClosingTag(
        _ bytes: [UInt8], name: TagName, from start: Int, budget: inout WorkBudget
    ) -> Int? {
        let needle = name.ascii
        var p = start
        while p + needle.count + 2 <= bytes.count {
            guard let first = budget.inspect(bytes, at: p) else { return nil }
            guard first == 60 else { p += 1; continue }
            guard let slash = budget.inspect(bytes, at: p + 1) else { return nil }
            guard slash == 47 else { p += 1; continue }
            var matched = true
            for n in needle.indices {
                guard let byte = budget.inspect(bytes, at: p + 2 + n) else { return nil }
                if asciiLower(byte) != needle[n] { matched = false; break }
            }
            let after = p + 2 + needle.count
            if matched, after < bytes.count {
                guard let delimiter = budget.inspect(bytes, at: after) else { return nil }
                if delimiter == 62 || delimiter == 47 || delimiter == 32 || delimiter == 9 ||
                    delimiter == 10 || delimiter == 13 { return p }
            }
            p += 1
        }
        return nil
    }

    private static func asciiLower(_ byte: UInt8) -> UInt8 { byte >= 65 && byte <= 90 ? byte + 32 : byte }

    private static func appendRCDATA(
        _ bytes: [UInt8], from start: Int, to end: Int, budget: inout WorkBudget, output: inout Output
    ) -> Int {
        var p = start
        while p < end {
            if bytes[p] == 38 {
                if let entity = decodeEntity(bytes, at: p, budget: &budget), entity.next <= end {
                    if let scalar = entity.scalar { output.append(scalar) }
                    p = entity.next
                    continue
                }
                if budget.exhausted { return p }
            }
            p = appendLiteral(bytes, at: p, output: &output)
        }
        return p
    }

    private static func appendLiteralRemainder(_ bytes: [UInt8], from start: Int, output: inout Output) {
        var p = start
        while p < bytes.count {
            if bytes[p] == 38, let entity = decodeEntityLiteral(bytes, at: p) {
                if let scalar = entity.scalar { output.append(scalar) }
                p = entity.next
            } else {
                p = appendLiteral(bytes, at: p, output: &output)
            }
        }
    }

    private static func hasPrefix(
        _ bytes: [UInt8], at start: Int, needle: [UInt8], budget: inout WorkBudget
    ) -> Bool {
        guard start + needle.count <= bytes.count else { return false }
        for offset in needle.indices {
            guard let byte = budget.inspect(bytes, at: start + offset) else { return false }
            if byte != needle[offset] { return false }
        }
        return true
    }

    private static func find(
        _ bytes: [UInt8], from start: Int, needle: [UInt8], budget: inout WorkBudget
    ) -> Int? {
        guard !needle.isEmpty, start + needle.count <= bytes.count else { return nil }
        var p = start
        while p + needle.count <= bytes.count {
            var matched = true
            for offset in needle.indices {
                guard let byte = budget.inspect(bytes, at: p + offset) else { return nil }
                if byte != needle[offset] { matched = false; break }
            }
            if matched { return p }
            p += 1
        }
        return nil
    }
}

enum RTFPlainTextExtractor {
    static func extract(_ data: Data) -> String? {
        guard let attributed = try? NSAttributedString(
            data: data, options: [.documentType: NSAttributedString.DocumentType.rtf], documentAttributes: nil
        ) else { return nil }
        return normalize(attributed.string)
    }

    private static func normalize(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        for scalar in value.unicodeScalars {
            let category = scalar.properties.generalCategory
            if scalar == "\n" || scalar == "\r" || category == .lineSeparator || category == .paragraphSeparator {
                result.append("\n")
                continue
            }
            if scalar.value == 0xFFFC || category == .control || isBidiControl(scalar) { continue }
            if category == .format, scalar.value != 0x200C, scalar.value != 0x200D { continue }
            result.unicodeScalars.append(scalar)
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func isBidiControl(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x061C, 0x200E, 0x200F, 0x202A...0x202E, 0x2066...0x2069: return true
        default: return false
        }
    }
}

enum RasterPreviewValidator {
    private static let allowedTypes: Set<String> = [
        "public.png", "public.jpeg", "public.tiff", "com.compuserve.gif", "public.heic",
        "public.heif", "org.webmproject.webp", "com.microsoft.bmp",
    ]

    static func isRasterImage(_ url: URL) -> Bool {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let type = CGImageSourceGetType(source) as String? else { return false }
        return allowedTypes.contains(type)
    }
}

enum ShelfSafePreview {
    static let safeViewerExtensions: Set<String> = [
        "html", "htm", "xhtml", "mht", "mhtml", "svg", "webarchive", "webloc",
    ]

    static func content(for item: ShelfItem) -> PreviewContent {
        let ext = item.url.pathExtension.lowercased()
        guard item.ownedCopy, safeViewerExtensions.contains(ext) else { return .quickLook(item.url) }
        switch ext {
        case "html", "htm", "xhtml":
            return .text(TextPreviewSource(url: item.url, format: .html, title: item.url.lastPathComponent))
        case "webloc":
            return .text(TextPreviewSource(url: item.url, format: .webLocation, title: item.url.lastPathComponent))
        default:
            return .unavailable(title: item.url.lastPathComponent)
        }
    }
}

@MainActor
final class TextPreviewLoader {
    private(set) var request = 0
    var onDisplay: (TextPreviewPayload?) -> Void = { _ in }
    let loadPayload: (TextPreviewSource) -> TextPreviewPayload?

    init(loadPayload: @escaping (TextPreviewSource) -> TextPreviewPayload? = SafeTextPreview.loadPayload) {
        self.loadPayload = loadPayload
    }

    convenience init(loadText: @escaping (TextPreviewSource) -> String?) {
        self.init(loadPayload: { source in loadText(source).map { .plain($0, isCode: false) } })
    }

    func load(_ source: TextPreviewSource) {
        request += 1
        let id = request
        let loadPayload = self.loadPayload
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let payload = loadPayload(source)
            DispatchQueue.main.async { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.request == id else { return }
                    self.onDisplay(payload)
                }
            }
        }
    }
    func cancel() { request += 1 }
}

final class PreviewTextView: NSTextView, NSTextViewDelegate {
    override var acceptsFirstResponder: Bool { false }
    override func becomeFirstResponder() -> Bool { false }
    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool { true }
}

@MainActor
final class NativeTextPreviewView: NSScrollView {
    let textView = PreviewTextView(frame: .zero)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        drawsBackground = false
        hasVerticalScroller = true
        hasHorizontalScroller = false
        borderType = .noBorder
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.importsGraphics = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.isAutomaticDataDetectionEnabled = false
        textView.delegate = textView
        textView.drawsBackground = false
        textView.textColor = .labelColor
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.isHorizontallyResizable = false
        textView.isVerticallyResizable = true
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.minSize = NSSize(width: 0, height: frameRect.height)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude,
                                  height: CGFloat.greatestFiniteMagnitude)
        textView.frame = bounds
        documentView = textView
    }

    required init?(coder: NSCoder) { nil }

    func show(_ payload: TextPreviewPayload) {
        reset()
        switch payload {
        case .plain(let value, let isCode):
            let font = isCode ? NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
                              : NSFont.systemFont(ofSize: NSFont.systemFontSize)
            let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: NSColor.labelColor]
            textView.textStorage?.setAttributedString(NSAttributedString(string: value, attributes: attributes))
            textView.typingAttributes = attributes
        case .attributed(let value):
            appearance = NSAppearance(named: .aqua)
            drawsBackground = true
            backgroundColor = .textBackgroundColor
            textView.isRichText = true
            textView.drawsBackground = true
            textView.backgroundColor = .textBackgroundColor
            textView.textStorage?.setAttributedString(value)
        }
        scrollToTop()
    }

    func showUnavailable() {
        reset()
        textView.string = "Preview unavailable"
        scrollToTop()
    }

    func reset() {
        textView.textStorage?.setAttributedString(NSAttributedString(string: ""))
        appearance = nil
        drawsBackground = false
        backgroundColor = .clear
        textView.appearance = nil
        textView.isRichText = false
        textView.drawsBackground = false
        textView.backgroundColor = .clear
        textView.textColor = .labelColor
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.typingAttributes = [:]
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        scrollToTop()
    }

    private func scrollToTop() {
        textView.setSelectedRange(NSRange(location: 0, length: 0))
        contentView.scroll(to: .zero)
        reflectScrolledClipView(contentView)
    }
}
