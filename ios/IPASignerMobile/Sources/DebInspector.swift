import Foundation

struct DebMember: Identifiable {
    let name: String
    let size: Int64
    var id: String { name }
}

struct DebControlMember {
    let name: String
    let data: Data
}

enum DebError: LocalizedError {
    case invalidArchive, unsafeHeader, tooManyParts
    var errorDescription: String? {
        switch self {
        case .invalidArchive: return "不是有效 Debian ar 格式的软件包。"
        case .unsafeHeader: return "DEB 头部长度或成员名不安全。"
        case .tooManyParts: return "DEB 成员数量异常。"
        }
    }
}

enum DebInspector {
    private struct Record {
        let name: String
        let size: UInt64
        let payloadOffset: UInt64
    }

    /// Bounded ar member table: no payload is executed or extracted to disk.
    private static func records(_ url: URL) throws -> [Record] {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let size = try file.seekToEnd()
        guard size >= 8 else { throw DebError.invalidArchive }
        try file.seek(toOffset: 0)
        guard try file.read(upToCount: 8) == Data("!<arch>\n".utf8) else { throw DebError.invalidArchive }
        var offset: UInt64 = 8
        var result: [Record] = []
        var seen = Set<String>()
        while offset < size {
            guard result.count < 32 else { throw DebError.tooManyParts }
            guard size >= 60, offset <= size - 60 else { throw DebError.unsafeHeader }
            try file.seek(toOffset: offset)
            guard let header = try file.read(upToCount: 60), header.count == 60,
                  header.suffix(2) == Data("`\n".utf8) else { throw DebError.invalidArchive }
            let name = String(decoding: header.prefix(16), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard !name.isEmpty, !name.contains("/"), !name.contains("\\"),
                  name != ".", name != "..", !name.unicodeScalars.contains(where: { $0.value < 32 }),
                  seen.insert(name).inserted else { throw DebError.unsafeHeader }
            let length = String(decoding: header[48..<58], as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let byteCount = UInt64(length), byteCount <= size,
                  offset + 60 <= size - byteCount else { throw DebError.unsafeHeader }
            let next = offset + 60 + byteCount + (byteCount % 2)
            guard next <= size else { throw DebError.unsafeHeader }
            result.append(Record(name: name, size: byteCount, payloadOffset: offset + 60))
            offset = next
        }
        guard result.contains(where: { $0.name == "debian-binary" }),
              result.contains(where: { $0.name.hasPrefix("control.tar") }),
              result.contains(where: { $0.name.hasPrefix("data.tar") }) else {
            throw DebError.invalidArchive
        }
        return result
    }

    static func inspect(_ url: URL) throws -> [DebMember] {
        try records(url).map { DebMember(name: $0.name, size: Int64($0.size)) }
    }

    /// Rebuild an ar container while streaming every unchanged payload byte for
    /// byte. Destination must not exist; the original source is never changed.
    static func stageControlMember(_ source: URL, destination: URL,
                                   replacement: Data) throws {
        guard source.standardizedFileURL != destination.standardizedFileURL,
              !FileManager.default.fileExists(atPath: destination.path),
              replacement.count > 0, replacement.count <= 4_000_000 else {
            throw DebError.unsafeHeader
        }
        let members = try records(source)
        guard members.filter({ $0.name.hasPrefix("control.tar") }).count == 1 else {
            throw DebError.invalidArchive
        }
        let input = try FileHandle(forReadingFrom: source)
        defer { try? input.close() }
        guard FileManager.default.createFile(atPath: destination.path, contents: nil) else {
            throw DebError.unsafeHeader
        }
        do {
            let output = try FileHandle(forWritingTo: destination)
            defer { try? output.close() }
            try output.write(contentsOf: Data("!<arch>\n".utf8))
            for member in members {
                try input.seek(toOffset: member.payloadOffset - 60)
                guard var header = try input.read(upToCount: 60), header.count == 60 else {
                    throw DebError.invalidArchive
                }
                let isControl = member.name.hasPrefix("control.tar")
                if isControl {
                    let number = String(replacement.count)
                    guard number.utf8.count <= 10 else { throw DebError.unsafeHeader }
                    header.replaceSubrange(48..<58, with: Data((number +
                        String(repeating: " ", count: 10 - number.count)).utf8))
                }
                try output.write(contentsOf: header)
                if isControl {
                    try output.write(contentsOf: replacement)
                    if replacement.count % 2 != 0 { try output.write(contentsOf: Data([10])) }
                } else {
                    try input.seek(toOffset: member.payloadOffset)
                    var remaining = member.size
                    while remaining > 0 {
                        let length = Int(min(remaining, 1024 * 1024))
                        guard let chunk = try input.read(upToCount: length), !chunk.isEmpty else {
                            throw DebError.invalidArchive
                        }
                        try output.write(contentsOf: chunk)
                        remaining -= UInt64(chunk.count)
                    }
                    if member.size % 2 != 0 {
                        guard let pad = try input.read(upToCount: 1), pad.count == 1 else {
                            throw DebError.invalidArchive
                        }
                        try output.write(contentsOf: pad)
                    }
                }
            }
            try output.synchronize()
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
        _ = try records(destination)
    }

    /// Fetch at most 4 MiB of the control archive, never data.tar.
    static func readControlMember(_ url: URL) throws -> DebControlMember {
        let list = try records(url)
        guard let record = list.first(where: { $0.name.hasPrefix("control.tar") }) else {
            throw DebControlError.missingControl
        }
        if !["control.tar", "control.tar.gz", "control.tar.xz", "control.tar.zst"].contains(record.name) {
            throw DebControlError.unsupportedCompression
        }
        guard record.size > 0, record.size <= 4_000_000 else { throw DebControlError.tooLarge }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        try file.seek(toOffset: record.payloadOffset)
        guard let bytes = try file.read(upToCount: Int(record.size)), bytes.count == Int(record.size) else {
            throw DebError.invalidArchive
        }
        return DebControlMember(name: record.name, data: bytes)
    }
}
