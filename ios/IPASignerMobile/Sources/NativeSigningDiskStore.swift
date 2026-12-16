import Foundation

/// Flat private staging store: archive names are metadata, not filesystem paths.
/// Large resources can be copied or hashed in chunks without loading the IPA.
final class NativeSigningDiskStore {
    typealias Failure = NativeSignatureFormat.Failure
    struct Item { let url:URL; let size:UInt64; let mode:UInt16; let date:Date }
    let root:URL
    let capacity:UInt64
    private(set) var items:[String:Item]=[:]
    private var total:UInt64=0
    private var names=Set<String>()
    init(parent:URL,capacity:UInt64) throws {
        self.capacity=capacity
        root=parent.appendingPathComponent("ipa-signing-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
    }
    deinit { try? FileManager.default.removeItem(at:root) }
    var paths:Set<String> { Set(items.keys) }
    private func key(_ path:String)->String {path.precomposedStringWithCanonicalMapping.lowercased()}
    func insert(_ path:String,size:UInt64,mode:UInt16,date:Date,produce:(FileHandle)throws->UInt64) throws {
        guard NativeResourceSeal.safePath(path),!names.contains(key(path)),items.count<20000,size<=capacity-total else {throw Failure.capacity}
        let url=root.appendingPathComponent(UUID().uuidString)
        guard FileManager.default.createFile(atPath:url.path,contents:nil,attributes:[.posixPermissions:0o600]) else {throw Failure.malformed}
        do {
            let file=try FileHandle(forWritingTo:url)
            let written:UInt64
            do {written=try produce(file);try file.close()} catch {try? file.close();throw error}
            let actual=(try FileManager.default.attributesOfItem(atPath:url.path)[.size] as? NSNumber)?.uint64Value
            guard written==size,actual==size else {throw Failure.malformed}
            items[path]=Item(url:url,size:size,mode:mode & 0o777,date:date);total+=size;names.insert(key(path))
        } catch {try? FileManager.default.removeItem(at:url);throw error}
    }
    func read(_ path:String,limit:Int)throws->Data {
        guard let item=items[path],limit>=0,item.size<=UInt64(limit) else {throw Failure.capacity}
        let data=try Data(contentsOf:item.url,options:.mappedIfSafe)
        guard UInt64(data.count)==item.size else {throw Failure.malformed};return data
    }
    func prefix(_ path:String)throws->Data {
        guard let item=items[path] else {throw Failure.malformed}
        let file=try FileHandle(forReadingFrom:item.url);defer{try? file.close()}
        return try file.read(upToCount:4) ?? Data()
    }
    func chunks(_ path:String,consume:(Data)throws->Void)throws {
        guard let item=items[path] else {throw Failure.malformed}
        let file=try FileHandle(forReadingFrom:item.url);defer{try? file.close()}
        var n:UInt64=0
        while let bytes=try file.read(upToCount:1024*1024),!bytes.isEmpty {
            try Task.checkCancellation()
            guard UInt64(bytes.count)<=item.size-n else {throw Failure.malformed}
            n+=UInt64(bytes.count);try consume(bytes)
        }
        guard n==item.size else {throw Failure.malformed}
    }
    func replace(_ path:String,_ data:Data)throws {
        guard NativeResourceSeal.safePath(path) else {throw Failure.malformed}
        if let old=items[path] {
            guard UInt64(data.count)<=capacity-total+old.size else {throw Failure.capacity}
            try data.write(to:old.url,options:.atomic)
            total=total-old.size+UInt64(data.count)
            items[path]=Item(url:old.url,size:UInt64(data.count),mode:old.mode,date:old.date)
        } else {
            try insert(path,size:UInt64(data.count),mode:0o644,date:Date()){file in try file.write(contentsOf:data);return UInt64(data.count)}
        }
    }
    /// Reconcile sizes after successful disk signing, before hashing or ZIP output.
    func refreshSize(_ path:String)throws {
        guard let old=items[path],let actual=(try FileManager.default.attributesOfItem(atPath:old.url.path)[.size] as? NSNumber)?.uint64Value,actual<=capacity-total+old.size else {throw Failure.capacity}
        total=total-old.size+actual
        items[path]=Item(url:old.url,size:actual,mode:old.mode,date:old.date)
    }
    func remove(_ path:String)throws {
        guard let old=items[path] else {throw Failure.malformed}
        try FileManager.default.removeItem(at:old.url);items.removeValue(forKey:path);names.remove(key(path));total-=old.size
    }
}
