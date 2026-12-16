import Foundation
import CryptoKit

/// Optional local encrypted PKCS#12 containers only. No password or extracted
/// key is persisted. Excluded from backups and the DocumentVault/WebDAV root.
enum LocalP12Library {
    static func directory() throws -> URL {
        let fm = FileManager.default
        var dir = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("LocalSigningIdentities", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.complete])
        let info = try dir.resourceValues(forKeys: [.isDirectoryKey,.isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink == false else { throw LocalSigningIdentity.Failure.invalidFile }
        var values = URLResourceValues(); values.isExcludedFromBackup = true; try dir.setResourceValues(values)
        return dir
    }
    static func entries() throws -> [URL] {
        let root = try directory()
        return try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey,.isSymbolicLinkKey], options: [.skipsHiddenFiles]).filter { url in
            guard url.lastPathComponent.range(of: "^[0-9a-f]{64}\\.p12$", options: .regularExpression) != nil,
                  let values = try? url.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey]) else { return false }
            return values.isRegularFile == true && values.isSymbolicLink == false
        }.sorted { $0.lastPathComponent < $1.lastPathComponent }
    }
    static func archiveAndLoad(_ source: URL, password: String, authorizedCertificates: Set<String>) throws -> LocalSigningIdentity {
        let scoped = source.startAccessingSecurityScopedResource(); defer { if scoped { source.stopAccessingSecurityScopedResource() } }
        let info = try source.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard source.isFileURL, ["p12","pfx"].contains(source.pathExtension.lowercased()), info.isRegularFile == true, info.isSymbolicLink == false,
              let size = info.fileSize, (1...8_388_608).contains(size) else { throw LocalSigningIdentity.Failure.invalidFile }
        let handle = try FileHandle(forReadingFrom: source); defer { try? handle.close() }
        let bytes = try handle.read(upToCount: 8_388_609) ?? Data()
        guard bytes.count == size else { throw LocalSigningIdentity.Failure.invalidFile }
        let root = try directory(); let fm = FileManager.default
        let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let destination = root.appendingPathComponent(digest + ".p12")
        let temp = root.appendingPathComponent(".candidate-" + UUID().uuidString + ".p12")
        defer { try? fm.removeItem(at: temp) }
        try bytes.write(to: temp, options: [.atomic,.completeFileProtection])
        let identity = try LocalSigningIdentity.load(temp,password:password,authorizedCertificates:authorizedCertificates)
        if fm.fileExists(atPath:destination.path) {
            guard try entries().contains(destination), try Data(contentsOf:destination) == bytes else { throw LocalSigningIdentity.Failure.invalidFile }
        } else {
            guard try entries().count < 32 else { throw LocalSigningIdentity.Failure.invalidFile }
            try fm.moveItem(at:temp,to:destination)
        }
        return identity
    }
    static func remove(_ url: URL) throws {
        guard try entries().contains(url) else { throw LocalSigningIdentity.Failure.invalidFile }
        try FileManager.default.removeItem(at:url)
    }
}
