import Foundation

/// Bounded, pure-data Mach-O dependency reader and same-slot editor.
/// Rewrites only an explicitly named LC_LOAD_DYLIB / LC_RPATH slot in an
/// unsigned staging copy. This cannot make an already-signed binary valid.
struct MachODependency: Identifiable, Hashable {
    let slice: Int
    let command: String
    let path: String
    fileprivate let slot: Range<Int>
    fileprivate let maximum: Int
    fileprivate let commandOffset: Int
    var id: String { "\(slice):\(slot.lowerBound):\(command):\(path)" }
}

enum MachOPlanError: LocalizedError {
    case notMachO, invalidStructure, fileTooLarge, unsupportedArchitecture
    case invalidName, notFound, inconsistentSlices, targetTooLong
    case unsupportedLoadCommand, tooManyEdits, duplicateEdit, targetCollision

    var errorDescription: String? {
        switch self {
        case .notMachO: return "不是支持的 Mach-O 动态库。"
        case .invalidStructure: return "Mach-O 结构或加载命令越界，已停止处理。"
        case .fileTooLarge: return "Mach-O 文件超过 128 MiB 安全处理上限。"
        case .unsupportedArchitecture: return "当前只允许 64 位小端 Mach-O 的依赖编辑。"
        case .invalidName: return "依赖路径不能为空，且不得包含控制字符。"
        case .notFound: return "未找到精确匹配的加载路径。"
        case .inconsistentSlices: return "不同架构依赖不一致，拒绝部分修改。"
        case .targetTooLong: return "新依赖路径超过原加载命令预留空间。"
        case .unsupportedLoadCommand: return "只能调整现有的 LOAD/WEAK dylib 依赖，不修改 ID/RPATH 或其他特殊加载命令。"
        case .tooManyEdits: return "单次最多修改 20 项现有依赖。"
        case .duplicateEdit: return "同一依赖重复配置或架构中存在重复加载命令，已停止。"
        case .targetCollision: return "新依赖名称与已有其他加载命令冲突。"
        }
    }
}

/// Only existing load commands may be changed. This does not inject a new dylib.
enum MachOLoadKind: String, CaseIterable, Identifiable {
    case preserve = "保留"
    case required = "强依赖"
    case weak = "弱依赖"
    var id: String { rawValue }
}

struct MachOLoadEdit {
    let oldPath: String
    let newPath: String
    let kind: MachOLoadKind
}

enum MachODependencies {
    static let maximumBytes = 128 * 1024 * 1024
    private struct Slice {
        let offset: Int
        let size: Int
    }

    private static func u32(_ bytes: [UInt8], _ at: Int, big: Bool = false) throws -> UInt32 {
        guard at >= 0, at <= bytes.count, bytes.count - at >= 4 else { throw MachOPlanError.invalidStructure }
        if big {
            return (UInt32(bytes[at]) << 24) | (UInt32(bytes[at + 1]) << 16)
                | (UInt32(bytes[at + 2]) << 8) | UInt32(bytes[at + 3])
        }
        return UInt32(bytes[at]) | (UInt32(bytes[at + 1]) << 8)
            | (UInt32(bytes[at + 2]) << 16) | (UInt32(bytes[at + 3]) << 24)
    }

    private static func u64(_ bytes: [UInt8], _ at: Int, big: Bool) throws -> UInt64 {
        let a = UInt64(try u32(bytes, at, big: big))
        let b = UInt64(try u32(bytes, at + 4, big: big))
        return big ? (a << 32) | b : (b << 32) | a
    }

