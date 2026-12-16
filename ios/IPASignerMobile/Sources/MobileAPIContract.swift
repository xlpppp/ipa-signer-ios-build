import Foundation

struct MobileAPIContract: Decodable, Equatable {
    let schema: Int
    let apiVersions: [Int]
    let catalogSchema: Int
    let recommendedClientBuild: Int
    let features: [String]
    var compatible: Bool { schema == 1 && apiVersions.contains(1) && catalogSchema == 2 }
    func supports(_ feature: String) -> Bool { compatible && features.contains(feature) }
    func recommendsUpgrade(currentBuild: Int?) -> Bool {
        guard let currentBuild, currentBuild > 0 else { return false }
        return recommendedClientBuild > currentBuild
    }
}

struct WebhookDelivery: Decodable, Identifiable {
    var id: String { event_id }
    let event_id: String
    let topic: String
    let object_id: String
    let result: String
    let created_at: Int64
    let state: String
    let attempts: Int
    let next_at: Int64
    let last_code: String
}
struct ServerWebhookStatus: Decodable {
    let schema: Int
    let enabled: Bool
    let dropped: Int
    let configuration: String
    let counts: [String:Int]
    let deliveries: [WebhookDelivery]
}
