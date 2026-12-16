import Foundation

extension LocalHTTPServer {
    public struct ParsedRequest: Sendable {
        public let method: String
        public let path: String
        public let headers: [String: String]
        public let body: Data
    }

    public enum ParseResult: Sendable {
        case needMore
        case tooLarge
        case invalid
        case complete(ParsedRequest)
    }

    private static let maxHeaderBytes = 16 * 1024
    // A one-byte chunk needs five extra bytes of framing. Allow additional metadata for trailers and extensions.
    private static let maxChunkedWireBytes = 6 * maxBodyBytes + maxHeaderBytes
    private static let headerDelimiter = Data([13, 10, 13, 10])
    private static let crlf = Data([13, 10])
    private static let tokenBytes = Set("!#$%&'*+-.^_`|~0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ".utf8)
    private static let optionalWhitespace = CharacterSet(charactersIn: " \t")

    private static func headerField(_ line: String) -> (name: String, value: String)? {
        guard let colon = line.firstIndex(of: ":") else { return nil }
        let name = line[..<colon]
        let value = line[line.index(after: colon)...]
        guard !name.isEmpty, name.utf8.allSatisfy(tokenBytes.contains),
              value.unicodeScalars.allSatisfy({ $0.value == 9 || ($0.value >= 32 && $0.value != 127) }) else {
            return nil
        }
        return (name.lowercased(), value.trimmingCharacters(in: optionalWhitespace))
    }

    public static func parseHTTPRequest(_ data: Data) -> ParseResult {
        guard let delimiter = data.prefix(maxHeaderBytes).range(of: headerDelimiter) else {
            return data.count >= maxHeaderBytes ? .invalid : .needMore
        }
        guard let text = String(data: data[..<delimiter.lowerBound], encoding: .isoLatin1) else { return .invalid }
        let lines = text.components(separatedBy: "\r\n")
        let parts = lines[0].split(separator: " ")
        guard parts.count == 3, parts[1].hasPrefix("/"), ["HTTP/1.1", "HTTP/1.0"].contains(parts[2]),
              parts[0].utf8.allSatisfy(tokenBytes.contains) else { return .invalid }
        let method = parts[0].uppercased()
        let path = String(parts[1].prefix(while: { $0 != "?" }))

        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            guard let (name, value) = headerField(line) else { return .invalid }
            if let previous = headers[name] {
                headers[name] = previous + "," + value
            } else {
                headers[name] = value
            }
        }
        func complete(_ bytes: Data) -> ParseResult {
            .complete(ParsedRequest(method: method, path: path, headers: headers, body: bytes))
        }
        let body = data[delimiter.upperBound...]
        if let encoding = headers["transfer-encoding"] {
            guard encoding.lowercased() == "chunked", headers["content-length"] == nil else { return .invalid }
            return decodeChunked(body, complete: complete)
        }

        guard let lengthField = headers["content-length"] else { return complete(Data()) }
        var length: Int?
        for field in lengthField.split(separator: ",", omittingEmptySubsequences: false) {
            let digits = field.trimmingCharacters(in: optionalWhitespace)
            guard !digits.isEmpty, digits.utf8.allSatisfy({ (48...57).contains($0) }) else { return .invalid }
            guard let number = Int(digits), number <= maxBodyBytes else { return .tooLarge }
            if let length, length != number { return .invalid }
            length = number
        }
        guard let length else { return .invalid }
        guard body.count >= length else { return .needMore }
        return complete(Data(body.prefix(length)))
    }

    private static func decodeChunked(_ bytes: Data, complete: (Data) -> ParseResult) -> ParseResult {
        let data = bytes.prefix(maxChunkedWireBytes)
        let incomplete: ParseResult = data.count == maxChunkedWireBytes ? .tooLarge : .needMore
        var decoded = Data()
        var cursor = data.startIndex
        var readingTrailers = false
        while cursor < data.endIndex {
            guard let delimiter = data.range(of: crlf, in: cursor..<data.endIndex) else { return incomplete }
            let line = data[cursor..<delimiter.lowerBound]
            cursor = delimiter.upperBound
            if readingTrailers {
                if line.isEmpty { return complete(decoded) }
                guard let text = String(data: line, encoding: .isoLatin1), headerField(text) != nil else { return .invalid }
                // Trailers never change the headers used for routing or framing.
                continue
            }
            var sizeField = line
            if let extensionStart = line.firstIndex(of: 59) { // ";" starts chunk extensions
                sizeField = line[..<extensionStart]
                while sizeField.last == 32 || sizeField.last == 9 { sizeField = sizeField.dropLast() }
            }
            guard !sizeField.isEmpty, sizeField.allSatisfy({
                (48...57).contains($0) || (65...70).contains($0) || (97...102).contains($0)
            }) else { return .invalid }
            let digits = String(decoding: sizeField, as: UTF8.self)
            guard let size = Int(digits, radix: 16), size <= maxBodyBytes - decoded.count else { return .tooLarge }
            if size == 0 {
                readingTrailers = true
                continue
            }
            guard size <= data.endIndex - cursor else { return incomplete }
            let end = cursor + size
            guard end < data.endIndex else { return incomplete }
            guard data[end] == 13 else { return .invalid }
            guard data.endIndex - end >= 2 else { return incomplete }
            guard data[end + 1] == 10 else { return .invalid }
            decoded.append(data[cursor..<end])
            cursor = end + 2
        }
        return incomplete
    }
}
