import Foundation
#if canImport(libzstd)
import libzstd
#endif

/// ZSTD via the pinned facebook/zstd source package (no system lib dependency on iOS).
/// Decoding is bounded to a complete single frame; never executes package content.
enum DebCodecZstd {
    static let maximumCompressed = 4_000_000
    static let maximumTar = 16_777_216

    static func decode(_ input: Data) throws -> Data {
        guard !input.isEmpty, input.count <= maximumCompressed else { throw DebControlError.tooLarge }
        #if canImport(libzstd)
        let frameSize = input.withUnsafeBytes { raw in
            ZSTD_findFrameCompressedSize(raw.baseAddress, input.count)
        }
        guard ZSTD_isError(frameSize) == 0, frameSize == input.count else {
            throw DebControlError.invalidTar
        }
        var result = Data(count: maximumTar + 1)
        let capacity = result.count
        let size = input.withUnsafeBytes { src in
            result.withUnsafeMutableBytes { dst in
                ZSTD_decompress(dst.baseAddress, capacity, src.baseAddress, input.count)
            }
        }
        guard ZSTD_isError(size) == 0, size > 0, size <= maximumTar else {
            throw DebControlError.invalidTar
        }
        return Data(result.prefix(size))
        #else
        throw DebControlError.unsupportedCompression
        #endif
    }

    static func encode(_ input: Data) throws -> Data {
        guard !input.isEmpty, input.count <= maximumTar else { throw DebControlError.tooLarge }
        #if canImport(libzstd)
        var result = Data(count: maximumCompressed)
        let capacity = result.count
        let size = input.withUnsafeBytes { src in
            result.withUnsafeMutableBytes { dst in
                ZSTD_compress(dst.baseAddress, capacity, src.baseAddress, input.count, 3)
            }
        }
        guard ZSTD_isError(size) == 0, size > 0, size < maximumCompressed else {
            throw DebControlError.tooLarge
        }
        return Data(result.prefix(size))
        #else
        throw DebControlError.unsupportedCompression
        #endif
    }
}
