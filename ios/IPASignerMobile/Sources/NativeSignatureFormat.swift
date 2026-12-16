import Foundation

/// Format-only builders. No Apple trust decision or installation claim.
/// References: XNU cs_blobs.h, RFC 5652, Apple TN3126.
enum NativeSignatureFormat {
    enum Failure: Error { case malformed, unsupported, capacity, digest, invalidCertificate }
    typealias Digest = (Data) throws -> Data
    static func be32(_ value: UInt32) -> Data {
        Data([UInt8(truncatingIfNeeded: value >> 24), UInt8(truncatingIfNeeded: value >> 16), UInt8(truncatingIfNeeded: value >> 8), UInt8(truncatingIfNeeded: value)])
    }
    static func be64(_ value: UInt64) -> Data { be32(UInt32(value >> 32)) + be32(UInt32(truncatingIfNeeded: value)) }
    static func blob(_ magic: UInt32, _ body: Data) throws -> Data {
        guard body.count <= Int(UInt32.max) - 8 else { throw Failure.capacity }
        return be32(magic) + be32(UInt32(body.count + 8)) + body
    }
    static func entitlementsXML(_ bytes: Data) throws -> Data { try blob(0xfade7171, bytes) }
    static func emptyRequirements() throws -> Data { try blob(0xfade0c01, be32(0)) }
    static func codeDirectory(identifier: String, team: String, codeLimit: UInt32, pageSize: Int,
                              pageHashes: [Data], specialHashes: [Int: Data],
                              execBase: UInt64, execLimit: UInt64, mainExecutable: Bool) throws -> Data {
        guard !identifier.isEmpty, identifier.utf8.count <= 255, !identifier.utf8.contains(0),
              team.utf8.count == 10, team.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) }),
              [4096,16384].contains(pageSize), codeLimit > 0,
              pageHashes.count == (Int(codeLimit) + pageSize - 1) / pageSize,
              pageHashes.allSatisfy({ $0.count == 32 }),
              specialHashes.allSatisfy({ (1...7).contains($0.key) && $0.value.count == 32 }),
              execBase <= UInt64(codeLimit), execLimit <= UInt64(codeLimit) - execBase else { throw Failure.malformed }
        let id = Data(identifier.utf8) + Data([0]), tid = Data(team.utf8) + Data([0])
        let header = 88, teamOffset = header + id.count
        let nSpecial = specialHashes.keys.max() ?? 0
        let hashOffset = teamOffset + tid.count + nSpecial * 32
        let length = hashOffset + pageHashes.count * 32
        guard length <= Int(UInt32.max) else { throw Failure.capacity }
        var out = Data()
        for v in [UInt32(0xfade0c02), UInt32(length), 0x20400, 0, UInt32(hashOffset), UInt32(header), UInt32(nSpecial), UInt32(pageHashes.count), codeLimit] { out += be32(v) }
        out += Data([32, 2, 0, pageSize == 4096 ? 12 : 14])
        for v in [UInt32(0), 0, UInt32(teamOffset), 0] { out += be32(v) }
        out += be64(0) + be64(execBase) + be64(execLimit) + be64(mainExecutable ? 1 : 0)
        guard out.count == header else { throw Failure.malformed }
        out += id + tid
        if nSpecial > 0 { for slot in stride(from: nSpecial, through: 1, by: -1) { out += specialHashes[slot] ?? Data(repeating: 0, count: 32) } }
        for hash in pageHashes { out += hash }
        return out
    }
    static func superBlob(_ slots: [UInt32: Data]) throws -> Data {
        guard slots[0] != nil, slots[0x10000] != nil, slots.count <= 16,
              slots.allSatisfy({ $0.value.count >= 8 && $0.value.count <= 32 * 1024 * 1024 }) else { throw Failure.malformed }
        var indexes = Data(), body = Data()
        for key in slots.keys.sorted() {
            let bytes = slots[key]!
            let size = bytes.dropFirst(4).prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard size == bytes.count else { throw Failure.malformed }
            indexes += be32(key) + be32(UInt32(12 + slots.count * 8 + body.count))
            body += bytes
        }
        return try blob(0xfade0cc0, be32(UInt32(slots.count)) + indexes + body)
    }
}

