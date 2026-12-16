import Foundation

struct ServerRenewalRecord: Decodable, Identifiable {
    let id: String
    let app_id: String
    let profile_id: String
    let due_at: Int64
    let state: String
    let reason: String
    let job_status: String?
}
struct ServerRenewalList: Decodable {
    let enabled: Bool
    let plans: [ServerRenewalRecord]
}
struct ServerRenewalReceipt: Decodable {
    let id: String
    let state: String?
    let profile_id: String?
}
