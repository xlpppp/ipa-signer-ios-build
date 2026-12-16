import Foundation

/// Bounded, experimental all-component signing transaction. Works on a private
/// copy of file bytes, never on the original archive. Profile CMS trust is not
/// established here. No installation or automatic publication is authorized.
enum NativeArchiveSigningGraph {
    typealias Failure = NativeSignatureFormat.Failure
    struct Grant {
        let id:String; let team:String; let cms:Data; let claims:[String:Any]
    }
    struct Component {
        enum Kind { case app, extensionBundle, framework, library }
        let root:String; let executable:String; let id:String; let kind:Kind
        var isBundle:Bool { kind != .library }
        var requiresProfile:Bool { kind == .app || kind == .extensionBundle }
    }
    struct Result { let files:[String:Data]; let order:[String]; let cdhashes:[String:Data] }
    static func components(_ files:[String:Data]) throws -> [Component] {
        try components(paths:Set(files.keys), read:{ path,limit in
            guard let data=files[path],data.count<=limit else {throw Failure.capacity};return data
        }, prefix:{ path in guard let data=files[path] else {throw Failure.malformed};return Data(data.prefix(4)) })
    }
    /// Discovery reads only bounded bundle metadata and a four-byte magic prefix.
    static func components(paths:Set<String>,read:(String,Int)throws->Data,prefix:(String)throws->Data) throws -> [Component] {
        guard paths.count<=20000, paths.allSatisfy(NativeResourceSeal.safePath),
              Set(paths.map{$0.precomposedStringWithCanonicalMapping.lowercased()}).count==paths.count else { throw Failure.malformed }
        for path in paths {
            let pieces=path.split(separator:"/")
            for i in 1..<pieces.count where paths.contains(pieces.prefix(i).joined(separator:"/")) { throw Failure.malformed }
        }
        let mains=paths.filter { p in let a=p.split(separator:"/");return a.count==3 && a[0]=="Payload" && a[1].hasSuffix(".app") && a[2]=="Info.plist" }
        guard mains.count==1 else { throw Failure.malformed }
        let main=String(mains.first!.dropLast("/Info.plist".count))
        var roots=Set<String>([main]); var libraries=Set<String>()
        for path in paths where path.hasPrefix("Payload/") {
            guard path.hasPrefix(main+"/") else { throw Failure.unsupported }
            let parts=path.split(separator:"/").map(String.init)
            for i in 2..<parts.count {
                if parts[i].hasSuffix(".app") || parts[i].hasSuffix(".xpc") { throw Failure.unsupported }
                if parts[i].hasSuffix(".appex") || parts[i].hasSuffix(".framework") { roots.insert(parts[...i].joined(separator:"/")) }
            }
            if path.hasSuffix(".dylib") { libraries.insert(path) }
        }
        var result=[Component]()
        for root in roots {
            let info=try read(root+"/Info.plist",4*1024*1024)
            guard
                  let plist=try PropertyListSerialization.propertyList(from:info,format:nil) as? [String:Any],
                  let id=plist["CFBundleIdentifier"] as? String, !id.isEmpty, id.utf8.count<=255,
                  let exe=plist["CFBundleExecutable"] as? String, NativeResourceSeal.safePath(exe), !exe.contains("/"), paths.contains(root+"/"+exe) else { throw Failure.malformed }
            let kind:Component.Kind = root==main ? .app : (root.hasSuffix(".appex") ? .extensionBundle : .framework)
            if kind == .extensionBundle {
                guard root.hasPrefix(main+"/PlugIns/") || root.hasPrefix(main+"/Extensions/"),
                      let e=plist["NSExtension"] as? [String:Any], let point=e["NSExtensionPointIdentifier"] as? String,
                      !point.hasPrefix("com.apple.networkextension"), !point.hasPrefix("com.apple.watchkit") else { throw Failure.unsupported }
            }
            result.append(Component(root:root,executable:root+"/"+exe,id:id,kind:kind))
        }
        let executables=Set(result.map(\.executable))
        for lib in libraries.subtracting(executables) {
            let name=String(lib.split(separator:"/").last!)
            result.append(Component(root:lib,executable:lib,id:name,kind:.library))
        }
        let all=Set(result.map(\.executable))
        guard all.count==result.count else { throw Failure.malformed }
        // Never leave unclassified Mach-O code inside the new Payload.
        let magic:Set<Data>=[Data([0xcf,0xfa,0xed,0xfe]),Data([0xce,0xfa,0xed,0xfe]),Data([0xfe,0xed,0xfa,0xcf]),Data([0xfe,0xed,0xfa,0xce]),Data([0xca,0xfe,0xba,0xbe]),Data([0xca,0xfe,0xba,0xbf]),Data([0xbe,0xba,0xfe,0xca]),Data([0xbf,0xba,0xfe,0xca])]
        for p in paths where p.hasPrefix(main+"/") && !all.contains(p) {
            if magic.contains(try prefix(p)) {throw Failure.unsupported}
        }
        let ids=result.filter(\.requiresProfile).map(\.id)
        guard Set(ids).count==ids.count, result.count<=256 else { throw Failure.malformed }
        return result.sorted { a,b in
            let x=a.root.split(separator:"/").count,y=b.root.split(separator:"/").count
            return x==y ? a.root<b.root : x>y
        }
    }
    static func execute(files source:[String:Data], grants:[Grant], team:String,
                        sha1:NativeSignatureFormat.Digest, sha256:NativeSignatureFormat.Digest,
                        cms:(Data)throws->Data) throws -> Result {
        var files=source
        let cap=384*1024*1024
        var total=0
        for value in files.values {guard value.count<=cap-total else {throw Failure.capacity};total+=value.count}
        let parts=try components(files)
        let result=try execute(parts:parts,paths:Set(files.keys),grants:grants,team:team,
            read:{ path,limit in guard let d=files[path],d.count<=limit else {throw Failure.capacity};return d },
            write:{ path,data in let old=files[path]?.count ?? 0;guard data.count<=cap-total+old else {throw Failure.capacity};total+=data.count-old;files[path]=data },
            remove:{ path in total-=files.removeValue(forKey:path)?.count ?? 0 },
            resourceDigest:{ path in guard let d=files[path] else {throw Failure.malformed};return (try sha1(d),try sha256(d)) },sha256:sha256,cms:cms)
        return Result(files:files,order:result.order,cdhashes:result.cdhashes)
    }
    struct Receipt { let order:[String]; let cdhashes:[String:Data] }
    /// Single component working set. The caller owns the private staging store.
    static func execute(parts:[Component],paths initial:Set<String>,grants:[Grant],team:String,remappedIDs:[String:String] = [:], personalTeam:Bool = false,
                        read:(String,Int)throws->Data,write:(String,Data)throws->Void,
                        remove:(String)throws->Void,resourceDigest:(String)throws->(Data,Data),
                        sha256:NativeSignatureFormat.Digest,cms:(Data)throws->Data,
                        diskBinary:((String)->(url:URL,size:Int)?)? = nil,
                        diskUpdated:((String)throws->Void)? = nil) throws -> Receipt {
        let ids=parts.filter(\.requiresProfile).map(\.id)
        guard grants.count==ids.count, Set(grants.map(\.id))==Set(ids), grants.allSatisfy({$0.team==team && !$0.cms.isEmpty && $0.cms.count<=4*1024*1024}) else { throw Failure.unsupported }
        var paths=initial,done=[String:Data](),order=[String]()
        func replace(_ path:String,_ data:Data) throws {try write(path,data);paths.insert(path)}
        // Remove only old signature directories of known bundles. No code or app
        // resources outside these locations are deleted or altered.
        for c in parts where c.isBundle {
            for path in Array(paths) where path.hasPrefix(c.root+"/_CodeSignature/") {try remove(path);paths.remove(path)}
        }
        for c in parts {
            let disk=diskBinary?(c.executable)
            let binary:Data?
            var claims:[String:Any]
            if let disk, disk.size>NativeComponentSignature.inMemoryMaximum {
                binary=nil;claims=try NativeComponentSignature.originalClaims(file:disk.url,size:disk.size,allowUnsigned:diskUpdated != nil)
            } else {
                let prepared=try NativeUnsignedMachO.prepareIfNeeded(read(c.executable,NativeComponentSignature.inMemoryMaximum))
                binary=prepared;claims=try NativeComponentSignature.originalClaims(prepared)
            }
            if c.requiresProfile {
                guard let g=grants.first(where:{$0.id==c.id}), g.claims["application-identifier"] as? String==team+"."+c.id,
                      g.claims["com.apple.developer.team-identifier"] as? String==team else { throw Failure.unsupported }
                if personalTeam {
                    guard let old=remappedIDs[c.id] else { throw Failure.unsupported }
                    claims=try PersonalProvisionPlan.claims(claims,old:old,new:c.id,team:team,grants:g.claims)
                } else if let old=remappedIDs[c.id] {
                    claims=try NativeLocalPreset.gestaltClaims(claims,old:old,new:c.id,team:team)
                }
                claims["application-identifier"]=team+"."+c.id;claims["com.apple.developer.team-identifier"]=team
                // This is our own reviewed two-target app's source entitlement.
                // Generic third-party unsigned binaries get no inferred capabilities.
                if ["com.deerma.ipasigner.mobile","com.deerma.ipasigner.mobile.shareimport"].contains(c.id) {
                    claims["com.apple.security.application-groups"]=["group.com.deerma.ipasigner.mobile"]
                }
                claims=try NativeEntitlementSeal.authorized(claims,by:g.claims)
                try replace(c.root+"/embedded.mobileprovision",g.cms)
            } else {
                guard claims.isEmpty else { throw Failure.unsupported }
                if c.isBundle, paths.contains(c.root+"/embedded.mobileprovision") { throw Failure.unsupported }
            }
            var info=Data(), resources=Data()
            if c.isBundle {
                info=try read(c.root+"/Info.plist",4*1024*1024)
                let prefix=c.root+"/"
                // iOS seals nested code as final resource files (TN3126), not
                // macOS-style references to one architecture's cdhash. All
                // descendants must have completed signing before hashing.
                guard parts.filter({ $0.root.hasPrefix(prefix) }).allSatisfy({ done[$0.root] != nil }) else { throw Failure.unsupported }
                var entries=[NativeResourceSeal.Entry]()
                for path in paths.sorted() where path.hasPrefix(prefix) {
                    let relative=String(path.dropFirst(prefix.count))
                    if path==c.executable || relative=="Info.plist" || relative=="embedded.mobileprovision" || relative.hasPrefix("_CodeSignature/") {continue}
                    let digests=try resourceDigest(path)
                    entries.append(.init(path:relative,sha1:digests.0,sha256:digests.1))
                }
                resources=try NativeResourceSeal.make(entries,executable:String(c.executable.dropFirst(prefix.count)))
                try replace(c.root+"/_CodeSignature/CodeResources",resources)
            }
            let cd:Data
            if let binary {
                let signed=try NativeComponentSignature.sign(binary,identifier:c.id,team:team,info:info,resources:resources,entitlements:claims,digest:sha256,cms:cms,includeEntitlements:c.requiresProfile,includeBundleMetadata:c.isBundle)
                guard let slice=signed.slices.first else {throw Failure.malformed}
                cd=slice.codeDirectory;try replace(c.executable,signed.binary)
            } else if let disk {
                cd=try NativeComponentSignature.signInPlace(file:disk.url,size:disk.size,identifier:c.id,team:team,info:info,resources:resources,entitlements:claims,digest:sha256,cms:cms,includeEntitlements:c.requiresProfile,includeBundleMetadata:c.isBundle,allowGrowth:diskUpdated != nil)
                try diskUpdated?(c.executable)
            } else {throw Failure.malformed}
            let hash=try sha256(cd)
            guard hash.count==32 else {throw Failure.digest}
            done[c.root]=Data(hash.prefix(20));order.append(c.root)
        }
        return Receipt(order:order,cdhashes:done)
    }
}
