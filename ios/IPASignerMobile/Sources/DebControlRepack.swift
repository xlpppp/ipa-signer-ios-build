import Foundation

/// Strict local DEB dependency editor. It changes only the `control` file
/// in control.tar(.gz), leaving data.tar and any maintainer scripts byte-identical.
/// Result is an editable DEB copy, not an installed or trusted package.
enum DebControlRepack {
    private static let maximumEditedTar = DebControlParser.maximumTarBytes

    private static func validDependencyLine(_ input: String) -> Bool {
        guard input.utf8.count <= 8_000,
              !input.unicodeScalars.contains(where: { $0.value < 32 || $0.value > 126 }) else { return false }
        let chars = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789+._:~(),|<>!=[] ?-*")
        return input.unicodeScalars.allSatisfy { chars.contains($0) }
    }

    static func editControl(_ original: String, depends: String, preDepends: String) throws -> String {
        guard validDependencyLine(depends), validDependencyLine(preDepends) else {
            throw DebControlError.malformedControl
        }
        let originalInfo = try DebControlParser.parse(original)
        var lines: [String] = []
        var skipping = false
        for line in original.components(separatedBy: "\n") {
            let field = line.split(separator: ":", maxSplits: 1).first?.lowercased() ?? ""
            if field == "depends" || field == "pre-depends" {
                skipping = true
                continue
            }
            if skipping && (line.hasPrefix(" ") || line.hasPrefix("\t")) { continue }
            skipping = false
            lines.append(line)
        }
        while lines.last == "" { lines.removeLast() }
        if !depends.isEmpty { lines.append("Depends: " + depends) }
        if !preDepends.isEmpty { lines.append("Pre-Depends: " + preDepends) }
        let result = lines.joined(separator: "\n") + "\n"
        let updated = try DebControlParser.parse(result)
        guard updated.package == originalInfo.package,
              updated.version == originalInfo.version,
              updated.architecture == originalInfo.architecture,
              updated.depends.map(\.raw).joined(separator: ", ") == depends,
              updated.preDepends.map(\.raw).joined(separator: ", ") == preDepends,
              result.utf8.count <= 1024 * 1024 else { throw DebControlError.malformedControl }
        return result
    }

    private static func octal(_ input: [UInt8]) -> Int? {
        let text = String(decoding: input.prefix(while: { $0 != 0 }), as: UTF8.self)
            .trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty, text.allSatisfy({ "01234567".contains($0) }) else { return nil }
        return Int(text, radix: 8)
    }

    static func rewriteTar(_ original: Data, control newText: String) throws -> Data {
        // Verify the entire input's checksum/path guards before changing bytes.
        _ = try DebControlParser.controlText(fromTar: original)
        guard newText.utf8.count <= 1024 * 1024, original.count <= maximumEditedTar else {
            throw DebControlError.tooLarge
        }
        let bytes = [UInt8](original)
        let replacement = [UInt8](newText.utf8)
        var output = Data()
        var offset = 0
        var changed = false
        while offset < bytes.count {
            guard bytes.count - offset >= 512 else { throw DebControlError.invalidTar }
            var header = Array(bytes[offset..<(offset + 512)])
            if header.allSatisfy({ $0 == 0 }) {
                output.append(contentsOf: bytes[offset...])
                break
            }
            guard let size = octal(Array(header[124..<136])), size >= 0 else {
                throw DebControlError.invalidTar
            }
            let blocks = (size + 511) / 512
            guard blocks <= (bytes.count - offset - 512) / 512 else {
                throw DebControlError.invalidTar
            }
            let name = String(decoding: header[0..<100].prefix(while: { $0 != 0 }), as: UTF8.self)
            let norm = name.hasPrefix("./") ? String(name.dropFirst(2)) : name
            let prefix = header[345..<500].prefix(while: { $0 != 0 })
            let kind = header[156]
            if norm == "control" && prefix.isEmpty && (kind == 0 || kind == 48) {
                guard !changed else { throw DebControlError.invalidTar }
                changed = true
                let sizeOctal = String(replacement.count, radix: 8)
                guard sizeOctal.count <= 11 else { throw DebControlError.tooLarge }
                let digits = Array((String(repeating: "0", count: 11 - sizeOctal.count) + sizeOctal).utf8)
                header.replaceSubrange(124..<136, with: digits + [0])
                for i in 148..<156 { header[i] = 32 }
                let sum = header.reduce(0) { $0 + Int($1) }
                let checksum = String(sum, radix: 8)
                guard checksum.count <= 6 else { throw DebControlError.invalidTar }
                let checkBytes = Array((String(repeating: "0", count: 6 - checksum.count) + checksum).utf8) + [0, 32]
                header.replaceSubrange(148..<156, with: checkBytes)
                output.append(contentsOf: header)
                output.append(contentsOf: replacement)
                output.append(contentsOf: repeatElement(UInt8(0), count: (512 - replacement.count % 512) % 512))
            } else {
                output.append(contentsOf: bytes[offset..<(offset + 512 + blocks * 512)])
            }
            offset += 512 + blocks * 512
            guard output.count <= maximumEditedTar else { throw DebControlError.tooLarge }
        }
        guard changed, output.count <= maximumEditedTar,
              try DebControlParser.controlText(fromTar: output) == newText else {
            throw DebControlError.invalidTar
        }
        return output
    }
}
