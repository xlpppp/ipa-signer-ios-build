import Foundation

enum ServerLibrarySize: String, CaseIterable, Identifiable {
    case all, small, medium, large
    var id: String { rawValue }
    var title: String {
        switch self { case .all:return "不限";case .small:return "小于 100 MiB";case .medium:return "100–500 MiB";case .large:return "500 MiB 及以上" }
    }
    var minimum: Int64? { switch self { case .medium:return 100*1024*1024;case .large:return 500*1024*1024;default:return nil } }
    var maximum: Int64? { switch self { case .small:return 100*1024*1024;case .medium:return 500*1024*1024;default:return nil } }
}
struct ServerLibraryFilter: Equatable {
    var createdAfter: Int64? = nil
    var size: ServerLibrarySize = .all
    var queryItems: [URLQueryItem] {
        var items = [URLQueryItem(name:"filter_v",value:"1")]
        if let createdAfter { items.append(.init(name:"created_after",value:String(createdAfter))) }
        if let minimum = size.minimum { items.append(.init(name:"min_bytes",value:String(minimum))) }
        if let maximum = size.maximum { items.append(.init(name:"max_bytes",value:String(maximum))) }
        return items
    }
    static func since(days: Int, size: ServerLibrarySize, now: Date = Date()) -> Self {
        Self(createdAfter:days > 0 ? max(0,Int64(now.timeIntervalSince1970)-Int64(days)*86400) : nil,size:size)
    }
}
