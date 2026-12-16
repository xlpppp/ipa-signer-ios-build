import Foundation

/// Expand an existing terminal signature allocation without moving any
/// pre-signature file content. Recompute hashes AFTER changing load commands.
/// Only thin little-endian ARM64, unencrypted, existing signature supported.
enum NativeMachOResize {
    typealias Failure = NativeSignatureFormat.Failure
    static func reserve(_ bytes:Data, minimum:Int) throws -> Data {
        let slot = try NativeMachOSignatureSlot.locate(header:bytes.prefix(2*1024*1024+32),fileLength:bytes.count)
        guard minimum > 0, minimum <= 32*1024*1024, bytes.subdata(in:slot.offset..<(slot.offset+4)) == NativeSignatureFormat.be32(0xfade0cc0) else { throw Failure.unsupported }
        let oldLength = Int(bytes.subdata(in:(slot.offset+4)..<(slot.offset+8)).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) })
        guard oldLength >= 12, oldLength <= slot.capacity, bytes[(slot.offset+oldLength)..<bytes.count].allSatisfy({$0==0}) else { throw Failure.unsupported }
        let plan=try growthPlan(header:Data(bytes.prefix(2*1024*1024+32)),size:bytes.count,minimum:minimum)
        if plan.capacity==slot.capacity {return bytes}
        var result=bytes
        result.replaceSubrange(0..<plan.header.count,with:plan.header)
        result.append(Data(repeating:0,count:plan.capacity-slot.capacity))
        return result
    }
    /// Caller must first validate the old signature and zero padding. Only header
    /// fields of known terminal LINKEDIT and LC_CODE_SIGNATURE are modified.
    static func growthPlan(header:Data,size:Int,minimum:Int)throws->(header:Data,capacity:Int) {
        let slot=try NativeMachOSignatureSlot.locate(header:header,fileLength:size)
        guard minimum>0,minimum<=32*1024*1024 else {throw Failure.capacity}
        if minimum <= slot.capacity { return (header, slot.capacity) }
        let capacity = (minimum + 16383) & ~16383
        guard slot.offset <= Int(UInt32.max)-capacity else { throw Failure.capacity }
        let h=[UInt8](header)
        func u32(_ p:Int)->UInt32 { (0..<4).reduce(UInt32(0)){$0 | UInt32(h[p+$1]) << ($1*8)} }
        func u64(_ p:Int)->UInt64 { UInt64(u32(p)) | UInt64(u32(p+4)) << 32 }
        func le32(_ n:UInt32)->Data { Data(NativeSignatureFormat.be32(n).reversed()) }
        func le64(_ n:UInt64)->Data { Data(NativeSignatureFormat.be64(n).reversed()) }
        let n=Int(u32(16)); var p=32, sig:Int?, link:Int?
        var otherVM=[(UInt64,UInt64)]()
        func range(_ off:UInt64,_ size:UInt64) throws {
            if size == 0 { return }
            guard off <= UInt64(slot.offset), size <= UInt64(slot.offset)-off else { throw Failure.unsupported }
        }
        for _ in 0..<n {
            let cmd=u32(p), len=Int(u32(p+4))
            switch cmd {
            case 0x1d: sig=p
            case 0x19:
                let name=String(bytes:h[(p+8)..<(p+24)].prefix(while:{$0 != 0}),encoding:.ascii)
                let start=u64(p+24), size=u64(p+32)
                guard size <= UInt64.max-start else { throw Failure.malformed }
                let sections=Int(u32(p+64))
                guard sections <= (len-72)/80, len==72+sections*80 else {throw Failure.malformed}
                if name == "__LINKEDIT" { guard sections==0 else { throw Failure.unsupported }; link=p }
                else {
                    try range(u64(p+40),u64(p+48)); if size>0 { otherVM.append((start,start+size)) }
                    for i in 0..<sections {
                        let q=p+72+i*80,kind=u32(q+64)&0xff
                        if ![UInt32(1),0xc,0x12].contains(kind) {try range(UInt64(u32(q+48)),u64(q+40))}
                        try range(UInt64(u32(q+56)),UInt64(u32(q+60))*8)
                    }
                }
            case 0x2: // LC_SYMTAB: nlist_64 and strings
                guard len==24 else { throw Failure.malformed }
                try range(UInt64(u32(p+8)),UInt64(u32(p+12))*16);try range(UInt64(u32(p+16)),UInt64(u32(p+20)))
            case 0xb: // LC_DYSYMTAB tables, 64-bit module table
                guard len==80 else { throw Failure.malformed }
                for (idx,width) in [(32,8),(40,56),(48,4),(56,4),(64,8),(72,8)] { try range(UInt64(u32(p+idx)),UInt64(u32(p+idx+4))*UInt64(width)) }
            case 0x22,0x80000022: // LC_DYLD_INFO(_ONLY)
                guard len==48 else { throw Failure.malformed }
                for idx in stride(from:8,to:48,by:8) { try range(UInt64(u32(p+idx)),UInt64(u32(p+idx+4))) }
            case 0x1e,0x26,0x29,0x2b,0x2e,0x80000033,0x80000034,0x36,0x37,0x38:
                guard len==16 else { throw Failure.malformed };try range(UInt64(u32(p+8)),UInt64(u32(p+12)))
            case 0x16: // LC_TWOLEVEL_HINTS
                guard len==16 else { throw Failure.malformed };try range(UInt64(u32(p+8)),UInt64(u32(p+12))*4)
            case 0xc,0xd,0xe,0xf,0x18,0x80000018,0x1b,0x8000001c,0x8000001f,0x20,0x21,0x24,0x25,0x27,0x80000028,0x2a,0x2c,0x2d,0x2f,0x30,0x32,0x80000023: break
            default: throw Failure.unsupported
            }
            p+=len
        }
        guard let sig, let link else { throw Failure.unsupported }
        let fileOffset=u64(link+40), vmAddress=u64(link+24)
        let newSize=UInt64(slot.offset+capacity)-fileOffset
        let vmSize=max(u64(link+32),(newSize+16383) & ~UInt64(16383))
        guard vmSize <= UInt64.max-vmAddress, otherVM.allSatisfy({$0.1<=vmAddress || $0.0>=vmAddress+vmSize}) else { throw Failure.unsupported }
        var result=header
        result.replaceSubrange((sig+12)..<(sig+16),with:le32(UInt32(capacity)))
        result.replaceSubrange((link+32)..<(link+40),with:le64(vmSize))
        result.replaceSubrange((link+48)..<(link+56),with:le64(newSize))
        _=try NativeMachOSignatureSlot.locate(header:result,fileLength:slot.offset+capacity)
        return (result,capacity)
    }
}

