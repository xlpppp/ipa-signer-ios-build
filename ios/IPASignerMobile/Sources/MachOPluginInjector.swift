import Foundation

/// Adds LC_LOAD_DYLIB/LC_LOAD_WEAK_DYLIB to existing zero-filled __TEXT header
/// padding only. Never shifts any existing bytes, relocates __LINKEDIT, patches
/// entitlement blobs, signs output or modifies the source file.
struct PluginLoadRequest: Hashable {
    let path: String
    let weak: Bool
}

enum PluginInjectError: LocalizedError {
    case invalidMachO, unsupportedBinary, encryptedBinary, noHeaderSpace, duplicateLoad
    case unsafePluginName, inconsistentArchitectures, tooManyPlugins, invalidImage

    var errorDescription: String? {
        switch self {
        case .invalidMachO: return "主程序 Mach-O 结构损坏。"
        case .unsupportedBinary: return "只支持未加密的 64 位 Mach-O；不支持该架构。"
        case .encryptedBinary: return "检测到加密 Mach-O，拒绝注入。"
        case .noHeaderSpace: return "主程序加载命令区域没有足够的可验证零填充空间，无法安全注入。"
        case .duplicateLoad: return "插件加载路径与现有命令重复。"
        case .unsafePluginName: return "插件加载路径或文件名不安全。"
        case .inconsistentArchitectures: return "各架构无法执行一致的加载命令注入。"
        case .tooManyPlugins: return "一次最多注入 20 个插件。"
        case .invalidImage: return "修改后 Mach-O 结构复检失败。"
        }
    }
}

enum MachOPluginInjector {
    private struct Slice { let offset: Int; let length: Int }
    private struct Space { let commandEnd: Int; let newSize: Int; let commands: Int; let commandBytes: Int }

    private static func u32(_ a: [UInt8], _ pos: Int, big: Bool = false) throws -> UInt32 {
        guard pos >= 0, pos <= a.count, a.count - pos >= 4 else { throw PluginInjectError.invalidMachO }
        if big { return (UInt32(a[pos]) << 24) | (UInt32(a[pos + 1]) << 16)
            | (UInt32(a[pos + 2]) << 8) | UInt32(a[pos + 3]) }
        return UInt32(a[pos]) | (UInt32(a[pos + 1]) << 8)
            | (UInt32(a[pos + 2]) << 16) | (UInt32(a[pos + 3]) << 24)
    }
    private static func u64(_ a: [UInt8], _ pos: Int, big: Bool = false) throws -> UInt64 {
        let first = UInt64(try u32(a, pos, big: big))
        let second = UInt64(try u32(a, pos + 4, big: big))
        return big ? first << 32 | second : second << 32 | first
    }
    private static func put32(_ a: inout [UInt8], _ pos: Int, _ value: UInt32) {
        for i in 0..<4 { a[pos + i] = UInt8(truncatingIfNeeded: value >> UInt32(i * 8)) }
    }
    private static func slices(_ data: [UInt8]) throws -> [Slice] {
        guard data.count >= 32 else { throw PluginInjectError.invalidMachO }
        let marker = Array(data.prefix(4))
        if marker == [0xcf,0xfa,0xed,0xfe] { return [Slice(offset: 0, length: data.count)] }
        let big = marker == [0xca,0xfe,0xba,0xbe] || marker == [0xca,0xfe,0xba,0xbf]
        let little = marker == [0xbe,0xba,0xfe,0xca] || marker == [0xbf,0xba,0xfe,0xca]
        guard big || little else { throw PluginInjectError.unsupportedBinary }
        let fat64 = marker == [0xca,0xfe,0xba,0xbf] || marker == [0xbf,0xba,0xfe,0xca]
        let count = Int(try u32(data, 4, big: big))
        let stride = fat64 ? 32 : 20
        guard count > 0, count <= 32, count <= (data.count - 8) / stride else {
            throw PluginInjectError.invalidMachO
        }
        var result: [Slice] = []
        for index in 0..<count {
            let start = 8 + index * stride
            let offset = fat64 ? try u64(data, start + 8, big: big)
                : UInt64(try u32(data, start + 8, big: big))
            let size = fat64 ? try u64(data, start + 16, big: big)
                : UInt64(try u32(data, start + 12, big: big))
            guard offset >= UInt64(8 + count * stride), offset <= UInt64(data.count),
                  size >= 32, size <= UInt64(data.count) - offset else {
                throw PluginInjectError.invalidMachO
            }
            result.append(Slice(offset: Int(offset), length: Int(size)))
        }
        let sorted = result.sorted { $0.offset < $1.offset }
        for i in 1..<sorted.count {
            guard sorted[i - 1].offset + sorted[i - 1].length <= sorted[i].offset else {
                throw PluginInjectError.invalidMachO
            }
        }
        return result
    }

    static func safePluginName(_ name: String) -> Bool {
        guard name.hasSuffix(".dylib"), name.utf8.count <= 100, name.utf8.count > 6,
              !name.contains("/"), !name.contains("\\"), name != ".dylib" else { return false }
        let allowed = Set("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_.-".utf8)
        return name.utf8.allSatisfy { allowed.contains($0) } && !name.contains("..")
    }

    static func loadPath(for name: String) throws -> String {
        guard safePluginName(name) else { throw PluginInjectError.unsafePluginName }
        return "@executable_path/Frameworks/" + name
    }

