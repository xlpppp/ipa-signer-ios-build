import Foundation

/// Accept only local file documents. A URL from a website/custom scheme is never fetched.
enum IncomingDocumentPolicy {
    static let extensions: Set<String> = ["ipa", "deb", "zip", "dylib", "bundle"]
    static func allowedName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.hasPrefix(".") &&
        !name.contains("/") && !name.contains("\\") && name.utf8.count <= 180 &&
        !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }
    static func accepts(_ url: URL) -> Bool {
        url.isFileURL && (url.host == nil || url.host == "" || url.host == "localhost") &&
        allowedName(url.lastPathComponent) && extensions.contains(url.pathExtension.lowercased())
    }
}
