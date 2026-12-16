import Foundation
#if canImport(APTGzipBridge)
import APTGzipBridge
#endif

enum RepositoryClientError: LocalizedError {
    case forbidden, invalidResponse, unsafeURL, tooLarge, checksumMismatch
    var errorDescription: String? {
        switch self {
        case .forbidden: return "软件源需要验证、限制访问或目录不可用。"
        case .invalidResponse: return "软件源返回内容无效；支持 Packages、gzip、xz 和 zstd 索引。"
        case .unsafeURL: return "下载地址不满足 HTTPS 或路径安全要求。"
        case .tooLarge: return "资源超出大小限制。"
        case .checksumMismatch: return "下载的文件 SHA-256 不匹配，已拒绝入库。"
        }
    }
}

enum APTIndexCompression: String, Equatable {
    case plain
    case gzip
    case xz
    case zstd
}

enum APTIndexDecoder {
    static let maximumBytes = 4_000_000

    static func decode(_ data: Data, format: APTIndexCompression) throws -> String {
        guard data.count <= maximumBytes else { throw RepositoryClientError.tooLarge }
        let decoded: Data
        switch format {
        case .plain:
            decoded = data
        case .zstd:
            decoded = try DebCodecZstd.decode(data)
        case .gzip, .xz:
            var result = Data(count: maximumBytes + 1)
            let capacity = result.count
            var written = 0
            #if canImport(APTGzipBridge)
            let status = data.withUnsafeBytes { source in
                result.withUnsafeMutableBytes { output in
                    if format == .gzip {
                        return ips_apt_gzip_decode(source.bindMemory(to: UInt8.self).baseAddress,
                                                   data.count,
                                                   output.bindMemory(to: UInt8.self).baseAddress,
                                                   capacity, &written)
                    }
                    return ips_xz_decode(source.bindMemory(to: UInt8.self).baseAddress,
                                         data.count,
                                         output.bindMemory(to: UInt8.self).baseAddress,
                                         capacity, &written)
                }
            }
            guard status == 0, written > 0, written <= maximumBytes else {
                throw RepositoryClientError.invalidResponse
            }
            decoded = Data(result.prefix(written))
            #else
            throw RepositoryClientError.invalidResponse
            #endif
        }
        guard decoded.count <= maximumBytes,
              let text = String(data: decoded, encoding: .utf8) else {
            throw RepositoryClientError.invalidResponse
        }
        return text
    }
}


struct APTPackage: Identifiable, Hashable {
    let name: String
    let version: String
    let filename: String
    let summary: String
    let size: Int64
    let sha256: String?
    var id: String { "\(name):\(version):\(filename)" }
}

enum APTParser {
    static func parse(_ source: String, limit: Int = 300) -> [APTPackage] {
        guard source.utf8.count <= 4_000_000 else { return [] }
        var result: [APTPackage] = []
        var fields = [String: String]()
        var lastKey: String?
        func flush() {
            let name = fields["Package"] ?? ""
            let version = fields["Version"] ?? ""
            let filename = fields["Filename"] ?? ""
            if !name.isEmpty && !version.isEmpty && safeFilename(filename), result.count < limit {
                let checksum = fields["SHA256"]
                let safeChecksum = checksum?.range(of: "^[A-Fa-f0-9]{64}$", options: .regularExpression) != nil
                    ? checksum?.lowercased() : nil
                result.append(APTPackage(name: name, version: version, filename: filename,
                                         summary: fields["Description"] ?? "",
                                         size: max(0, Int64(fields["Size"] ?? "0") ?? 0), sha256: safeChecksum))
            }
            fields.removeAll(keepingCapacity: true)
            lastKey = nil
        }
        for line in source.components(separatedBy: .newlines) {
            if result.count >= limit { break }
            if line.isEmpty { flush(); continue }
            if (line.hasPrefix(" ") || line.hasPrefix("\t")), let key = lastKey {
                fields[key, default: ""] += " " + line.trimmingCharacters(in: .whitespaces)
            } else if let idx = line.firstIndex(of: ":") {
                let key = String(line[..<idx])
                guard key.range(of: "^[A-Za-z][A-Za-z0-9-]*$", options: .regularExpression) != nil else { continue }
                fields[key] = String(line[line.index(after: idx)...]).trimmingCharacters(in: .whitespaces)
                lastKey = key
            }
        }
        if result.count < limit { flush() }
        return result
    }

    static func safeFilename(_ filename: String) -> Bool {
        guard !filename.isEmpty, filename.utf8.count <= 1024,
              !filename.hasPrefix("/"), !filename.contains("\\"),
              !filename.contains("://"), !filename.contains("?"), !filename.contains("#"),
              !filename.unicodeScalars.contains(where: { $0.value < 32 }) else { return false }
        return filename.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { $0 != "." && $0 != ".." && !$0.isEmpty }
    }

    static func downloadURL(root: URL, filename: String) -> URL? {
        guard safeFilename(filename), root.scheme?.lowercased() == "https", root.user == nil,
              root.password == nil, root.query == nil, root.fragment == nil else { return nil }
        guard var parts = URLComponents(url: root, resolvingAgainstBaseURL: false) else { return nil }
        let prefix = parts.percentEncodedPath.hasSuffix("/") ? parts.percentEncodedPath : parts.percentEncodedPath + "/"
        let safeChars = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/%?#"))
        let segments = filename.split(separator: "/", omittingEmptySubsequences: false)
        let encoded = segments.compactMap { String($0).addingPercentEncoding(withAllowedCharacters: safeChars) }
        guard encoded.count == segments.count else { return nil }
        parts.percentEncodedPath = prefix + encoded.joined(separator: "/")
        guard let candidate = parts.url,
              candidate.scheme?.lowercased() == "https", candidate.host == root.host,
              candidate.port == root.port,
              candidate.path.hasPrefix(root.path.hasSuffix("/") ? root.path : root.path + "/") else { return nil }
        return candidate
    }
}
