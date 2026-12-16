import Foundation
import CryptoKit

/// Read-only CMS payload decoding. This intentionally does not validate CMS
/// signatures, the Apple trust chain, private keys, or actual device eligibility.
struct LocalProfileMetadata {
    let appID: String
    let team: String
    let expires: Date
    let groups: Set<String>
    let certificateHashes: Set<String>
    let devices: Set<String>
    let allDevices: Bool
    let development: Bool
    let entitlementGrants: [String:Any]
    let rawCMS: Data

    enum Failure: LocalizedError {
        case invalid, tooLarge
        var errorDescription: String? {
            switch self {
            case .invalid: return "描述文件 CMS 或必要字段无效。"
            case .tooLarge: return "描述文件超过 4 MiB 限制。"
            }
        }
    }

    private struct TLV { let tag: UInt8; let body: Range<Int> }
    private static func node(_ bytes: [UInt8], _ cursor: inout Int, _ end: Int) throws -> TLV {
        guard cursor >= 0, end <= bytes.count, cursor + 2 <= end else { throw Failure.invalid }
        let tag = bytes[cursor]; cursor += 1
        guard tag & 0x1f != 0x1f else { throw Failure.invalid }
        let first = Int(bytes[cursor]); cursor += 1
        var size = first
        if first & 0x80 != 0 {
            let count = first & 0x7f
            guard count > 0, count <= 4, cursor + count <= end, bytes[cursor] != 0 else { throw Failure.invalid }
            size = 0
            for _ in 0..<count { size = (size << 8) | Int(bytes[cursor]); cursor += 1 }
            guard size >= 128 else { throw Failure.invalid }
        }
        guard size <= end - cursor else { throw Failure.invalid }
        let result = TLV(tag: tag, body: cursor..<(cursor + size)); cursor += size
        return result
    }
    private static func children(_ bytes: [UInt8], _ n: TLV) throws -> [TLV] {
        var p = n.body.lowerBound
        var result: [TLV] = []
        while p < n.body.upperBound {
            guard result.count < 128 else { throw Failure.invalid }
            result.append(try node(bytes, &p, n.body.upperBound))
        }
        return result
    }
    static func payload(_ data: Data) throws -> Data {
        guard data.count <= 4 * 1024 * 1024 else { throw Failure.tooLarge }
        let bytes = [UInt8](data)
        let signedData: [UInt8] = [0x2a,0x86,0x48,0x86,0xf7,0x0d,1,7,2]
        let dataOID: [UInt8] = [0x2a,0x86,0x48,0x86,0xf7,0x0d,1,7,1]
        var p = 0
        let root = try node(bytes, &p, bytes.count)
        guard p == bytes.count, root.tag == 0x30 else { throw Failure.invalid }
        let outer = try children(bytes, root)
        guard outer.count == 2, outer[0].tag == 6, Array(bytes[outer[0].body]) == signedData, outer[1].tag == 0xa0 else { throw Failure.invalid }
        let wrapper = try children(bytes, outer[1])
        guard wrapper.count == 1, wrapper[0].tag == 0x30 else { throw Failure.invalid }
        let fields = try children(bytes, wrapper[0])
        guard fields.count >= 4, fields[0].tag == 2, fields[1].tag == 0x31, fields[2].tag == 0x30, fields.last?.tag == 0x31 else { throw Failure.invalid }
        let content = try children(bytes, fields[2])
        guard content.count == 2, content[0].tag == 6, Array(bytes[content[0].body]) == dataOID, content[1].tag == 0xa0 else { throw Failure.invalid }
        let octets = try children(bytes, content[1])
        guard octets.count == 1 else { throw Failure.invalid }
        if octets[0].tag == 4 { return Data(bytes[octets[0].body]) }
        // Constructed definite-length OCTET STRING is accepted only one level deep.
        guard octets[0].tag == 0x24 else { throw Failure.invalid }
        let chunks = try children(bytes, octets[0]); var result = Data()
        for part in chunks { guard part.tag == 4 else { throw Failure.invalid }; result.append(contentsOf: bytes[part.body]) }
        return result
    }
    static func decode(_ cms: Data) throws -> LocalProfileMetadata {
        let content = try payload(cms)
        guard let dict = try PropertyListSerialization.propertyList(from: content, format: nil) as? [String: Any],
              let teams = dict["TeamIdentifier"] as? [String], teams.count == 1,
              let team = teams.first, team.range(of: "^[A-Z0-9]{10}$", options: .regularExpression) != nil,
              let ent = dict["Entitlements"] as? [String: Any],
              ent["com.apple.developer.team-identifier"] as? String == team,
              let id = ent["application-identifier"] as? String, id.hasPrefix(team + "."),
              let expires = dict["ExpirationDate"] as? Date,
              let certs = dict["DeveloperCertificates"] as? [Data], !certs.isEmpty, certs.count <= 32,
              certs.allSatisfy({ !$0.isEmpty && $0.count <= 65536 }) else { throw Failure.invalid }
        let devices = dict["ProvisionedDevices"] as? [String] ?? []
        let groups = ent["com.apple.security.application-groups"] as? [String] ?? []
        guard devices.count <= 20000, groups.count <= 128 else { throw Failure.invalid }
        let hashes = Set(certs.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() })
        return LocalProfileMetadata(appID: id, team: team, expires: expires, groups: Set(groups),
                                    certificateHashes: hashes, devices: Set(devices.map { $0.uppercased() }),
                                    allDevices: dict["ProvisionsAllDevices"] as? Bool == true,
                                    development: ent["get-task-allow"] as? Bool == true, entitlementGrants: ent, rawCMS: cms)
    }

    static func read(_ url: URL) throws -> LocalProfileMetadata {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard url.isFileURL, url.pathExtension.lowercased() == "mobileprovision", values.isRegularFile == true,
              values.isSymbolicLink == false, let size = values.fileSize, size > 0 else { throw Failure.invalid }
        guard size <= 4 * 1024 * 1024 else { throw Failure.tooLarge }
        let reader = try FileHandle(forReadingFrom: url); defer { try? reader.close() }
        let bytes = try reader.read(upToCount: 4 * 1024 * 1024 + 1) ?? Data()
        guard bytes.count == size else { throw Failure.invalid }
        return try decode(bytes)
    }
}

