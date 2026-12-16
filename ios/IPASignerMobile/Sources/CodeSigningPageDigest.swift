import Foundation
import CryptoKit

/// SHA-256 code-slot digest generation for an explicitly located Mach-O slice.
/// Does not discover LC_CODE_SIGNATURE, build a CodeDirectory or sign an IPA.
/// Reads bounded pages rather than holding a large executable in RAM.
enum CodeSigningPageDigest {
    enum Failure: Error { case invalidRange, truncated }
    static let supportedPageSizes = [4096, 16384]
    static let maxCodeBytes: UInt64 = 2 * 1024 * 1024 * 1024

    static func slots(in file: URL, sliceOffset: UInt64, codeLimit: UInt64, pageSize: Int = 4096) throws -> [Data] {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard supportedPageSizes.contains(pageSize), file.isFileURL, values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size >= 0, codeLimit > 0, codeLimit <= maxCodeBytes,
              sliceOffset <= UInt64(size), codeLimit <= UInt64(size) - sliceOffset else { throw Failure.invalidRange }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: sliceOffset)
        var remaining = codeLimit
        var hashes: [Data] = []
        hashes.reserveCapacity(Int((remaining + UInt64(pageSize - 1)) / UInt64(pageSize)))
        while remaining > 0 {
            let needed = Int(min(remaining, UInt64(pageSize)))
            let data = try handle.read(upToCount: needed) ?? Data()
            guard data.count == needed else { throw Failure.truncated }
            hashes.append(Data(SHA256.hash(data: data)))
            remaining -= UInt64(needed)
        }
        return hashes
    }
}