/// FAT32/FAT64 big-endian ARM64 containers. Repack each slice with original
/// CPU subtype and alignment; no cross-slice signature reuse.
enum NativeFatMachO {
    typealias Failure = NativeSignatureFormat.Failure
    struct Slice { let cpu:UInt32;let subtype:UInt32;let alignment:Int;let bytes:Data }
    static func unpack(_ data:Data, requireSignature:Bool = true) throws -> (wide:Bool,slices:[Slice]) {
        let b=[UInt8](data.prefix(4096))
        func u32(_ p:Int)->UInt32 { b[p..<p+4].reduce(0){($0<<8)|UInt32($1)} }
        func u64(_ p:Int)->UInt64 { UInt64(u32(p))<<32|UInt64(u32(p+4)) }
        guard b.count>=8,[0xcafebabe,0xcafebabf].contains(u32(0)) else { throw Failure.unsupported }
        let wide=u32(0)==0xcafebabf, count=Int(u32(4)), size=wide ? 32 : 20
        guard (1...16).contains(count),8+count*size<=b.count else { throw Failure.malformed }
        var ranges=[Range<Int>](), slices=[Slice](), subtypes=Set<UInt32>()
        for i in 0..<count {
            let p=8+i*size,cpu=u32(p),sub=u32(p+4),off=wide ? u64(p+8):UInt64(u32(p+8)),length=wide ? u64(p+16):UInt64(u32(p+12)),align=Int(u32(p+(wide ? 24:16)))
            guard cpu==0x0100000c, subtypes.insert(sub).inserted, (0...16).contains(align),off>=UInt64(8+count*size), off % (1<<align)==0,off<=UInt64(data.count),length>=32,length<=UInt64(data.count)-off,(!wide || u32(p+28)==0) else { throw Failure.unsupported }
            let r=Int(off)..<Int(off+length);guard !ranges.contains(where:{$0.overlaps(r)}) else { throw Failure.malformed }; ranges.append(r)
            let slice=data.subdata(in:r)
            let le=Data(NativeSignatureFormat.be32(sub).reversed());guard slice.prefix(4)==Data([0xcf,0xfa,0xed,0xfe]),slice.subdata(in:4..<8)==Data(NativeSignatureFormat.be32(cpu).reversed()),slice.subdata(in:8..<12)==le else { throw Failure.malformed }
            if requireSignature { _=try NativeMachOSignatureSlot.locate(header:slice.prefix(2*1024*1024+32),fileLength:slice.count) }
            slices.append(Slice(cpu:cpu,subtype:sub,alignment:align,bytes:slice))
        }
        // Repacking may change only zero padding, never unowned bytes.
        var end=8+count*size
        for r in ranges.sorted(by:{$0.lowerBound<$1.lowerBound}) {
            guard data[end..<r.lowerBound].allSatisfy({$0==0}) else {throw Failure.unsupported};end=r.upperBound
        }
        guard data[end..<data.count].allSatisfy({$0==0}) else {throw Failure.unsupported}
        return (wide,slices)
    }
    static func repack(wide:Bool,slices:[Slice]) throws -> Data {
        guard (1...16).contains(slices.count) else { throw Failure.malformed }
        var head=NativeSignatureFormat.be32(wide ? 0xcafebabf:0xcafebabe)+NativeSignatureFormat.be32(UInt32(slices.count)),body=Data()
        let headerSize=8+slices.count*(wide ? 32:20)
        for s in slices {
            guard (0...16).contains(s.alignment),s.bytes.count<=256*1024*1024 else { throw Failure.capacity }
            let alignment=1<<s.alignment, pos=headerSize+body.count, padding=(alignment-pos%alignment)%alignment,offset=pos+padding
            guard offset<=Int(UInt32.max)-s.bytes.count else { throw Failure.capacity }
            head += NativeSignatureFormat.be32(s.cpu)+NativeSignatureFormat.be32(s.subtype)
            if wide { head += NativeSignatureFormat.be64(UInt64(offset))+NativeSignatureFormat.be64(UInt64(s.bytes.count)) }
            else { head += NativeSignatureFormat.be32(UInt32(offset))+NativeSignatureFormat.be32(UInt32(s.bytes.count)) }
            head += NativeSignatureFormat.be32(UInt32(s.alignment));if wide {head += NativeSignatureFormat.be32(0)}
            body += Data(repeating:0,count:padding)+s.bytes
        }
        let data=head+body;_=try unpack(data);return data
    }
    static func map(_ data:Data, transform:(Data)throws->Data) throws -> Data {
        let f=try unpack(data)
        return try repack(wide:f.wide,slices:f.slices.map{Slice(cpu:$0.cpu,subtype:$0.subtype,alignment:$0.alignment,bytes:try transform($0.bytes))})
    }
}
