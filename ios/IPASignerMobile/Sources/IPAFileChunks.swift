import Foundation

/// Shared by the host fixture and the pinned iDevice gateway source patch.
/// The input is a private, frozen regular file. The sink must accept the whole
/// chunk or throw. No complete IPA is materialized in memory.
enum IPAFileChunks {
    static let maximumBytes = Int64(4) * 1024 * 1024 * 1024
    static let chunkBytes = 1024 * 1024
    enum Failure: Error { case invalidSize, changedFile }

    static func transfer(_ url: URL, expectedSize: Int64, write: (Data) throws -> Void) throws {
        guard expectedSize > 0, expectedSize <= maximumBytes else { throw Failure.invalidSize }
        let attributes = try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard attributes.isRegularFile == true, attributes.isSymbolicLink == false,
              let size = attributes.fileSize, Int64(size) == expectedSize else { throw Failure.changedFile }
        let reader = try FileHandle(forReadingFrom:url)
        defer { try? reader.close() }
        var remaining = expectedSize
        while remaining > 0 {
            let requested = Int(min(Int64(chunkBytes),remaining))
            guard let data = try reader.read(upToCount:requested), !data.isEmpty, data.count <= requested else { throw Failure.changedFile }
            try write(data)
            remaining -= Int64(data.count)
        }
        guard (try reader.read(upToCount:1) ?? Data()).isEmpty else { throw Failure.changedFile }
    }
}
