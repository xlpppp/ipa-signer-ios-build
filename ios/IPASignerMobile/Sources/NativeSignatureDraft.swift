import Foundation
import CryptoKit
import ZIPFoundation

/// Produces a non-installable detached signing draft. No source archive changes.
/// Main-component-only experimental signing. Nested components remain unchanged;
/// Apple trust, resource rules and installation are not verified.
enum NativeSignatureDraft {
    struct Result {
        let codeDirectory: Data
        let cms: Data
        let superBlob: Data
        let cdhash: String
        let reservedBytes: Int
        let resourceInventory: Data
        let experimentalBinary: Data
        let codeResources: Data
        let sliceCount: Int
        let finalCapacity: Int
        let nestedOrder: [String]
        var fitsExistingSlot: Bool { superBlob.count <= reservedBytes }
    }
    private static let maxBinary = 128 * 1024 * 1024
    static func build(ipa: URL, identifier: String, profile: LocalProfileMetadata, identity: LocalSigningIdentity) throws -> Result {
        guard profile.appID == profile.team + "." + identifier, profile.expires > Date(),
              profile.certificateHashes.contains(identity.certificateSHA256) else { throw LocalSigningIdentity.Failure.notAuthorized }
        let inspection = try ArchiveWorkbench.inspect(ipa)
        guard inspection.bundleID == identifier, inspection.entries.reduce(UInt64(0), { $0 + $1.size }) <= 256 * 1024 * 1024 else { throw ArchiveGuardError.malformed }
        let archive = try Archive(url: ipa, accessMode: .read)
        guard let plistPath = inspection.entries.map(\.path).first(where: { p in
            let parts = p.split(separator: "/"); return parts.count == 3 && parts[0] == "Payload" && parts[1].hasSuffix(".app") && parts[2] == "Info.plist"
        }) else { throw ArchiveGuardError.missingApp }
        func load(_ path: String, limit: Int) throws -> Data {
            guard let entry = archive[path], entry.type == .file, UInt64(entry.uncompressedSize) <= UInt64(limit) else { throw ArchiveGuardError.malformed }
            var result = Data()
            _ = try archive.extract(entry) { chunk in
                guard chunk.count <= limit-result.count else { throw ArchiveGuardError.suspicious }
                result.append(chunk)
            }
            return result
        }
        let info = try load(plistPath, limit: 4*1024*1024)
        guard let plist = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String:Any],
              let executable = plist["CFBundleExecutable"] as? String, !executable.isEmpty,
              !executable.contains("/"), !executable.contains("\\"), executable != ".", executable != ".." else { throw ArchiveGuardError.malformed }
        let root = String(plistPath.dropLast("Info.plist".count)), binaryPath = root+executable
        let bytes = try load(binaryPath, limit: maxBinary)
        func sha(_ data: Data) -> Data { Data(SHA256.hash(data:data)) }
        var requested = try NativeComponentSignature.originalClaims(bytes)
        requested["application-identifier"] = profile.appID
        requested["com.apple.developer.team-identifier"] = profile.team
        let claims = try NativeEntitlementSeal.authorized(requested, by:profile.entitlementGrants)
        var resources: [[String:Any]] = [], entries = [NativeResourceSeal.Entry](), nested = Set<String>()
        for entry in archive where entry.path.hasPrefix(root) && entry.path != root && entry.path != binaryPath {
            guard entry.type != .symlink else { throw ArchiveGuardError.suspicious }
            guard entry.type == .file else { continue }
            var hash256 = SHA256(), hash1 = Insecure.SHA1()
            _ = try archive.extract(entry) { hash256.update(data:$0); hash1.update(data:$0) }
            let relative = String(entry.path.dropFirst(root.count)), h = Data(hash256.finalize())
            entries.append(NativeResourceSeal.Entry(path:relative,sha1:Data(hash1.finalize()),sha256:h))
            let parts=relative.split(separator:"/")
            for i in parts.indices where parts[i].hasSuffix(".appex") || parts[i].hasSuffix(".framework") || parts[i].hasSuffix(".app") { nested.insert(parts[...i].joined(separator:"/")) }
            if relative.hasSuffix(".dylib") { nested.insert(relative) }
            resources.append(["path":relative,"sha256":h.map { String(format:"%02x",$0) }.joined()])
        }
        let codeResources = try NativeResourceSeal.make(entries,executable:executable)
        let result = try NativeComponentSignature.sign(bytes,identifier:identifier,team:profile.team,info:info,resources:codeResources,entitlements:claims,digest:sha,cms:{ cd in try identity.detachedCMS(for:cd) })
        guard let first=result.slices.first else { throw NativeSignatureFormat.Failure.malformed }
        let inventory = try JSONSerialization.data(withJSONObject:resources.sorted{ ($0["path"] as? String ?? "") < ($1["path"] as? String ?? "") },options:[.prettyPrinted,.sortedKeys])
        return Result(codeDirectory:first.codeDirectory,cms:first.cms,superBlob:first.superBlob,cdhash:sha(first.codeDirectory).prefix(20).map{String(format:"%02x",$0)}.joined(),reservedBytes:first.oldCapacity,resourceInventory:inventory,experimentalBinary:result.binary,codeResources:codeResources,sliceCount:result.slices.count,finalCapacity:first.capacity,nestedOrder:try NativeResourceSeal.signingOrder(Array(nested)))
    }
    /// Export only an explicitly labelled diagnostic ZIP, never a signed IPA.
    static func export(_ draft: Result, to destination: URL) throws {
        guard destination.pathExtension.lowercased() == "zip", !FileManager.default.fileExists(atPath:destination.path) else { throw ArchiveGuardError.suspicious }
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString+".zip")
        defer { try? FileManager.default.removeItem(at:temporary) }
        let archive = try Archive(url:temporary,accessMode:.create)
        let report = try JSONSerialization.data(withJSONObject:["status":"EXPERIMENTAL_NOT_INSTALLABLE","cdhash":draft.cdhash,"signatureBytes":draft.superBlob.count,"reservedBytes":draft.reservedBytes,"fitsExistingSlot":draft.fitsExistingSlot,"finalCapacity":draft.finalCapacity,"sliceCount":draft.sliceCount,"nestedSigningOrderNotExecuted":draft.nestedOrder],options:[.prettyPrinted,.sortedKeys])
        for (name,data) in [("CodeDirectory.bin",draft.codeDirectory),("DetachedCMS.der",draft.cms),("SuperBlob.bin",draft.superBlob),("ResourceInventory.json",draft.resourceInventory),("CodeResources.experimental.plist",draft.codeResources),("MainExecutable.experimental.bin",draft.experimentalBinary),("STATUS.json",report)] {
            _ = try archive.addEntry(with:name,type:.file,uncompressedSize:Int64(data.count),compressionMethod:.deflate) { position,size in
                let start = Int(position); guard start >= 0, start <= data.count, size >= 0 else { throw ArchiveGuardError.malformed }
                return data.subdata(in:start..<min(start+size,data.count))
            }
        }
        try FileManager.default.moveItem(at:temporary,to:destination)
    }
}
