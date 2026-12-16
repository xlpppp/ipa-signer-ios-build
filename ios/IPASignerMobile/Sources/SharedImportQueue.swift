import Foundation

// Only completed UUID directories are visible to the containing app. The writer
// copies before returning from NSItemProvider's ephemeral file callback.
enum SharedImportQueue {
    static let group = "group.com.deerma.ipasigner.mobile"
    static let maxBytes: Int64 = 4 * 1024 * 1024 * 1024
    enum Failure: LocalizedError {
        case invalid, unavailable, tooLarge
        var errorDescription: String? {
            switch self {
            case .invalid: return "不支持的文件或文件名。"
            case .unavailable: return "共享容器不可用，请检查两个组件的 App Group 签名。"
            case .tooLarge: return "文件超过 4 GB 限制。"
            }
        }
    }
    #if os(iOS)
    static func inbox() throws -> URL {
        guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) else { throw Failure.unavailable }
        let dir = root.appendingPathComponent("ShareInbox", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }
    #endif
    @discardableResult
    static func enqueue(_ source: URL, named name: String, into inbox: URL) throws -> URL {
        guard source.isFileURL, IncomingDocumentPolicy.allowedName(name),
              ["ipa", "deb"].contains(URL(fileURLWithPath: name).pathExtension.lowercased()) else { throw Failure.invalid }
        let values = try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize, size > 0 else { throw Failure.invalid }
        guard Int64(size) <= maxBytes else { throw Failure.tooLarge }
        let fm = FileManager.default
        let id = UUID().uuidString
        let temp = inbox.appendingPathComponent(".pending-" + id, isDirectory: true)
        let ready = inbox.appendingPathComponent(id, isDirectory: true)
        try fm.createDirectory(at: temp, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: temp) }
        let output = temp.appendingPathComponent(name)
        try fm.copyItem(at: source, to: output)
        let copied = try output.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard copied.isRegularFile == true, copied.isSymbolicLink == false, copied.fileSize == size else { throw Failure.invalid }
        try fm.moveItem(at: temp, to: ready)
        return ready.appendingPathComponent(name)
    }
    static func readyFiles(in inbox: URL) throws -> [URL] {
        let fm = FileManager.default
        return try fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]).compactMap { dir in
            guard UUID(uuidString: dir.lastPathComponent) != nil,
                  let v = try? dir.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]), v.isDirectory == true, v.isSymbolicLink == false,
                  let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey]), files.count == 1,
                  let file = files.first, IncomingDocumentPolicy.accepts(file), ["ipa", "deb"].contains(file.pathExtension.lowercased()),
                  let fv = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]), fv.isRegularFile == true, fv.isSymbolicLink == false else { return nil }
            return file
        }
    }
}
