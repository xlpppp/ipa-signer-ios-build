import Foundation

struct LocalDAVRequest {
    let method: String
    let target: String
    let headers: [String: String]
    let body: Data
}

struct LocalDAVFileRecord {
    let name: String
    let size: Int64
    let modified: Date
    var directory: Bool = false
    var parent: String = ""
}

enum LocalDAVProtocolError: Error {
    case malformed
    case headerTooLarge
    case bodyTooLarge
    case unsupportedTransferEncoding
    case unsafePath
}

enum LocalDAVResource {
    case root
    case file(String)
    case directory(String)
    case nestedFile(String, String)
}

struct LocalDAVRequestHead {
    let method: String
    let target: String
    let headers: [String: String]
    let length: Int64?
    let headerBytes: Int
}

enum LocalDAVProtocol {
    static let maximumHeaderBytes = 32_768
    static let maximumBodyBytes = 8_192
    static let allowedExtensions: Set<String> = ["ipa", "deb", "zip", "dylib", "bundle"]

    static func parse(_ data: Data) throws -> LocalDAVRequest? {
        guard let head = try parseHead(data) else { return nil }
        let contentLength = head.length ?? 0
        guard contentLength <= Int64(maximumBodyBytes) else { throw LocalDAVProtocolError.bodyTooLarge }
        let start = head.headerBytes
        guard contentLength <= Int64(Int.max - start) else { throw LocalDAVProtocolError.bodyTooLarge }
        let end = start + Int(contentLength)
        if data.count < end { return nil }
        guard data.count == end else { throw LocalDAVProtocolError.malformed }
        return LocalDAVRequest(method: head.method, target: head.target, headers: head.headers,
                               body: data.subdata(in: start..<end))
    }

    static func parseHead(_ data: Data) throws -> LocalDAVRequestHead? {
        let delimiter = Data("\r\n\r\n".utf8)
        guard let range = data.range(of: delimiter) else {
            if data.count > maximumHeaderBytes { throw LocalDAVProtocolError.headerTooLarge }
            return nil
        }
        let headerLength = range.lowerBound
        guard headerLength <= maximumHeaderBytes,
              let text = String(data: data[..<headerLength], encoding: .utf8) else {
            throw LocalDAVProtocolError.malformed
        }
        let lines = text.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { throw LocalDAVProtocolError.malformed }
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count == 3, parts[2] == "HTTP/1.1" else { throw LocalDAVProtocolError.malformed }
        let method = String(parts[0]).uppercased()
        let target = String(parts[1])
        guard method.utf8.count <= 16, target.utf8.count <= 4096,
              method.unicodeScalars.allSatisfy({ $0.value >= 65 && $0.value <= 90 }) else {
            throw LocalDAVProtocolError.malformed
        }

        var headers: [String: String] = [:]
        guard lines.count <= 66 else { throw LocalDAVProtocolError.headerTooLarge }
        for line in lines.dropFirst() {
            guard let colon = line.firstIndex(of: ":") else { throw LocalDAVProtocolError.malformed }
            let name = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
            let value = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty, name.utf8.count <= 128, value.utf8.count <= 4096,
                  name.unicodeScalars.allSatisfy({
                    ($0.value >= 48 && $0.value <= 57) || ($0.value >= 97 && $0.value <= 122) ||
                    "!#$%&'*+-.^_`|~".unicodeScalars.contains($0)
                  }),
                  !value.unicodeScalars.contains(where: { $0.value < 32 && $0.value != 9 || $0.value == 127 }),
                  headers[name] == nil else {
                throw LocalDAVProtocolError.malformed
            }
            headers[name] = value
        }
        guard let host = headers["host"], !host.isEmpty, host.utf8.count <= 255 else {
            throw LocalDAVProtocolError.malformed
        }
        if headers["transfer-encoding"] != nil { throw LocalDAVProtocolError.unsupportedTransferEncoding }
        if let expect = headers["expect"],
           method != "PUT" || expect.lowercased() != "100-continue" {
            throw LocalDAVProtocolError.malformed
        }
        let contentLength: Int64?
        if let raw = headers["content-length"] {
            guard !raw.isEmpty, raw.allSatisfy({ $0.isASCII && $0.isNumber }),
                  let parsed = Int64(raw), parsed >= 0 else { throw LocalDAVProtocolError.malformed }
            contentLength = parsed
        } else { contentLength = nil }
        return LocalDAVRequestHead(method: method, target: target, headers: headers,
                                   length: contentLength, headerBytes: range.upperBound)
    }