    private static func command(_ load: PluginLoadRequest) throws -> [UInt8] {
        let name = load.path
        guard name.hasPrefix("@executable_path/Frameworks/"),
              try loadPath(for: String(name.dropFirst("@executable_path/Frameworks/".count))) == name else {
            throw PluginInjectError.unsafePluginName
        }
        let path = [UInt8](name.utf8)
        let total = (24 + path.count + 1 + 7) & ~7
        guard total <= 4096 else { throw PluginInjectError.unsafePluginName }
        var result = [UInt8](repeating: 0, count: total)
        put32(&result, 0, load.weak ? 0x80000018 : 0xc)
        put32(&result, 4, UInt32(total))
        put32(&result, 8, 24)
        put32(&result, 12, 0)
        put32(&result, 16, 0x10000)
        put32(&result, 20, 0x10000)
        for (i, byte) in path.enumerated() { result[24 + i] = byte }
        return result
    }

    private static func writableSpace(_ a: [UInt8], slice: Slice, bytesNeeded: Int,
                                      commandCount: Int) throws -> Space {
        let start = slice.offset
        let end = start + slice.length
        guard end <= a.count, slice.length >= 32,
              Array(a[start..<(start + 4)]) == [0xcf,0xfa,0xed,0xfe] else {
            throw PluginInjectError.unsupportedBinary
        }
        let oldCount = Int(try u32(a, start + 16))
        let oldSize = Int(try u32(a, start + 20))
        guard oldCount <= 4096 - commandCount, oldSize <= slice.length - 32,
              oldSize <= Int(UInt32.max) - bytesNeeded else { throw PluginInjectError.invalidMachO }
        var position = start + 32
        let commandEnd = position + oldSize
        var firstData: Int? = nil
        for _ in 0..<oldCount {
            guard position <= commandEnd, commandEnd - position >= 8 else {
                throw PluginInjectError.invalidMachO
            }
            let load = try u32(a, position)
            let size = Int(try u32(a, position + 4))
            guard size >= 8, size <= commandEnd - position else { throw PluginInjectError.invalidMachO }
            if load == 0x2c || load == 0x21 { // LC_ENCRYPTION_INFO[_64]
                guard size >= 20 else { throw PluginInjectError.invalidMachO }
                if try u32(a, position + 16) != 0 { throw PluginInjectError.encryptedBinary }
            }
            if load == 0x19 { // LC_SEGMENT_64 sections; fileoff=0 for __TEXT is not usable gap
                guard size >= 72 else { throw PluginInjectError.invalidMachO }
                let sectionCount = Int(try u32(a, position + 64))
                guard sectionCount <= 1024, sectionCount <= (size - 72) / 80 else {
                    throw PluginInjectError.invalidMachO
                }
                for idx in 0..<sectionCount {
                    let loc = position + 72 + idx * 80
                    let rawOffset = Int(try u32(a, loc + 48))
                    let size = try u64(a, loc + 40)
                    // Zero-fill sections have no storage; offset=0 ignored.
                    if size > 0 && rawOffset > 0 {
                        guard rawOffset < slice.length else { throw PluginInjectError.invalidMachO }
                        let absolute = start + rawOffset
                        firstData = min(firstData ?? absolute, absolute)
                    }
                }
            }
            position += size
        }
        guard position == commandEnd, let dataStart = firstData,
              commandEnd <= dataStart, bytesNeeded <= dataStart - commandEnd,
              commandEnd + bytesNeeded <= end,
              a[commandEnd..<(commandEnd + bytesNeeded)].allSatisfy({ $0 == 0 }) else {
            throw PluginInjectError.noHeaderSpace
        }
        return Space(commandEnd: commandEnd, newSize: oldSize + bytesNeeded,
                     commands: oldCount + commandCount, commandBytes: oldSize)
    }

    static func stage(_ input: Data, requests: [PluginLoadRequest]) throws -> Data {
        guard !requests.isEmpty, requests.count <= 20 else { throw PluginInjectError.tooManyPlugins }
        guard Set(requests.map(\.path)).count == requests.count else { throw PluginInjectError.duplicateLoad }
        guard input.count <= MachODependencies.maximumBytes else { throw MachOPlanError.fileTooLarge }
        // Reuse the existing Mach-O reader as a second independent structural gate.
        let originalDependencies = try MachODependencies.inspect(input)
        let targets = Set(requests.map(\.path))
        guard originalDependencies.allSatisfy({ !targets.contains($0.path) }) else {
            throw PluginInjectError.duplicateLoad
        }
        let chunks = try requests.map(command)
        let bytesNeeded = chunks.reduce(0) { $0 + $1.count }
        var data = [UInt8](input)
        let all = try slices(data)
        let checks = try all.map { try writableSpace(data, slice: $0,
                                                     bytesNeeded: bytesNeeded, commandCount: requests.count) }
        for (index, slice) in all.enumerated() {
            let space = checks[index]
            var pos = space.commandEnd
            for chunk in chunks {
                data.replaceSubrange(pos..<(pos + chunk.count), with: chunk)
                pos += chunk.count
            }
            put32(&data, slice.offset + 16, UInt32(space.commands))
            put32(&data, slice.offset + 20, UInt32(space.newSize))
        }
        guard data.count == input.count else { throw PluginInjectError.invalidImage }
        let updated = Data(data)
        let verified = try MachODependencies.inspect(updated)
        for request in requests {
            let found = verified.filter { $0.path == request.path }
            guard found.count == all.count, Set(found.map(\.slice)).count == all.count,
                  found.allSatisfy({ $0.command == (request.weak ? "WEAK" : "LOAD") }) else {
                throw PluginInjectError.inconsistentArchitectures
            }
        }
        return updated
    }
}
