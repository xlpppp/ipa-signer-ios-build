import Foundation

/// Experimental component signer. All inputs refer to the same final component.
/// This creates a signed executable, not a validated app bundle or IPA.
enum NativeComponentSignature {
    typealias Failure = NativeSignatureFormat.Failure
    struct SliceResult { let codeDirectory:Data; let cms:Data; let superBlob:Data; let oldCapacity:Int; let capacity:Int }
    struct Result { let binary:Data; let slices:[SliceResult] }
    static func sign(_ bytes:Data, identifier:String, team:String, info:Data, resources:Data,
                     entitlements:[String:Any], digest:NativeSignatureFormat.Digest,
                     cms:(Data)throws->Data, includeEntitlements:Bool = true, includeBundleMetadata:Bool = true) throws -> Result {
        guard includeEntitlements || entitlements.isEmpty else { throw Failure.unsupported }
        let req=try NativeSignatureFormat.emptyRequirements()
        let ents = includeEntitlements ? try NativeEntitlementSeal.blobs(entitlements) : nil
        var special=[2:try digest(req)]
        if includeBundleMetadata { special[1]=try digest(info); special[3]=try digest(resources) }
        if let ents { special[5]=try digest(ents.xml); special[7]=try digest(ents.der) }
        var reports=[SliceResult]()
        func thin(_ original:Data) throws -> Data {
            let old=try NativeMachOSignatureSlot.locate(header:original.prefix(2*1024*1024+32),fileLength:original.count)
            var staged=original
            // Signature size can depend on the final header and ECDSA signature.
            // Recompute ALL code hashes after every growth; publish only final bytes.
            for _ in 0..<4 {
                let slot=try NativeMachOSignatureSlot.locate(header:staged.prefix(2*1024*1024+32),fileLength:staged.count)
                guard slot.offset<=Int(UInt32.max) else { throw Failure.capacity }
                let pages=try stride(from:0,to:slot.offset,by:4096).map{try digest(staged.subdata(in:$0..<min($0+4096,slot.offset)))}
                let cd=try NativeSignatureFormat.codeDirectory(identifier:identifier,team:team,codeLimit:UInt32(slot.offset),pageSize:4096,pageHashes:pages,specialHashes:special,execBase:slot.execBase,execLimit:slot.execLimit,mainExecutable:slot.mainExecutable)
                let signed=try cms(cd)
                var slots:[UInt32:Data]=[0:cd,2:req,0x10000:try NativeSignatureFormat.blob(0xfade0b01,signed)]
                if let ents { slots[5]=ents.xml; slots[7]=ents.der }
                let superBlob=try NativeSignatureFormat.superBlob(slots)
                if superBlob.count<=slot.capacity {
                    let result=try slot.replacing(in:staged,with:superBlob)
                    reports.append(SliceResult(codeDirectory:cd,cms:signed,superBlob:superBlob,oldCapacity:old.capacity,capacity:slot.capacity))
                    return result
                }
                staged=try NativeMachOResize.reserve(staged,minimum:superBlob.count)
            }
            throw Failure.capacity
        }
        let fat=bytes.prefix(4)==NativeSignatureFormat.be32(0xcafebabe) || bytes.prefix(4)==NativeSignatureFormat.be32(0xcafebabf)
        let result=try fat ? NativeFatMachO.map(bytes,transform:thin) : thin(bytes)
        return Result(binary:result,slices:reports)
    }
    /// Read the original XML entitlement slot. Never interpret unbounded offsets
    /// or use an embedded slot as proof of profile authorization.
    static func originalClaims(_ bytes:Data) throws -> [String:Any] {
        func thin(_ data:Data) throws -> [String:Any] {
            let slot=try NativeMachOSignatureSlot.locate(header:data.prefix(2*1024*1024+32),fileLength:data.count)
            return try claims(in: data.subdata(in:slot.offset..<data.count))
        }
        if bytes.prefix(4)==NativeSignatureFormat.be32(0xcafebabe) || bytes.prefix(4)==NativeSignatureFormat.be32(0xcafebabf) {
            let maps=try NativeFatMachO.unpack(bytes).slices.map{try thin($0.bytes)}
            guard let first=maps.first else {throw Failure.malformed};let der=try NativeEntitlementSeal.encode(first)
            for m in maps.dropFirst() {guard try NativeEntitlementSeal.encode(m)==der else {throw Failure.unsupported}}
            return first
        }
        return try thin(bytes)
    }
    private static func claims(in signature:Data) throws -> [String:Any] {
            let b=[UInt8](signature)
            func u(_ p:Int)->Int { b[p..<p+4].reduce(0){($0<<8)|Int($1)} }
            guard b.count>=12,u(0)==0xfade0cc0,u(4)>=12,u(4)<=b.count,u(8)<=128,12+u(8)*8<=u(4) else { throw Failure.malformed }
            let length=u(4), count=u(8);guard b[length...].allSatisfy({$0==0}) else {throw Failure.unsupported};var keys=Set<Int>(),ranges=[Range<Int>](), xml:Data?
            for i in 0..<count {
                let key=u(12+i*8),off=u(16+i*8)
                guard keys.insert(key).inserted,off>=12+count*8,off<=length-8,u(off+4)>=8,u(off+4)<=length-off else { throw Failure.malformed }
                let r=off..<off+u(off+4);guard !ranges.contains(where:{$0.overlaps(r)}) else { throw Failure.malformed };ranges.append(r)
                if key==5 {guard u(off)==0xfade7171,r.count<=2*1024*1024 else {throw Failure.malformed};xml=Data(b[off+8..<r.upperBound])}
            }
            guard let xml else { if keys.contains(7) {throw Failure.unsupported};return [:] }
            guard let map=try PropertyListSerialization.propertyList(from:xml,format:nil) as? [String:Any] else {throw Failure.malformed}
            return map
    }

