import Foundation
import CoreFoundation

/// Apple-style DER plist dictionary. Only types supported by the entitlement
/// format are encoded; the XML and DER blobs are generated from the same map.
/// Encoding is not an authorization or trust decision.
enum NativeEntitlementSeal {
    typealias Failure = NativeSignatureFormat.Failure
    static func integer(_ n: Int64) -> Data {
        var b = [UInt8](NativeSignatureFormat.be64(UInt64(bitPattern: n)))
        while b.count > 1 && ((b[0] == 0 && b[1] & 0x80 == 0) || (b[0] == 0xff && b[1] & 0x80 != 0)) { b.removeFirst() }
        return NativeDER.tlv(2, Data(b))
    }
    private static func value(_ obj: Any, depth: Int) throws -> Data {
        guard depth <= 16 else { throw Failure.capacity }
        if let s = obj as? String { guard s.utf8.count <= 65536 else { throw Failure.capacity }; return NativeDER.tlv(12, Data(s.utf8)) }
        if let n = obj as? NSNumber {
            if CFGetTypeID(n) == CFBooleanGetTypeID() { return NativeDER.tlv(1, Data([n.boolValue ? 0xff : 0])) }
            guard ["c","C","s","S","i","I","l","L","q","Q"].contains(String(cString:n.objCType)), let v = Int64(n.stringValue) else { throw Failure.unsupported }
            return integer(v)
        }
        if let a = obj as? [Any] {
            guard a.count <= 4096 else { throw Failure.capacity }
            return try NativeDER.seq(a.map { try value($0, depth:depth+1) })
        }
        if let d = obj as? [String:Any] {
            guard d.count <= 4096 else { throw Failure.capacity }
            var body = Data()
            for key in d.keys.sorted(by: { $0.utf8.lexicographicallyPrecedes($1.utf8) }) {
                guard !key.isEmpty, key.utf8.count <= 4096 else { throw Failure.malformed }
                body += try NativeDER.seq([NativeDER.tlv(12, Data(key.utf8)), value(d[key]!,depth:depth+1)])
                guard body.count <= 2*1024*1024 else { throw Failure.capacity }
            }
            return NativeDER.tlv(0xb0,body)
        }
        throw Failure.unsupported
    }
    static func encode(_ map: [String:Any]) throws -> Data {
        let der = try NativeDER.tlv(0x70,integer(1)+value(map,depth:0))
        guard der.count <= 2*1024*1024 else { throw Failure.capacity }
        return der
    }
    static func blobs(_ map: [String:Any]) throws -> (xml:Data,der:Data) {
        let der = try encode(map)
        let xml = try PropertyListSerialization.data(fromPropertyList:map,format:.xml,options:0)
        guard xml.count <= 2*1024*1024 else { throw Failure.capacity }
        return (try NativeSignatureFormat.entitlementsXML(xml),try NativeSignatureFormat.blob(0xfade7172,der))
    }
    /// Explicit requested claims only. No implicit capability escalation or
    /// copying every capability of the provisioning profile into the executable.
    static func authorized(_ requested:[String:Any], by grants:[String:Any]) throws -> [String:Any] {
        for (key,claim) in requested {
            guard let grant = grants[key] else { throw Failure.unsupported }
            func matches(_ c:Any,_ g:Any) throws -> Bool {
                if let cs = c as? String, let gs = g as? String {
                    if cs.contains("*") { return false }
                    if cs == gs { return true }
                    if ["application-identifier","keychain-access-groups"].contains(key), gs.hasSuffix(".*"), !gs.dropLast().contains("*") { return cs.hasPrefix(String(gs.dropLast())) && cs.count > gs.count-1 }
                    return false
                }
                if let ca = c as? [Any], let ga = g as? [Any] {
                    for element in ca { var found = false; for allowed in ga { if try matches(element,allowed) { found = true; break } }; if !found { return false } }
                    return true
                }
                return try value(c,depth:0) == value(g,depth:0)
            }
            guard try matches(claim,grant) else { throw Failure.unsupported }
        }
        return requested
    }
}
