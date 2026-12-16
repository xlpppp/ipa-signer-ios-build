import Foundation
#if canImport(APTGzipBridge)
import APTGzipBridge
#endif

/// Extract or locally stage a bounded control.tar(.gz); data.tar and any
/// maintainer scripts are preserved without execution.
enum DebControlArchive {
    private static func extractTar(_ member: DebControlMember) throws -> Data {
        if member.name == "control.tar" { return member.data }
        if member.name == "control.tar.zst" { return try DebCodecZstd.decode(member.data) }
        guard member.name == "control.tar.gz" || member.name == "control.tar.xz" else {
            throw DebControlError.unsupportedCompression
        }
        var result = Data(count: DebControlParser.maximumTarBytes + 1)
        let capacity = result.count
        var written = 0
        let status = member.data.withUnsafeBytes { input in
            result.withUnsafeMutableBytes { output in
                if member.name == "control.tar.xz" {
                    return ips_xz_decode(input.bindMemory(to: UInt8.self).baseAddress,
                                         member.data.count,
                                         output.bindMemory(to: UInt8.self).baseAddress,
                                         capacity, &written)
                }
                return ips_apt_gzip_decode(input.bindMemory(to: UInt8.self).baseAddress,
                                            member.data.count,
                                            output.bindMemory(to: UInt8.self).baseAddress,
                                            capacity, &written)
            }
        }
        guard status == 0, written > 0, written <= DebControlParser.maximumTarBytes else {
            throw DebControlError.invalidTar
        }
        return Data(result.prefix(written))
    }

    static func inspect(_ deb: URL) throws -> DebControlInfo {
        let tar = try extractTar(DebInspector.readControlMember(deb))
        return try DebControlParser.parse(DebControlParser.controlText(fromTar: tar))
    }

    static func stageDependencies(_ source: URL, destination: URL,
                                  depends: String, preDepends: String) throws {
        guard source.standardizedFileURL != destination.standardizedFileURL,
              !FileManager.default.fileExists(atPath: destination.path) else {
            throw DebError.unsafeHeader
        }
        let member = try DebInspector.readControlMember(source)
        let oldTar = try extractTar(member)
        let oldText = try DebControlParser.controlText(fromTar: oldTar)
        let original = try DebControlParser.parse(oldText)
        let newText = try DebControlRepack.editControl(oldText, depends: depends, preDepends: preDepends)
        let newTar = try DebControlRepack.rewriteTar(oldTar, control: newText)
        let newMember: Data
        if member.name == "control.tar" {
            newMember = newTar
        } else if member.name == "control.tar.zst" {
            newMember = try DebCodecZstd.encode(newTar)
        } else {
            var zipped = Data(count: 4_000_000)
            let capacity = zipped.count
            var written = 0
            let status = newTar.withUnsafeBytes { input in
                zipped.withUnsafeMutableBytes { output in
                    if member.name == "control.tar.xz" {
                    return ips_xz_encode(input.bindMemory(to: UInt8.self).baseAddress,
                                         newTar.count,
                                         output.bindMemory(to: UInt8.self).baseAddress,
                                         capacity, &written)
                }
                return ips_bounded_gzip_encode(input.bindMemory(to: UInt8.self).baseAddress,
                                                newTar.count,
                                                output.bindMemory(to: UInt8.self).baseAddress,
                                                capacity, &written)
                }
            }
            guard status == 0, written > 0, written <= DebControlParser.maximumTarBytes else {
                throw DebControlError.tooLarge
            }
            newMember = Data(zipped.prefix(written))
        }
        let temp = destination.deletingLastPathComponent()
            .appendingPathComponent(UUID().uuidString + ".deb.tmp")
        defer { try? FileManager.default.removeItem(at: temp) }
        try DebInspector.stageControlMember(source, destination: temp, replacement: newMember)
        let verified = try inspect(temp)
        guard verified.package == original.package,
              verified.version == original.version,
              verified.architecture == original.architecture,
              verified.depends.map(\.raw).joined(separator: ", ") == depends,
              verified.preDepends.map(\.raw).joined(separator: ", ") == preDepends else {
            throw DebControlError.malformedControl
        }
        try FileManager.default.moveItem(at: temp, to: destination)
    }
}