    static func authenticate(_ authorization: String?, username: String, password: String) -> Bool {
        guard let authorization,
              authorization.count <= 2048,
              authorization.lowercased().hasPrefix("basic ") else { return false }
        let encoded = String(authorization.dropFirst(6)).trimmingCharacters(in: .whitespaces)
        guard let data = Data(base64Encoded: encoded),
              let decoded = String(data: data, encoding: .utf8),
              let separator = decoded.firstIndex(of: ":") else { return false }
        let suppliedUser = String(decoded[..<separator])
        let suppliedPassword = String(decoded[decoded.index(after: separator)...])
        return constantTimeEqual(suppliedUser, username) && constantTimeEqual(suppliedPassword, password)
    }

    static func resource(for target: String) throws -> LocalDAVResource {
        guard target.utf8.count <= 4096, target.hasPrefix("/dav"), !target.hasPrefix("//"),
              !target.contains("?"), !target.contains("#"), !target.contains(":"),
              !target.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) else {
            throw LocalDAVProtocolError.unsafePath
        }
        if target == "/dav" || target == "/dav/" { return .root }
        guard target.hasPrefix("/dav/") else { throw LocalDAVProtocolError.unsafePath }
        let encoded = String(target.dropFirst(5))
        let trailing = encoded.hasSuffix("/")
        let parts = encoded.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        if trailing, parts.count == 2, parts[1].isEmpty,
           let dir = strictDecoded(parts[0]), safeDirectoryName(dir) { return .directory(dir) }
        if parts.count == 1, let name = strictDecoded(parts[0]), safeFileName(name) {
            return .file(name)
        }
        if parts.count == 2,
           let dir = strictDecoded(parts[0]), safeDirectoryName(dir),
           let name = strictDecoded(parts[1]), safeFileName(name) {
            return .nestedFile(dir, name)
        }
        throw LocalDAVProtocolError.unsafePath
    }

    private static func strictDecoded(_ value: String) -> String? {
        guard !value.isEmpty, !value.contains("%25"), !value.contains("%25".lowercased()),
              let decoded = value.removingPercentEncoding, !decoded.contains("%") else { return nil }
        return decoded
    }

    static func safeDirectoryName(_ name: String) -> Bool {
        safeBaseName(name)
    }

    private static func safeBaseName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.hasPrefix(".") &&
        name.utf8.count <= 180 && name == name.trimmingCharacters(in: .whitespacesAndNewlines) &&
        !name.hasSuffix(".") && !name.hasSuffix(" ") &&
        !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) &&
        !name.contains("/") && !name.contains("\\") && !name.contains(":") &&
        !name.contains("?") && !name.contains("#") && !name.contains("%") &&
        !name.contains("<") && !name.contains(">") && !name.contains("\"") &&
        !name.contains("|") && !name.contains("*")
    }

    static func safeFileName(_ name: String) -> Bool {
        safeBaseName(name) && allowedExtensions.contains(URL(fileURLWithPath: name).pathExtension.lowercased())
    }

    static func propfindXML(files: [LocalDAVFileRecord], includeRoot: Bool,
                            basePath: String = "/dav/") -> Data {
        var responses: [String] = []
        if includeRoot {
            responses.append("<d:response><d:href>\(xmlEscape(basePath))</d:href><d:propstat><d:prop><d:resourcetype><d:collection/></d:resourcetype></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>")
        }
        for file in files {
            let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
            let encoded = file.name.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
            let date = httpDate(file.modified)
            let kind = file.directory ? "<d:resourcetype><d:collection/></d:resourcetype>" : "<d:resourcetype/>"
            responses.append("<d:response><d:href>\(xmlEscape(basePath + encoded + (file.directory ? "/" : "")))</d:href><d:propstat><d:prop>\(kind)<d:getcontentlength>\(max(0, file.size))</d:getcontentlength><d:getlastmodified>\(xmlEscape(date))</d:getlastmodified></d:prop><d:status>HTTP/1.1 200 OK</d:status></d:propstat></d:response>")
        }
        let xml = "<?xml version=\"1.0\" encoding=\"utf-8\"?><d:multistatus xmlns:d=\"DAV:\">" + responses.joined() + "</d:multistatus>"
        return Data(xml.utf8)
    }

    static func constantTimeEqual(_ lhs: String, _ rhs: String) -> Bool {
        let left = Array(lhs.utf8)
        let right = Array(rhs.utf8)
        var difference = UInt64(left.count ^ right.count)
        let count = max(left.count, right.count)
        for index in 0..<count {
            let a = index < left.count ? left[index] : 0
            let b = index < right.count ? right[index] : 0
            difference |= UInt64(a ^ b)
        }
        return difference == 0
    }

    private static func xmlEscape(_ value: String) -> String {
        value.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }

    private static func httpDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.string(from: date)
    }
}
