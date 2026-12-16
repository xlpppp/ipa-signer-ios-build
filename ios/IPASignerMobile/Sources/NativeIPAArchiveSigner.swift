import Foundation
import CryptoKit
import ZIPFoundation

/// Experimental disk-backed IPA archive signing, never automatically installed.
/// Resources and ARM64 Mach-O slices are streamed with bounded terminal slot growth.
/// Original archive stays read-only. Apple trust and install remain unverified.
enum NativeIPAArchiveSigner {
    struct Receipt: Sendable { let componentCount:Int; let output:URL; let order:[String] }
    private static let expandedLimit:UInt64=8*1024*1024*1024
    static func build(ipa:URL,profiles:[LocalProfileMetadata],identity:LocalSigningIdentity,to destination:URL,personalPlan:PersonalProvisionPlan? = nil) throws -> Receipt {
        try Task.checkCancellation()
        let fm=FileManager.default
        guard ipa.isFileURL,destination.isFileURL,ipa.pathExtension.lowercased()=="ipa",destination.lastPathComponent.hasSuffix(".experimental.ipa"),
              ipa.standardizedFileURL != destination.standardizedFileURL,!fm.fileExists(atPath:destination.path) else {throw ArchiveGuardError.suspicious}
        let scoped=ipa.startAccessingSecurityScopedResource();defer{if scoped{ipa.stopAccessingSecurityScopedResource()}}
        let inspection=try ArchiveWorkbench.inspect(ipa)
        let expanded=inspection.entries.reduce(UInt64(0),{$0+$1.size})
        guard let main=inspection.bundleID,expanded<=expandedLimit else {throw ArchiveGuardError.suspicious}
        let sourceIDs=[main]+inspection.extensionIDs
        guard !NativeLocalPreset.requiresServer(sourceIDs) else {throw NativeSignatureFormat.Failure.unsupported}
        // For the reviewed GestaltX release, freeze and hash the exact bytes
        // that the archive reader will consume. Never hash one file and sign another.
        var frozen:URL?
        defer {if let frozen {try? fm.removeItem(at:frozen)}}
        var releaseDigest=""
        if main==NativeLocalPreset.gestaltSource {
            let attrs=try ipa.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            guard attrs.isRegularFile==true,attrs.isSymbolicLink==false,attrs.fileSize==6_774_794 else {throw NativeSignatureFormat.Failure.unsupported}
            let reader=try FileHandle(forReadingFrom:ipa);defer{try? reader.close()}
            let bytes=try reader.read(upToCount:6_774_795) ?? Data()
            guard bytes.count==6_774_794 else {throw NativeSignatureFormat.Failure.unsupported}
            releaseDigest=SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined()
            guard releaseDigest==NativeLocalPreset.gestaltReleaseDigest else {throw NativeSignatureFormat.Failure.unsupported}
            let url=destination.deletingLastPathComponent().appendingPathComponent("local-release-"+UUID().uuidString+".ipa")
            frozen=url;try bytes.write(to:url,options:[.atomic,.completeFileProtection])
        }
        let mapping:[String:String], ids:[String]
        if let personalPlan {
            guard try PersonalProvisionPlan.make(ids:sourceIDs,team:personalPlan.team,remap:personalPlan.remap) == personalPlan else {throw NativeSignatureFormat.Failure.unsupported}
            mapping=personalPlan.mapping;ids=personalPlan.targetIDs
        } else {
            mapping=try NativeLocalPreset.mapping(ids:sourceIDs,digest:releaseDigest);ids=NativeLocalPreset.targetIDs(sourceIDs)
        }
        let plan=LocalProfilePlan.evaluate(ids:ids,profiles:profiles)
        guard plan.completeMetadata,plan.commonCertificateHashes.contains(identity.certificateSHA256),let team=profiles.first(where:{$0.appID==$0.team+"."+ids[0] && $0.expires>Date() && ($0.allDevices || !$0.devices.isEmpty)})?.team else {throw LocalSigningIdentity.Failure.notAuthorized}
        if let personalPlan { guard personalPlan.team==team, profiles.allSatisfy({$0.development && !$0.allDevices}) else {throw LocalSigningIdentity.Failure.notAuthorized} }
        let grants=try ids.map { id -> NativeArchiveSigningGraph.Grant in
            guard let p=profiles.first(where:{$0.appID==team+"."+id && $0.team==team && $0.expires>Date() && ($0.allDevices || !$0.devices.isEmpty)}) else {throw LocalSigningIdentity.Failure.notAuthorized}
            return .init(id:id,team:team,cms:p.rawCMS,claims:p.entitlementGrants)
        }
        let parent=destination.deletingLastPathComponent(), reserve:UInt64=512*1024*1024
        if let free=(try? fm.attributesOfFileSystem(forPath:parent.path)[.systemFreeSize]) as? NSNumber {
            guard free.uint64Value>=2*expanded+reserve else {throw NativeSignatureFormat.Failure.capacity}
        }
        let store=try NativeSigningDiskStore(parent:parent,capacity:expandedLimit+reserve)
        let archive=try Archive(url:frozen ?? ipa,accessMode:.read)
        for entry in archive {
            try Task.checkCancellation()
            guard entry.type != .symlink else {throw ArchiveGuardError.suspicious}
            guard entry.type == .file else {continue}
            let a=entry.fileAttributes, mode=(a[.posixPermissions] as? NSNumber)?.uint16Value ?? 0o644
            try store.insert(entry.path,size:entry.uncompressedSize,mode:mode,date:a[.modificationDate] as? Date ?? Date()) {file in
                var total:UInt64=0
                let crc=try archive.extract(entry) {chunk in
                    try Task.checkCancellation()
                    guard UInt64(chunk.count)<=entry.uncompressedSize-total else {throw ArchiveGuardError.suspicious}
                    try file.write(contentsOf:chunk);total+=UInt64(chunk.count)
                }
                guard crc==entry.checksum else {throw ArchiveGuardError.malformed}
                return total
            }
        }
        let originalParts=try NativeArchiveSigningGraph.components(paths:store.paths,read:store.read,prefix:store.prefix)
        var oldIDs=[String:String]()
        let parts=try originalParts.map { part -> NativeArchiveSigningGraph.Component in
            guard part.requiresProfile, let target=mapping[part.id] else {return part}
            let path=part.root+"/Info.plist"
            let info=try store.read(path,limit:4*1024*1024)
            if let personalPlan { try store.replace(path,personalPlan.rewriteInfo(info,original:part.id,extensionBundle:part.kind == .extensionBundle)) }
            else { try store.replace(path,NativeLocalPreset.rewriteInfo(info,original:part.id,target:target,extensionBundle:part.kind == .extensionBundle)) }
            oldIDs[target]=part.id
            return .init(root:part.root,executable:part.executable,id:target,kind:part.kind)
        }
        guard oldIDs.count==mapping.count else {throw NativeSignatureFormat.Failure.unsupported}
        let signed=try NativeArchiveSigningGraph.execute(parts:parts,paths:store.paths,grants:grants,team:team,remappedIDs:oldIDs, personalTeam:personalPlan != nil,
            read:store.read,write:store.replace,remove:store.remove,resourceDigest:{ path in
                var h1=Insecure.SHA1(),h2=SHA256()
                try store.chunks(path){data in h1.update(data:data);h2.update(data:data)}
                return (Data(h1.finalize()),Data(h2.finalize()))
            },sha256:{Data(SHA256.hash(data:$0))},cms:{try Task.checkCancellation(); return try identity.detachedCMS(for:$0)},diskBinary:{path in
                guard let item=store.items[path],item.size<=UInt64(Int.max) else {return nil}
                return (item.url,Int(item.size))
            },diskUpdated:store.refreshSize)
        let executables=Set(parts.map(\.executable))
        let staging=parent.appendingPathComponent(UUID().uuidString+".tmp")
        defer{try? fm.removeItem(at:staging)}
        do {
            let target=try Archive(url:staging,accessMode:.create)
            for path in store.paths.sorted() {
                try Task.checkCancellation()
                guard let item=store.items[path] else {throw ArchiveGuardError.malformed}
                let permissions:UInt16=executables.contains(path) ? (item.mode | 0o111) : item.mode
                let input=try FileHandle(forReadingFrom:item.url);defer{try? input.close()}
                try target.addEntry(with:path,type:.file,uncompressedSize:Int64(item.size),modificationDate:item.date,permissions:permissions,compressionMethod:.deflate){pos,size in
                    try Task.checkCancellation()
                    guard pos>=0,size>=0,UInt64(pos)<=item.size,UInt64(size)<=item.size-UInt64(pos) else {throw ArchiveGuardError.malformed}
                    try input.seek(toOffset:UInt64(pos))
                    let chunk=try input.read(upToCount:size) ?? Data()
                    guard chunk.count==size else {throw ArchiveGuardError.malformed};return chunk
                }
            }
        }
        try Task.checkCancellation()
        try fm.moveItem(at:staging,to:destination)
        return Receipt(componentCount:signed.order.count,output:destination,order:signed.order)
    }
}