struct LocalProfilePlan {
    let componentCount: Int
    let matchedCount: Int
    let commonCertificateCount: Int
    let commonCertificateHashes: Set<String>
    let earliestExpiry: Date?
    let findings: [String]
    var completeMetadata: Bool { findings.isEmpty && matchedCount == componentCount && commonCertificateCount > 0 }

    func authorizes(certificateSHA256: String) -> Bool {
        completeMetadata && commonCertificateHashes.contains(certificateSHA256)
    }

    // Batch review may inspect a larger saved set. A manual selection or a
    // committed set must contain only the exact profiles the user approved.
    static func evaluate(ids: [String], profiles: [LocalProfileMetadata], now: Date = Date(),
                         requireExactSelection: Bool = false) -> LocalProfilePlan {
        var findings: [String] = []
        var chosen: [LocalProfileMetadata] = []
        let validIDs = ids.count > 0 && ids.count <= 32 && Set(ids).count == ids.count && ids.allSatisfy {
            $0.utf8.count <= 255 && $0.range(of: "^[A-Za-z0-9_-]+(?:\\.[A-Za-z0-9_-]+)+\\z", options: .regularExpression) != nil
        }
        guard validIDs else { return LocalProfilePlan(componentCount: ids.count, matchedCount: 0, commonCertificateCount: 0, commonCertificateHashes: [], earliestExpiry: nil, findings: ["组件标识不完整或重复。"]) }
        for id in ids {
            let matches = profiles.filter { $0.appID == $0.team + "." + id && $0.expires > now && ($0.allDevices || !$0.devices.isEmpty) }
            if matches.count == 1 { chosen.append(matches[0]) }
            else { findings.append(id + (matches.isEmpty ? "：缺少当前有效的精确 Profile" : "：存在多个候选 Profile，请只保留一个")) }
        }
        let common = chosen.dropFirst().reduce(chosen.first?.certificateHashes ?? []) { $0.intersection($1.certificateHashes) }
        if chosen.count == ids.count {
            if requireExactSelection && profiles.count != chosen.count {
                findings.append("存在未参与匹配的描述文件，请移除过期、重复或无关的 Profile，每个组件只保留一份。")
            }
            if Set(chosen.map(\.team)).count != 1 { findings.append("组件 Team 不一致。") }
            if common.isEmpty { findings.append("没有共同授权的签名证书。") }
            if Set(chosen.map(\.development)).count != 1 { findings.append("开发与分发描述文件不能混用。") }
            let deviceProfiles = chosen.filter { !$0.allDevices }
            if !deviceProfiles.isEmpty {
                let commonDevices = deviceProfiles.dropFirst().reduce(deviceProfiles[0].devices) { $0.intersection($1.devices) }
                if commonDevices.isEmpty { findings.append("组件没有共同授权设备。") }
            }
            if ids.contains(NativeLocalPreset.gestaltTarget) {
                if Set(ids) != Set([NativeLocalPreset.gestaltTarget, NativeLocalPreset.gestaltTarget + NativeLocalPreset.gestaltSuffix]) ||
                    !chosen.allSatisfy({ p in p.team == "J9U58ZCYDX" && p.groups == [NativeLocalPreset.gestaltGroup] && !p.allDevices && !p.devices.isEmpty && (p.entitlementGrants["get-task-allow"] as? Bool) == false && p.entitlementGrants["com.apple.developer.networking.networkextension"] == nil && p.entitlementGrants["com.apple.developer.networking.vpn.api"] == nil }) ||
                    Set(chosen.map(\.devices)).count != 1 || Set(chosen.map(\.certificateHashes)).count != 1 {
                    findings.append("GestaltX 必须使用同 Team、同证书集合、同设备集合、共同 Group 的精确 Ad Hoc 双组件授权。")
                }
            }
            if ids.contains("com.deerma.ipasigner.mobile") {
                if Set(ids) != Set(["com.deerma.ipasigner.mobile", "com.deerma.ipasigner.mobile.shareimport"]) ||
                    !chosen.allSatisfy({ $0.groups.contains("group.com.deerma.ipasigner.mobile") }) {
                    findings.append("自研主 App、ShareImport 和共同 App Group 必须齐全。")
                }
            }
        }
        return LocalProfilePlan(componentCount: ids.count, matchedCount: chosen.count, commonCertificateCount: common.count, commonCertificateHashes: common,
                                earliestExpiry: chosen.map(\.expires).min(), findings: findings)
    }
}
