import Foundation

enum WorkspaceJobFilter: String, CaseIterable, Identifiable {
    case all, active, review, completed, failed, cancelled, other
    var id: String { rawValue }
    var title: String {
        switch self {
        case .all: return "全部"
        case .active: return "排队 / 执行中"
        case .review: return "待审核"
        case .completed: return "成功"
        case .failed: return "失败"
        case .cancelled: return "已取消"
        case .other: return "其他状态"
        }
    }
    static func classify(_ status: String) -> Self {
        switch status {
        case "queued", "running": return .active
        case "pending_review": return .review
        case "succeeded": return .completed
        case "failed": return .failed
        case "cancelled", "canceled": return .cancelled
        default: return .other
        }
    }
    func includes(_ status: String) -> Bool { self == .all || Self.classify(status) == self }
}
