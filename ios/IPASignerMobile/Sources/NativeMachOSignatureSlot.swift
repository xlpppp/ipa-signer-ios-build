import Foundation

/// Thin ARM64 Mach-O only. Existing terminal LC_CODE_SIGNATURE allocation only.
/// No relocation, no modification of LC_* or LINKEDIT, no encrypted IPA support.
struct NativeMachOSignatureSlot {
    typealias Failure = NativeSignatureFormat.Failure
    let offset: Int
    let capacity: Int
    let execBase: UInt64
    let execLimit: UInt64
    let mainExecutable: Bool
    static func locate(header: Data, fileLength: Int) throws -> Self {
        let b = [UInt8](header)
        func u32(_ p: Int) -> UInt32 { (0..<4).reduce(UInt32(0)) { $0 | (UInt32(b[p+$1]) << ($1*8)) } }
        func u64(_ p: Int) -> UInt64 { UInt64(u32(p)) | (UInt64(u32(p+4)) << 32) }
        guard fileLength >= 32, b.count >= 32, u32(0) == 0xfeedfacf, u32(4) == 0x0100000c, [2,6,8].contains(u32(12)) else { throw Failure.unsupported }
        let count = Int(u32(16)), size = Int(u32(20))
        guard count <= 8192, size <= 2*1024*1024, size <= b.count-32 else { throw Failure.malformed }
        var cursor = 32, signature: (Int,Int)?, linkedit: (UInt64,UInt64)?, text: (UInt64,UInt64)?
        for _ in 0..<count {
            guard cursor <= 32+size-8 else { throw Failure.malformed }
            let command = u32(cursor), n = Int(u32(cursor+4))
            guard n >= 8, n % 8 == 0, n <= 32+size-cursor else { throw Failure.malformed }
            switch command {
            case 0x1d:
                guard n == 16, signature == nil else { throw Failure.malformed }
                signature = (Int(u32(cursor+8)),Int(u32(cursor+12)))
            case 0x2c,0x21:
                guard n >= 20, u32(cursor+16) == 0 else { throw Failure.unsupported }
            case 0x19:
                guard n >= 72 else { throw Failure.malformed }
                let name = String(bytes: b[(cursor+8)..<(cursor+24)].prefix(while: {$0 != 0}), encoding: .ascii)
                let off = u64(cursor+40), len = u64(cursor+48)
                guard off <= UInt64(fileLength), len <= UInt64(fileLength)-off else { throw Failure.malformed }
                if name == "__LINKEDIT" { guard linkedit == nil else { throw Failure.malformed }; linkedit = (off,len) }
                if name == "__TEXT" { guard text == nil, u32(cursor+60) & 4 != 0 else { throw Failure.malformed }; text = (off,len) }
            default: break
            }
            cursor += n
        }
        guard cursor == 32+size, let s = signature, let l = linkedit, let t = text,
              s.0 >= cursor, s.0 <= fileLength, s.1 >= 12, s.1 == fileLength-s.0,
              UInt64(s.0) >= l.0, UInt64(fileLength) == l.0+l.1,
              t.0 <= UInt64(s.0), t.1 <= UInt64(s.0)-t.0 else { throw Failure.unsupported }
        return Self(offset:s.0, capacity:s.1, execBase:t.0, execLimit:t.1, mainExecutable:u32(12)==2)
    }
    func replacing(in bytes: Data, with signature: Data) throws -> Data {
        guard offset >= 0, capacity >= 12, offset <= bytes.count, capacity == bytes.count-offset,
              signature.count >= 12, signature.count <= capacity,
              signature.prefix(4) == NativeSignatureFormat.be32(0xfade0cc0),
              bytes.subdata(in: offset..<(offset+4)) == NativeSignatureFormat.be32(0xfade0cc0),
              signature.dropFirst(4).prefix(4).reduce(UInt32(0), { ($0 << 8) | UInt32($1) }) == signature.count else { throw Failure.capacity }
        let oldLength = Int(bytes.subdata(in:(offset+4)..<(offset+8)).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        guard oldLength >= 12, oldLength <= capacity, bytes[(offset+oldLength)..<bytes.count].allSatisfy({$0 == 0}) else { throw Failure.unsupported }
        // Do not permit a stale plan or changed load commands.
        let current = try Self.locate(header: bytes.prefix(2*1024*1024+32), fileLength:bytes.count)
        guard current.offset == offset, current.capacity == capacity, current.execBase == execBase, current.execLimit == execLimit, current.mainExecutable == mainExecutable else { throw Failure.malformed }
        return bytes.prefix(offset) + signature + Data(repeating:0,count:capacity-signature.count)
    }
}