    private static func slices(_ bytes: [UInt8]) throws -> [Slice] {
        guard bytes.count >= 8 else { throw MachOPlanError.notMachO }
        let marker = Array(bytes.prefix(4))
        if marker == [0xcf, 0xfa, 0xed, 0xfe] { return [Slice(offset: 0, size: bytes.count)] }
        let fat32 = marker == [0xca, 0xfe, 0xba, 0xbe] || marker == [0xbe, 0xba, 0xfe, 0xca]
        let fat64 = marker == [0xca, 0xfe, 0xba, 0xbf] || marker == [0xbf, 0xba, 0xfe, 0xca]
        guard fat32 || fat64 else { throw MachOPlanError.notMachO }
        let big = marker[0] == 0xca
        let count = Int(try u32(bytes, 4, big: big))
        guard count > 0 && count <= 32 else { throw MachOPlanError.invalidStructure }
        let stride = fat64 ? 32 : 20
        guard count <= (bytes.count - 8) / stride else { throw MachOPlanError.invalidStructure }
        var result = [Slice]()
        for i in 0..<count {
            let base = 8 + i * stride
            let rawOffset: UInt64 = fat64 ? try u64(bytes, base + 8, big: big) : UInt64(try u32(bytes, base + 8, big: big))
            let rawSize: UInt64 = fat64 ? try u64(bytes, base + 16, big: big) : UInt64(try u32(bytes, base + 12, big: big))
            guard rawOffset >= UInt64(8 + count * stride),
                  rawOffset <= UInt64(bytes.count), rawSize >= 32,
                  rawSize <= UInt64(bytes.count) - rawOffset else { throw MachOPlanError.invalidStructure }
            result.append(Slice(offset: Int(rawOffset), size: Int(rawSize)))
        }
        let sorted = result.sorted { $0.offset < $1.offset }
        for i in 1..<sorted.count {
            guard sorted[i - 1].offset + sorted[i - 1].size <= sorted[i].offset else {
                throw MachOPlanError.invalidStructure
            }
        }
        return result
    }

    static func inspect(_ data: Data) throws -> [MachODependency] {
        guard data.count <= maximumBytes else { throw MachOPlanError.fileTooLarge }
        let bytes = [UInt8](data)
        var result: [MachODependency] = []
        let allSlices = try slices(bytes)
        for (index, slice) in allSlices.enumerated() {
            let start = slice.offset
            guard slice.size >= 32, Array(bytes[start..<(start + 4)]) == [0xcf, 0xfa, 0xed, 0xfe]
            else { throw MachOPlanError.unsupportedArchitecture }
            let ncmds = Int(try u32(bytes, start + 16))
            let cmdsBytes = Int(try u32(bytes, start + 20))
            guard ncmds <= 4096, cmdsBytes <= slice.size - 32 else { throw MachOPlanError.invalidStructure }
            var position = start + 32
            let end = position + cmdsBytes
            for _ in 0..<ncmds {
                guard position <= end, end - position >= 8 else { throw MachOPlanError.invalidStructure }
                let command = try u32(bytes, position)
                let size = Int(try u32(bytes, position + 4))
                guard size >= 8, size <= end - position else { throw MachOPlanError.invalidStructure }
                let type: String?
                switch command {
                case 0xc: type = "LOAD"
                case 0x80000018: type = "WEAK"
                case 0x8000001f: type = "REEXPORT"
                case 0x80000023: type = "UPWARD"
                case 0x20: type = "LAZY"
                case 0xd: type = "ID"
                case 0x8000001c: type = "RPATH"
                default: type = nil
                }
                if let type {
                    let minSize = type == "RPATH" ? 12 : 24
                    guard size >= minSize else { throw MachOPlanError.invalidStructure }
                    let relative = Int(try u32(bytes, position + 8))
                    guard relative >= minSize, relative < size else { throw MachOPlanError.invalidStructure }
                    let field = position + relative
                    let bound = position + size
                    guard let nul = (field..<bound).first(where: { bytes[$0] == 0 }), nul > field,
                          let path = String(bytes: bytes[field..<nul], encoding: .utf8) else {
                        throw MachOPlanError.invalidStructure
                    }
                    result.append(MachODependency(slice: index, command: type, path: path,
                                                  slot: field..<nul, maximum: bound - field,
                                                  commandOffset: position))
                }
                position += size
            }
            guard position == end else { throw MachOPlanError.invalidStructure }
        }
        return result
    }

