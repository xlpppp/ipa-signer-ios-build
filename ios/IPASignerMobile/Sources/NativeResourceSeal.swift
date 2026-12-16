import Foundation

/// Flat iOS resource envelope (Apple TN3126). Seal final resource file bytes,
/// including nested code and nested metadata. macOS nested cdhash references
/// do not apply to iOS. Only this bundle's own special-slot files are excluded.
enum NativeResourceSeal {
    typealias Failure = NativeSignatureFormat.Failure
    struct Entry {
        let path: String
        let sha1: Data
        let sha256: Data
    }
    static func safePath(_ path:String) -> Bool {
        !path.isEmpty && !path.hasPrefix("/") && !path.contains("\\") && !path.utf8.contains(0) && !path.split(separator:"/",omittingEmptySubsequences:false).contains(where: { ["", ".", ".."].contains(String($0)) })
    }
    static func make(_ entries:[Entry], executable:String) throws -> Data {
        guard safePath(executable), !executable.contains("/"), entries.count <= 100000 else { throw Failure.malformed }
        var seen=Set<String>(), files=[String:Any](), files2=[String:Any]()
        for e in entries {
            guard safePath(e.path), seen.insert(e.path.precomposedStringWithCanonicalMapping.lowercased()).inserted, e.sha1.count==20, e.sha256.count==32 else { throw Failure.malformed }
            // Only this bundle's signature and main binary are excluded. Child
            // signatures are ordinary final-byte resources in this flat model.
            if e.path == executable || e.path == "Info.plist" || e.path == "_CodeSignature/CodeResources" || e.path == "embedded.mobileprovision" { continue }
            files[e.path]=e.sha1
            files2[e.path]=["hash":e.sha1,"hash2":e.sha256]
        }
        var rules:[String:Any] = ["^.*":true,"^Info\\.plist$": ["omit":true,"weight":20],"^embedded\\.mobileprovision$": ["omit":true,"weight":20],"^_CodeSignature/CodeResources$": ["omit":true,"weight":20]]
        rules["^"+NSRegularExpression.escapedPattern(for:executable)+"$"]=["omit":true,"weight":20]
        return try PropertyListSerialization.data(fromPropertyList:["files":files,"files2":files2,"rules":rules,"rules2":rules],format:.xml,options:0)
    }
    /// Deepest bundles first, parent application last. This is a plan, not
    /// proof that children have actually been signed.
    static func signingOrder(_ paths:[String]) throws -> [String] {
        guard paths.allSatisfy(safePath), Set(paths.map{$0.lowercased()}).count == paths.count else { throw Failure.malformed }
        return paths.sorted { a,b in
            let da=a.split(separator:"/").count, db=b.split(separator:"/").count
            return da == db ? a < b : da > db
        }
    }
}
