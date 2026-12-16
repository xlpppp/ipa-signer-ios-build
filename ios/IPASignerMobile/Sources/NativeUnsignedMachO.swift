import Foundation

/// Introduce a signature command only when the original ARM64 header contains
/// demonstrably unused zero padding before the first file-backed section.
/// No relocation of original code, sections, or LINKEDIT tables is performed.
/// FAT containers are prepared slice-by-slice; unknown commands remain unsupported.
enum NativeUnsignedMachO {
    typealias Failure = NativeSignatureFormat.Failure
    static func prepareIfNeeded(_ data:Data) throws -> Data {
        if data.prefix(4)==NativeSignatureFormat.be32(0xcafebabe) || data.prefix(4)==NativeSignatureFormat.be32(0xcafebabf) {
            let f=try NativeFatMachO.unpack(data,requireSignature:false)
            return try NativeFatMachO.repack(wide:f.wide,slices:f.slices.map{.init(cpu:$0.cpu,subtype:$0.subtype,alignment:$0.alignment,bytes:try prepareIfNeeded($0.bytes))})
        }
        if (try? NativeMachOSignatureSlot.locate(header:data.prefix(2*1024*1024+32),fileLength:data.count)) != nil {return data}
        let plan=try preparationPlan(header:Data(data.prefix(2*1024*1024+32)),fileLength:data.count)
        var result=data
        result.replaceSubrange(0..<plan.header.count,with:plan.header)
        result += emptySignature(capacity:plan.capacity)
        return result
    }

