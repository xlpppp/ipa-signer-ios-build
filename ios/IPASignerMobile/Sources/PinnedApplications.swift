import Foundation

/// Local preferences only; never a signing authorization or device inventory.
struct PinnedApplications: Codable {
    private var scopes: [String: [String]] = [:]
    static func decode(_ data: Data) throws -> Self {
        if data.isEmpty { return Self() }
        guard data.count <= 512_000 else { throw Failure.invalid }
        let value = try JSONDecoder().decode(Self.self, from: data)
        guard value.scopes.count <= 64, value.scopes.allSatisfy({ validScope($0.key) && $0.value.count <= 100 && Set($0.value).count == $0.value.count && $0.value.allSatisfy(validBundle) }) else { throw Failure.invalid }
        return value
    }
    private static func validScope(_ value: String) -> Bool {
        value == "local" || value.range(of: "\\A[0-9a-f]{64}\\z", options: .regularExpression) != nil
    }
    private static func validBundle(_ value: String) -> Bool {
        value.count <= 255 && value.range(of: "\\A[A-Za-z0-9_-]+(?:\\.[A-Za-z0-9_-]+)+\\z", options: .regularExpression) != nil
    }
    func contains(_ bundle: String?, scope: String?) -> Bool {
        guard let bundle, let scope else { return false }
        return scopes[scope]?.contains(bundle) ?? false
    }
    mutating func toggle(_ bundle: String, scope: String) throws {
        guard Self.validScope(scope), Self.validBundle(bundle) else { throw Failure.invalid }
        var values = scopes[scope] ?? []
        if let i = values.firstIndex(of: bundle) { values.remove(at: i) }
        else { guard values.count < 100, scopes[scope] != nil || scopes.count < 64 else { throw Failure.limit }; values.append(bundle) }
        scopes[scope] = values.isEmpty ? nil : values
    }
    func ordered<T>(_ items: [T], scope: String?, bundle: (T) -> String?) -> [T] {
        let pinned = items.filter { contains(bundle($0), scope: scope) }
        return pinned + items.filter { !contains(bundle($0), scope: scope) }
    }
    enum Failure: LocalizedError {
        case invalid, limit
        var errorDescription: String? { self == .limit ? "置顶列表已满，请先取消不需要的置顶。" : "置顶数据不可读取，原数据未覆盖。" }
    }
}