    // Disk-backed path. A FAT container is rebuilt in private temporary files
    // only after every ARM64 slice has been signed independently.
    static let diskMaximum = 1024*1024*1024
    static let inMemoryMaximum = 128*1024*1024
    private static let chunkSize=1024*1024
    private static let headerMaximum=2*1024*1024+32
    private struct DiskSlice {
        let cpu:UInt32; let subtype:UInt32; let alignment:Int; let offset:Int; let size:Int
    }
    private static func read(_ file:FileHandle,at:Int,count:Int)throws->Data {
        guard at>=0,count>=0 else {throw Failure.malformed}
        try file.seek(toOffset:UInt64(at))
        let bytes=try file.read(upToCount:count) ?? Data()
        guard bytes.count==count else {throw Failure.malformed};return bytes
    }
    private static func diskSlot(_ file:FileHandle,base:Int,size:Int) throws -> NativeMachOSignatureSlot {
        guard size>0,size<=diskMaximum else {throw Failure.capacity}
        let header=try read(file,at:base,count:min(size,headerMaximum))
        let slot=try NativeMachOSignatureSlot.locate(header:header,fileLength:size)
        guard slot.capacity<=32*1024*1024 else {throw Failure.capacity}
        return slot
    }
    private static func diskClaims(_ file:FileHandle,base:Int,slot:NativeMachOSignatureSlot) throws -> [String:Any] {
        try claims(in:read(file,at:base+slot.offset,count:slot.capacity))
    }
    private static func zeros(_ file:FileHandle,from:Int,to:Int)throws {
        var pos=from
        while pos<to {let n=min(chunkSize,to-pos);guard try read(file,at:pos,count:n).allSatisfy({$0==0}) else {throw Failure.unsupported};pos+=n}
    }
    private static func copy(_ file:FileHandle,from:Int,count:Int,to target:FileHandle)throws {
        var pos=0
        while pos<count {let n=min(chunkSize,count-pos);try target.write(contentsOf:read(file,at:from+pos,count:n));pos+=n}
    }
    private static func diskSlices(_ file:FileHandle,size:Int,allowUnsigned:Bool=false)throws->(wide:Bool,slices:[DiskSlice])? {
        guard size>=32,size<=diskMaximum else {throw Failure.capacity}
        let b=[UInt8](try read(file,at:0,count:min(size,4096)))
        func u32(_ p:Int)->UInt32 {b[p..<p+4].reduce(0){($0<<8)|UInt32($1)}}
        func u64(_ p:Int)->UInt64 {UInt64(u32(p))<<32|UInt64(u32(p+4))}
        guard [0xcafebabe,0xcafebabf].contains(u32(0)) else {return nil}
        let wide=u32(0)==0xcafebabf,count=Int(u32(4)),stride=wide ? 32:20,head=8+count*stride
        guard (1...16).contains(count),head<=b.count else {throw Failure.malformed}
        var result=[DiskSlice](),subtypes=Set<UInt32>()
        for i in 0..<count {
            let p=8+i*stride,cpu=u32(p),sub=u32(p+4),off=wide ? u64(p+8):UInt64(u32(p+8)),length=wide ? u64(p+16):UInt64(u32(p+12)),align=Int(u32(p+(wide ? 24:16)))
            guard cpu==0x0100000c,subtypes.insert(sub).inserted,(0...16).contains(align),off>=UInt64(head),off<=UInt64(size),off % UInt64(1<<align)==0,length>=32,length<=UInt64(size)-off,(!wide || u32(p+28)==0) else {throw Failure.unsupported}
            let h=try read(file,at:Int(off),count:12)
            guard h.prefix(4)==Data([0xcf,0xfa,0xed,0xfe]),h.subdata(in:4..<8)==Data(NativeSignatureFormat.be32(cpu).reversed()),h.subdata(in:8..<12)==Data(NativeSignatureFormat.be32(sub).reversed()) else {throw Failure.malformed}
            _=try diskOriginalClaims(file,base:Int(off),size:Int(length),allowUnsigned:allowUnsigned)
            result.append(.init(cpu:cpu,subtype:sub,alignment:align,offset:Int(off),size:Int(length)))
        }
        var end=head
        for slice in result.sorted(by:{$0.offset<$1.offset}) {guard slice.offset>=end else {throw Failure.malformed};try zeros(file,from:end,to:slice.offset);end=slice.offset+slice.size}
        try zeros(file,from:end,to:size)
        return (wide,result)
    }
    /// A malformed or encrypted signed binary must never fall back to unsigned.
    /// The unsigned planner refuses any LC_CODE_SIGNATURE, including malformed ones.
    private static func diskUnsignedPlan(_ file:FileHandle,base:Int,size:Int)throws->NativeUnsignedMachO.Plan {
        guard size>=32,size<=diskMaximum else {throw Failure.capacity}
        let header=try read(file,at:base,count:min(size,headerMaximum))
        let plan=try NativeUnsignedMachO.preparationPlan(header:header,fileLength:size)
        guard plan.capacity<=diskMaximum-size else {throw Failure.capacity}
        return plan
    }
    private static func diskOriginalClaims(_ file:FileHandle,base:Int,size:Int,allowUnsigned:Bool)throws->[String:Any] {
        if let slot=try? diskSlot(file,base:base,size:size) {
            return try diskClaims(file,base:base,slot:slot)
        }
        guard allowUnsigned else {throw Failure.unsupported}
        _=try diskUnsignedPlan(file,base:base,size:size)
        return [:]
    }
    static func originalClaims(file url:URL,size:Int,allowUnsigned:Bool=false) throws -> [String:Any] {
        let file=try FileHandle(forReadingFrom:url);defer{try? file.close()}
        guard try file.seekToEnd()==UInt64(size) else {throw Failure.malformed}
        if let fat=try diskSlices(file,size:size,allowUnsigned:allowUnsigned) {
            var first:[String:Any]?,canonical:Data?
            for s in fat.slices {
                let map=try diskOriginalClaims(file,base:s.offset,size:s.size,allowUnsigned:allowUnsigned)
                let encoded=try NativeEntitlementSeal.encode(map)
                if let canonical {guard canonical==encoded else {throw Failure.unsupported}} else {first=map;canonical=encoded}
            }
            guard let first else {throw Failure.malformed};return first
        }
        return try diskOriginalClaims(file,base:0,size:size,allowUnsigned:allowUnsigned)
    }
    static func signInPlace(file url:URL,size:Int,identifier:String,team:String,info:Data,resources:Data,
                            entitlements:[String:Any],digest:NativeSignatureFormat.Digest,cms:(Data)throws->Data,
                            includeEntitlements:Bool,includeBundleMetadata:Bool,allowGrowth:Bool=false) throws -> Data {
        guard includeEntitlements || entitlements.isEmpty else {throw Failure.unsupported}
        // Validate original claims across all slices before changing any bytes.
        _=try originalClaims(file:url,size:size,allowUnsigned:allowGrowth)
        let req=try NativeSignatureFormat.emptyRequirements()
        let ents=includeEntitlements ? try NativeEntitlementSeal.blobs(entitlements) : nil
        var special=[2:try digest(req)]
        if includeBundleMetadata {special[1]=try digest(info);special[3]=try digest(resources)}
        if let ents {special[5]=try digest(ents.xml);special[7]=try digest(ents.der)}
        func thin(_ file:FileHandle,size:Int)throws->(cd:Data,size:Int) {
            var current=size
            if (try? diskSlot(file,base:0,size:current)) == nil {
                guard allowGrowth else {throw Failure.unsupported}
                let plan=try diskUnsignedPlan(file,base:0,size:current)
                try file.seek(toOffset:0);try file.write(contentsOf:plan.header)
                try file.seek(toOffset:UInt64(size));try file.write(contentsOf:NativeUnsignedMachO.emptySignature(capacity:plan.capacity))
                current += plan.capacity
            }
            for _ in 0..<4 {
                let slot=try diskSlot(file,base:0,size:current)
                var pages=[Data]();pages.reserveCapacity((slot.offset+4095)/4096)
                var pos=0
                while pos<slot.offset {
                    let amount=min(slot.offset-pos,chunkSize),block=try read(file,at:pos,count:amount)
                    for i in stride(from:0,to:amount,by:4096) {pages.append(try digest(block.subdata(in:i..<min(i+4096,amount))))}
                    pos+=amount
                }
                let cd=try NativeSignatureFormat.codeDirectory(identifier:identifier,team:team,codeLimit:UInt32(slot.offset),pageSize:4096,pageHashes:pages,specialHashes:special,execBase:slot.execBase,execLimit:slot.execLimit,mainExecutable:slot.mainExecutable)
                var slots:[UInt32:Data]=[0:cd,2:req,0x10000:try NativeSignatureFormat.blob(0xfade0b01,cms(cd))]
                if let ents {slots[5]=ents.xml;slots[7]=ents.der}
                let signature=try NativeSignatureFormat.superBlob(slots)
                if signature.count<=slot.capacity {
                    try file.seek(toOffset:UInt64(slot.offset));try file.write(contentsOf:signature)
                    var padding=slot.capacity-signature.count
                    while padding>0 {let n=min(padding,chunkSize);try file.write(contentsOf:Data(repeating:0,count:n));padding-=n}
                    try file.synchronize();return (cd,current)
                }
                guard allowGrowth else {throw Failure.capacity}
                let header=try read(file,at:0,count:min(slot.offset,headerMaximum))
                let plan=try NativeMachOResize.growthPlan(header:header,size:current,minimum:signature.count)
                guard plan.capacity>slot.capacity,slot.offset+plan.capacity<=diskMaximum else {throw Failure.capacity}
                // Only private staging files are modified. All code pages are
                // hashed anew after the changed LINKEDIT/header values.
                current=slot.offset+plan.capacity
                try file.truncate(atOffset:UInt64(current));try file.seek(toOffset:0);try file.write(contentsOf:plan.header)
            }
            throw Failure.capacity
        }
        let file=try FileHandle(forUpdating:url);defer{try? file.close()}
        guard try file.seekToEnd()==UInt64(size) else {throw Failure.malformed}
        guard let fat=try diskSlices(file,size:size,allowUnsigned:allowGrowth) else {return try thin(file,size:size).cd}
        // A private directory lives beside the archive store, never in the IPA.
        let fm=FileManager.default,root=url.deletingLastPathComponent().appendingPathComponent("fat-sign-"+UUID().uuidString,isDirectory:true)
        try fm.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700]);defer{try? fm.removeItem(at:root)}
        let out=root.appendingPathComponent("repacked")
        guard fm.createFile(atPath:out.path,contents:nil,attributes:[.posixPermissions:0o600]) else {throw Failure.malformed}
        let target=try FileHandle(forUpdating:out);defer{try? target.close()}
        var head=NativeSignatureFormat.be32(fat.wide ? 0xcafebabf:0xcafebabe)+NativeSignatureFormat.be32(UInt32(fat.slices.count))
        var pos=8+fat.slices.count*(fat.wide ? 32:20),first:Data?
        for s in fat.slices {
            let slice=root.appendingPathComponent(UUID().uuidString)
            guard fm.createFile(atPath:slice.path,contents:nil,attributes:[.posixPermissions:0o600]) else {throw Failure.malformed}
            do {
                let scratch=try FileHandle(forUpdating:slice);defer{try? scratch.close()}
                try copy(file,from:s.offset,count:s.size,to:scratch)
                let signed=try thin(scratch,size:s.size)
                if first==nil {first=signed.cd}
                let alignment=1<<s.alignment,offset=pos+(alignment-pos%alignment)%alignment
                guard offset<=diskMaximum,signed.size<=diskMaximum-offset else {throw Failure.capacity}
                head += NativeSignatureFormat.be32(s.cpu)+NativeSignatureFormat.be32(s.subtype)
                if fat.wide {head += NativeSignatureFormat.be64(UInt64(offset))+NativeSignatureFormat.be64(UInt64(signed.size))}
                else {head += NativeSignatureFormat.be32(UInt32(offset))+NativeSignatureFormat.be32(UInt32(signed.size))}
                head += NativeSignatureFormat.be32(UInt32(s.alignment));if fat.wide {head += NativeSignatureFormat.be32(0)}
                try target.seek(toOffset:UInt64(offset));try copy(scratch,from:0,count:signed.size,to:target);pos=offset+signed.size
            }
            try fm.removeItem(at:slice)
        }
        guard let first else {throw Failure.malformed}
        try target.seek(toOffset:0);try target.write(contentsOf:head);try target.synchronize()
        guard try target.seekToEnd()==UInt64(pos),try diskSlices(target,size:pos) != nil else {throw Failure.malformed}
        // Publish into the PRIVATE disk store only after all slices succeed.
        // A failed write aborts the entire IPA transaction; no output is exposed.
        try file.seek(toOffset:0);try copy(target,from:0,count:pos,to:file);try file.truncate(atOffset:UInt64(pos));try file.synchronize()
        return first
    }

}