    /// Shared planner for both memory and disk-backed unsigned inputs. Read
    /// only the header, never allocate or copy the full executable here.
    struct Plan { let header:Data; let capacity:Int }
    static func emptySignature(capacity:Int)->Data {
        NativeSignatureFormat.be32(0xfade0cc0)+NativeSignatureFormat.be32(12)+NativeSignatureFormat.be32(0)+Data(repeating:0,count:capacity-12)
    }
    static func preparationPlan(header:Data,fileLength:Int) throws -> Plan {
        let h=[UInt8](header)
        func u32(_ p:Int)->UInt32 { (0..<4).reduce(0){$0 | UInt32(h[p+$1]) << ($1*8)} }
        func u64(_ p:Int)->UInt64 { UInt64(u32(p)) | UInt64(u32(p+4))<<32 }
        func le32(_ n:UInt32)->Data {Data(NativeSignatureFormat.be32(n).reversed())}
        func le64(_ n:UInt64)->Data {Data(NativeSignatureFormat.be64(n).reversed())}
        guard h.count>=32,u32(0)==0xfeedfacf,u32(4)==0x0100000c,[2,6,8].contains(u32(12)),fileLength%16==0,fileLength<=Int(UInt32.max)-16384 else {throw Failure.unsupported}
        let n=Int(u32(16)),size=Int(u32(20)),end=32+size
        guard n<8192,size<=2*1024*1024-16,end<=h.count-16,end+16<=fileLength else {throw Failure.malformed}
        var p=32, link:Int?, firstSection:Int?, textSeen=false
        for _ in 0..<n {
            guard p<=end-8 else {throw Failure.malformed}
            let cmd=u32(p),len=Int(u32(p+4));guard len>=8,len%8==0,len<=end-p else {throw Failure.malformed}
            if cmd==0x1d {throw Failure.unsupported} // malformed existing signature is not unsigned
            if cmd==0x2c || cmd==0x21 {guard len>=20,u32(p+16)==0 else {throw Failure.unsupported}}
            func range(_ off:UInt64,_ count:UInt64) throws {
                if count==0 {return}
                guard off>=UInt64(end+16),off<=UInt64(fileLength),count<=UInt64(fileLength)-off else {throw Failure.unsupported}
            }
            switch cmd {
            case 0x2:
                guard len==24 else {throw Failure.malformed}
                try range(UInt64(u32(p+8)),UInt64(u32(p+12))*16);try range(UInt64(u32(p+16)),UInt64(u32(p+20)))
            case 0xb:
                guard len==80 else {throw Failure.malformed}
                for (i,w) in [(32,8),(40,56),(48,4),(56,4),(64,8),(72,8)] {try range(UInt64(u32(p+i)),UInt64(u32(p+i+4))*UInt64(w))}
            case 0x22,0x80000022:
                guard len==48 else {throw Failure.malformed}
                for i in stride(from:8,to:48,by:8) {try range(UInt64(u32(p+i)),UInt64(u32(p+i+4)))}
            case 0x1e,0x26,0x29,0x2b,0x2e,0x80000033,0x80000034,0x36,0x37,0x38:
                guard len==16 else {throw Failure.malformed};try range(UInt64(u32(p+8)),UInt64(u32(p+12)))
            case 0x16:
                guard len==16 else {throw Failure.malformed};try range(UInt64(u32(p+8)),UInt64(u32(p+12))*4)
            case 0x19,0xc,0xd,0xe,0xf,0x18,0x80000018,0x1b,0x8000001c,0x8000001f,0x20,0x21,0x24,0x25,0x27,0x80000028,0x2a,0x2c,0x2d,0x2f,0x30,0x32,0x80000023: break
            default: throw Failure.unsupported
            }
            if cmd==0x19 {
                guard len>=72 else {throw Failure.malformed}
                let name=String(bytes:h[(p+8)..<(p+24)].prefix(while:{$0 != 0}),encoding:.ascii)
                let off=u64(p+40),length=u64(p+48),sections=Int(u32(p+64))
                guard off<=UInt64(fileLength),length<=UInt64(fileLength)-off,sections<=(len-72)/80,len==72+80*sections else {throw Failure.malformed}
                if name=="__LINKEDIT" {guard link==nil,sections==0,off>=UInt64(end+16),off+length==UInt64(fileLength) else {throw Failure.unsupported};link=p}
                if name=="__TEXT" {guard !textSeen,off==0,u32(p+60)&4 != 0 else {throw Failure.unsupported};textSeen=true}
                else if length>0 {guard off>=UInt64(end+16) else {throw Failure.unsupported}}
                for i in 0..<sections {
                    let q=p+72+80*i, sectionSize=u64(q+40),sectionOff=UInt64(u32(q+48)),kind=u32(q+64)&0xff
                    let relocOff=UInt64(u32(q+56)), relocCount=UInt64(u32(q+60));try range(relocOff,relocCount*8)
                    if sectionSize==0 || [1,0xc,0x12].contains(kind) {continue}
                    guard sectionOff>=off,sectionOff<=off+length,sectionSize<=off+length-sectionOff,sectionOff>=UInt64(end+16) else {throw Failure.unsupported}
                    if name=="__TEXT" {firstSection=min(firstSection ?? Int(sectionOff),Int(sectionOff))}
                }
            }
            p+=len
        }
        guard p==end,let link,let firstSection,textSeen,end+16<=firstSection,h[end..<end+16].allSatisfy({$0==0}) else {throw Failure.unsupported}
        // Create a minimal synthetic empty SuperBlob and use the existing
        // resize routine to check known LINKEDIT ranges and VM overlap.
        let offset=fileLength,oldLength=u64(link+48),oldVM=u64(link+32)
        guard oldLength<=UInt64.max-16 else {throw Failure.capacity}
        var result=Data(h.prefix(end+16))
        result.replaceSubrange(16..<20,with:le32(UInt32(n+1)))
        result.replaceSubrange(20..<24,with:le32(UInt32(size+16)))
        result.replaceSubrange(end..<end+16,with:le32(0x1d)+le32(16)+le32(UInt32(offset))+le32(16))
        result.replaceSubrange((link+48)..<(link+56),with:le64(oldLength+16))
        // Keep the original VM range until reserve has validated the expansion.
        result.replaceSubrange((link+32)..<(link+40),with:le64(oldVM))
        let growth=try NativeMachOResize.growthPlan(header:result,size:fileLength+16,minimum:16384)
        return Plan(header:growth.header,capacity:growth.capacity)
    }
}