/// Minimal DER encoder and bounded certificate issuer/serial extraction.
enum NativeDER {
    typealias Failure = NativeSignatureFormat.Failure
    static func tlv(_ tag: UInt8, _ value: Data) -> Data {
        var n = value.count, lengths = [UInt8]()
        if n < 128 { lengths = [UInt8(n)] }
        else { while n > 0 { lengths.insert(UInt8(truncatingIfNeeded: n), at: 0); n >>= 8 }; lengths.insert(0x80 | UInt8(lengths.count), at: 0) }
        return Data([tag] + lengths) + value
    }
    static func seq(_ values: [Data]) -> Data { tlv(0x30, values.reduce(Data(), +)) }
    static func set(_ values: [Data]) -> Data { tlv(0x31, values.sorted { $0.lexicographicallyPrecedes($1) }.reduce(Data(), +)) }
    static func oid(_ bytes: [UInt8]) -> Data { tlv(6, Data(bytes)) }
    static func integer(_ byte: UInt8) -> Data { tlv(2, Data([byte])) }
    static let null = Data([5,0])
    struct Node { let tag: UInt8; let start: Int; let content: Int; let end: Int }
    static func read(_ bytes: [UInt8], _ p: inout Int, _ limit: Int) throws -> Node {
        let start = p
        guard p >= 0, limit <= bytes.count, p + 2 <= limit else { throw Failure.malformed }
        let tag = bytes[p]; p += 1
        guard tag & 0x1f != 0x1f else { throw Failure.malformed }
        var length = Int(bytes[p]); p += 1
        if length >= 128 {
            let width = length & 127
            guard (1...4).contains(width), p + width <= limit, bytes[p] != 0 else { throw Failure.malformed }
            length = 0; for _ in 0..<width { length = length * 256 + Int(bytes[p]); p += 1 }
            guard length >= 128 else { throw Failure.malformed }
        }
        guard length <= limit - p else { throw Failure.malformed }
        let node = Node(tag: tag, start: start, content: p, end: p + length); p += length; return node
    }
    static func issuerSerial(_ cert: Data) throws -> Data {
        guard cert.count <= 65536 else { throw Failure.invalidCertificate }
        let b = [UInt8](cert); var p = 0
        let outer = try read(b, &p, b.count)
        guard outer.tag == 0x30, outer.end == b.count else { throw Failure.invalidCertificate }
        p = outer.content
        let tbs = try read(b, &p, outer.end)
        guard tbs.tag == 0x30 else { throw Failure.invalidCertificate }
        p = tbs.content
        var serial = try read(b, &p, tbs.end)
        if serial.tag == 0xa0 { serial = try read(b, &p, tbs.end) }
        let alg = try read(b, &p, tbs.end), issuer = try read(b, &p, tbs.end)
        guard serial.tag == 2, serial.end > serial.content, alg.tag == 0x30, issuer.tag == 0x30 else { throw Failure.invalidCertificate }
        return seq([Data(b[issuer.start..<issuer.end]), Data(b[serial.start..<serial.end])])
    }
}

/// Detached CMS SignedData. Signed attributes use DER SET tag for signature input.
/// Apple-specific hash agility and trust-chain verification are separate work.
enum NativeDetachedCMS {
    enum KeyKind { case rsa, ecdsa }
    private static let dataOID = NativeDER.oid([0x2a,0x86,0x48,0x86,0xf7,0x0d,1,7,1])
    private static let signedOID = NativeDER.oid([0x2a,0x86,0x48,0x86,0xf7,0x0d,1,7,2])
    private static let digestOID = NativeDER.oid([0x60,0x86,0x48,1,0x65,3,4,2,1])
    static func make(content: Data, certificate: Data, chain: [Data], kind: KeyKind,
                     digest: NativeSignatureFormat.Digest, appleHashAgility: Bool = false, sign: (Data) throws -> Data) throws -> Data {
        let hash = try digest(content)
        guard hash.count == 32, chain.count <= 8, chain.allSatisfy({ !$0.isEmpty && $0.count <= 65536 }) else { throw NativeSignatureFormat.Failure.digest }
        let digestAlg = NativeDER.seq([digestOID])
        let ctype = NativeDER.seq([NativeDER.oid([0x2a,0x86,0x48,0x86,0xf7,0x0d,1,9,3]), NativeDER.set([dataOID])])
        let md = NativeDER.seq([NativeDER.oid([0x2a,0x86,0x48,0x86,0xf7,0x0d,1,9,4]), NativeDER.set([NativeDER.tlv(4, hash)])])
        var attributes = [ctype, md]
        if appleHashAgility {
            // Apple hash agility v1 plist and v2 digest set. SHA-256-only
            // CodeDirectory, no unverified alternate digest algorithms.
            guard content.count >= 40, content.prefix(4) == NativeSignatureFormat.be32(0xfade0c02), content[37] == 2 else { throw NativeSignatureFormat.Failure.malformed }
            let plist = try PropertyListSerialization.data(fromPropertyList:["cdhashes":[Data(hash.prefix(20))]],format:.xml,options:0)
            let base: [UInt8] = [0x2a,0x86,0x48,0x86,0xf7,0x63,0x64,9]
            attributes.append(NativeDER.seq([NativeDER.oid(base+[1]),NativeDER.set([NativeDER.tlv(4,plist)])]))
            attributes.append(NativeDER.seq([NativeDER.oid(base+[2]),NativeDER.set([NativeDER.seq([digestOID,NativeDER.tlv(4,hash)])])]))
        }
        let attrs = NativeDER.set(attributes)
        let signature = try sign(attrs)
        guard !signature.isEmpty, signature.count <= 16384 else { throw NativeSignatureFormat.Failure.malformed }
        let sigAlg = kind == .rsa ? NativeDER.seq([NativeDER.oid([0x2a,0x86,0x48,0x86,0xf7,0x0d,1,1,1]), NativeDER.null]) : NativeDER.seq([NativeDER.oid([0x2a,0x86,0x48,0xce,0x3d,4,3,2])])
        var implicit = attrs; implicit[implicit.startIndex] = 0xa0
        let signer = try NativeDER.seq([NativeDER.integer(1), NativeDER.issuerSerial(certificate), digestAlg, implicit, sigAlg, NativeDER.tlv(4, signature)])
        let certs = Array(Set([certificate] + chain)).sorted { $0.lexicographicallyPrecedes($1) }
        let signed = NativeDER.seq([NativeDER.integer(1), NativeDER.set([digestAlg]), NativeDER.seq([dataOID]), NativeDER.tlv(0xa0, certs.reduce(Data(), +)), NativeDER.set([signer])])
        return NativeDER.seq([signedOID, NativeDER.tlv(0xa0, signed)])
    }
}