    /// Atomic, all-architecture plan: edit up to 20 existing LC_LOAD_DYLIB /
    /// LC_LOAD_WEAK_DYLIB commands without adding a new command or moving offsets.
    /// Every selected old path must occur exactly once in every Mach-O slice.
    static func stageLoadEdits(_ input: Data, edits: [MachOLoadEdit]) throws -> Data {
        guard !edits.isEmpty, edits.count <= 20 else { throw MachOPlanError.tooManyEdits }
        guard Set(edits.map(\.oldPath)).count == edits.count else { throw MachOPlanError.duplicateEdit }
        let deps = try inspect(input)
        let count = try slices([UInt8](input)).count
        var affected = Set<String>()
        let validPrefixes = ["@rpath/", "@loader_path/", "@executable_path/"]
        for edit in edits {
            guard !edit.oldPath.isEmpty, !edit.newPath.isEmpty,
                  edit.oldPath.utf8.count <= 1024, edit.newPath.utf8.count <= 1024,
                  !edit.newPath.contains("\\"),
                  !edit.newPath.unicodeScalars.contains(where: { $0.value < 32 }),
                  !edit.oldPath.unicodeScalars.contains(where: { $0.value < 32 }) else {
                throw MachOPlanError.invalidName
            }
            if edit.oldPath != edit.newPath {
                guard validPrefixes.contains(where: { edit.newPath.hasPrefix($0) }),
                      !edit.newPath.split(separator: "/", omittingEmptySubsequences: false).contains(".."),
                      !edit.newPath.contains("//") else { throw MachOPlanError.invalidName }
            }
            let matches = deps.filter { $0.path == edit.oldPath }
            guard !matches.isEmpty else { throw MachOPlanError.notFound }
            guard matches.allSatisfy({ $0.command == "LOAD" || $0.command == "WEAK" }) else {
                throw MachOPlanError.unsupportedLoadCommand
            }
            guard matches.count == count, Set(matches.map(\.slice)).count == count else {
                throw MachOPlanError.inconsistentSlices
            }
            guard matches.allSatisfy({ edit.newPath.utf8.count + 1 <= $0.maximum }) else {
                throw MachOPlanError.targetTooLong
            }
            affected.insert(edit.oldPath)
        }
        let targets = edits.map(\.newPath)
        guard Set(targets).count == targets.count,
              deps.filter({ $0.command == "LOAD" || $0.command == "WEAK" })
                .filter({ !affected.contains($0.path) })
                .allSatisfy({ !targets.contains($0.path) }) else {
            throw MachOPlanError.targetCollision
        }
        // Avoid order-dependent swaps A->B and B->A, even though both are
        // technically representable: an audit must have one clear identity.
        guard edits.allSatisfy({ $0.oldPath == $0.newPath || !affected.contains($0.newPath) }) else {
            throw MachOPlanError.targetCollision
        }
        var bytes = [UInt8](input)
        for edit in edits {
            for item in deps where item.path == edit.oldPath {
                if edit.oldPath != edit.newPath {
                    for i in 0..<item.maximum { bytes[item.slot.lowerBound + i] = 0 }
                    for (index, byte) in edit.newPath.utf8.enumerated() {
                        bytes[item.slot.lowerBound + index] = byte
                    }
                }
                if edit.kind != .preserve {
                    let command: UInt32 = edit.kind == .weak ? 0x80000018 : 0xc
                    for i in 0..<4 {
                        bytes[item.commandOffset + i] = UInt8(truncatingIfNeeded: command >> UInt32(i * 8))
                    }
                }
            }
        }
        let checked = try inspect(Data(bytes))
        for edit in edits {
            let expected = checked.filter { $0.path == edit.newPath }
            guard expected.count == count && Set(expected.map(\.slice)).count == count,
                  expected.allSatisfy({ item in
                    edit.kind == .preserve || item.command == (edit.kind == .weak ? "WEAK" : "LOAD")
                  }) else { throw MachOPlanError.invalidStructure }
        }
        return Data(bytes)
    }

    /// Replaces a dependency in EVERY architecture, or none. New text must fit
    /// the old command's reserved name area; command offsets never change.
    static func stageReplacement(_ input: Data, old: String, new: String) throws -> Data {
        guard !old.isEmpty, !new.isEmpty, old != new,
              !new.unicodeScalars.contains(where: { $0.value < 32 }),
              !old.unicodeScalars.contains(where: { $0.value < 32 }),
              !new.contains("\\"), new.utf8.count <= 1024 else { throw MachOPlanError.invalidName }
        let dependencies = try inspect(input)
        let matches = dependencies.filter { $0.path == old && $0.command != "ID" }
        guard !matches.isEmpty else { throw MachOPlanError.notFound }
        let sliceCount = try slices([UInt8](input)).count
        guard matches.count == sliceCount, Set(matches.map(\.slice)).count == sliceCount else {
            throw MachOPlanError.inconsistentSlices
        }
        let replacement = [UInt8](new.utf8)
        guard matches.allSatisfy({ replacement.count + 1 <= $0.maximum }) else {
            throw MachOPlanError.targetTooLong
        }
        var result = [UInt8](input)
        for item in matches {
            let lower = item.slot.lowerBound
            for i in 0..<item.maximum { result[lower + i] = 0 }
            for (offset, byte) in replacement.enumerated() { result[lower + offset] = byte }
        }
        let modified = Data(result)
        guard try inspect(modified).filter({ $0.path == new }).count == matches.count else {
            throw MachOPlanError.invalidStructure
        }
        return modified
    }
}
