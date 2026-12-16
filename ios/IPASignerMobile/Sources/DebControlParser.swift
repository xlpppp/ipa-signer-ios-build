import Foundation

/// Read-only Debian control metadata. Parsing is bounded and never executes
/// maintainer scripts or resolves/install dependencies on the device.
struct DebDependencyGroup: Identifiable, Hashable {
    let raw: String
    let alternatives: [String]
    var id: String { raw }
}

struct DebControlInfo {
    let package: String
    let version: String
    let architecture: String
    let depends: [DebDependencyGroup]
    let preDepends: [DebDependencyGroup]
    let description: String
}

enum DebControlError: LocalizedError {
    case invalidTar, missingControl, malformedControl, unsupportedCompression, tooLarge
    var errorDescription: String? {
        switch self {
        case .invalidTar: return "DEB 控制归档格式不完整或校验失败。"
        case .missingControl: return "控制归档没有 control 元数据文件。"
        case .malformedControl: return "Debian control 元数据格式不合法。"
        case .unsupportedCompression: return "暂不支持此 DEB 的 control.tar 压缩格式（支持 tar/gzip）。"
        case .tooLarge: return "DEB 控制归档超出安全解析大小。"
        }
    }
}

enum DebControlParser {
    static let maximumTarBytes = 16 * 1024 * 1024
    private static let maximumControlBytes = 1024 * 1024

    private static func headerText(_ bytes: [UInt8], _ range: Range<Int>) -> String? {
        guard range.upperBound <= bytes.count else { return nil }
        let field = bytes[range]
        let stop = field.firstIndex(of: 0) ?? field.endIndex
        return String(bytes: field[..<stop], encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func octal(_ bytes: [UInt8], _ range: Range<Int>) -> Int? {
        guard let text = headerText(bytes, range), !text.isEmpty,
              text.allSatisfy({ ("0"..."7").contains(String($0)) }) else { return nil }
        return Int(text, radix: 8)
    }

    /// Parse an uncompressed tar payload; reject invalid checksums/traversal
    /// even if the malicious member is not the desired control file.
    static func controlText(fromTar data: Data) throws -> String {
        guard !data.isEmpty, data.count <= maximumTarBytes,
              data.count % 512 == 0 else { throw DebControlError.invalidTar }
        let bytes = [UInt8](data)
        var offset = 0
        var entries = 0
        var control: String?
        while offset < bytes.count {
            guard bytes.count - offset >= 512 else { throw DebControlError.invalidTar }
            let header = Array(bytes[offset..<(offset + 512)])
            if header.allSatisfy({ $0 == 0 }) { break }
            entries += 1
            guard entries <= 1024,
                  let size = octal(header, 124..<136), size >= 0,
                  let checksum = octal(header, 148..<156) else { throw DebControlError.invalidTar }
            var computed = 0
            for i in 0..<512 { computed += (148..<156).contains(i) ? 32 : Int(header[i]) }
            guard checksum == computed else { throw DebControlError.invalidTar }
            guard let filename = headerText(header, 0..<100), !filename.isEmpty,
                  let prefix = headerText(header, 345..<500) else { throw DebControlError.invalidTar }
            let raw = prefix.isEmpty ? filename : prefix + "/" + filename
            let parts = raw.split(separator: "/", omittingEmptySubsequences: false)
            guard !raw.hasPrefix("/"), !raw.contains("\\"), !raw.unicodeScalars.contains(where: { $0.value < 32 }),
                  !parts.contains("..") else { throw DebControlError.invalidTar }
            let name = raw.hasPrefix("./") ? String(raw.dropFirst(2)) : raw
            let kind = header[156]
            let blocks = size / 512 + (size % 512 == 0 ? 0 : 1)
            guard blocks <= (bytes.count - offset - 512) / 512 else { throw DebControlError.invalidTar }
            let start = offset + 512
            if name == "control" && (kind == 0 || kind == 48) {
                guard control == nil, size > 0, size <= maximumControlBytes,
                      let content = String(bytes: bytes[start..<(start + size)], encoding: .utf8) else {
                    throw DebControlError.malformedControl
                }
                control = content
            }
            offset = start + blocks * 512
        }
        guard let control else { throw DebControlError.missingControl }
        return control
    }

    static func parse(_ text: String) throws -> DebControlInfo {
        guard !text.isEmpty, text.utf8.count <= maximumControlBytes,
              !text.unicodeScalars.contains(where: { $0.value == 0 || $0.value == 13 }) else {
            throw DebControlError.malformedControl
        }
        var fields = [String: String]()
        var last: String?
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.isEmpty {
                if fields.isEmpty { continue }
                break // Only the first control stanza is expected.
            }
            if line.hasPrefix(" ") || line.hasPrefix("\t") {
                guard let key = last else { throw DebControlError.malformedControl }
                if key == "Description" && line == " ." {
                    fields[key, default: ""] += "\n"
                } else if key == "Description" {
                    fields[key, default: ""] += "\n" + line.dropFirst()
                } else {
                    fields[key, default: ""] += " " + line.trimmingCharacters(in: .whitespaces)
                }
                continue
            }
            guard let colon = line.firstIndex(of: ":") else { throw DebControlError.malformedControl }
            let rawKey = String(line[..<colon])
            guard rawKey.range(of: "^[A-Za-z][A-Za-z0-9-]{0,70}$", options: .regularExpression) != nil else {
                throw DebControlError.malformedControl
            }
            let key: String
            switch rawKey.lowercased() {
            case "package": key = "Package"
            case "version": key = "Version"
            case "architecture": key = "Architecture"
            case "depends": key = "Depends"
            case "pre-depends": key = "Pre-Depends"
            case "description": key = "Description"
            default: key = rawKey
            }
            guard fields[key] == nil else { throw DebControlError.malformedControl }
            fields[key] = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
            last = key
        }
        let name = fields["Package"] ?? ""
        let version = fields["Version"] ?? ""
        let arch = fields["Architecture"] ?? ""
        guard name.range(of: "^[A-Za-z0-9][A-Za-z0-9+.-]{0,127}$", options: .regularExpression) != nil,
              !version.isEmpty, version.utf8.count <= 200,
              !arch.isEmpty, arch.utf8.count <= 80,
              !version.unicodeScalars.contains(where: { $0.value < 33 }),
              !arch.unicodeScalars.contains(where: { $0.value < 33 }) else {
            throw DebControlError.malformedControl
        }
        return DebControlInfo(
            package: name, version: version, architecture: arch,
            depends: dependencyGroups(fields["Depends"] ?? ""),
            preDepends: dependencyGroups(fields["Pre-Depends"] ?? ""),
            description: String((fields["Description"] ?? "").prefix(4000)))
    }

    /// Preserve Debian version constraints and alternatives as displayed text;
    /// this is a diagnostic, not a dependency solver or an install plan.
    private static func dependencyGroups(_ raw: String) -> [DebDependencyGroup] {
        guard raw.utf8.count <= 16_000 else { return [] }
        return raw.split(separator: ",").prefix(150).compactMap { fragment in
            let string = fragment.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !string.isEmpty, !string.unicodeScalars.contains(where: { $0.value < 32 }) else { return nil }
            let alternatives = string.split(separator: "|").map { $0.trimmingCharacters(in: .whitespaces) }
            guard !alternatives.isEmpty, alternatives.count <= 20,
                  alternatives.allSatisfy({ !$0.isEmpty }) else { return nil }
            return DebDependencyGroup(raw: string, alternatives: alternatives)
        }
    }
}
