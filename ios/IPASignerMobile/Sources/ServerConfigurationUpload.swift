import Foundation

struct ServerConfigurationReceipt: Decodable {
    let profile_id: String
    let state: String
    let extension_count: Int
    let replaces: String?
}
struct ServerConfigurationBody {
    let data: Data
    let contentType: String
    enum Failure: LocalizedError {
        case invalid
        var errorDescription: String? { "请输入配置名和证书密码，选择 P12、主描述文件及最多 15 份扩展描述文件。" }
    }
    static func make(name: String, password: String, certificate: Data, main: Data, extensions: [Data], replaces: String? = nil, revision: String? = nil) throws -> Self {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard (1...80).contains(clean.count), clean.unicodeScalars.allSatisfy({ $0.value >= 32 }),
              (1...1024).contains(password.count), !password.contains("\0"),
              (1...4_194_304).contains(certificate.count), (1...2_097_152).contains(main.count), extensions.count <= 15,
              extensions.allSatisfy({ (1...2_097_152).contains($0.count) }),
              replaces == nil || (replaces?.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil && revision?.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil) else { throw Failure.invalid }
        let boundary = "IPASigner-" + UUID().uuidString
        var body = Data()
        func append(_ s: String) { body.append(Data(s.utf8)) }
        for (key,value) in [("name",clean),("password",password),("approve","yes"),("replaces",replaces ?? ""),("revision",revision ?? "")] {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"\r\n\r\n\(value)\r\n")
        }
        for (key,filename,data) in [("p12","certificate.p12",certificate),("main","main.mobileprovision",main)] + extensions.map({ ("extension","extension.mobileprovision",$0) }) {
            append("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(key)\"; filename=\"\(filename)\"\r\nContent-Type: application/octet-stream\r\n\r\n")
            body.append(data); append("\r\n")
        }
        append("--\(boundary)--\r\n")
        return .init(data:body,contentType:"multipart/form-data; boundary="+boundary)
    }
}
struct ServerActivityItem: Decodable, Identifiable {
    let id: String; let app_id: String; let status: String; let finished_at: String
    let title: String; let version: String
    var noticeKey: String { id + ":" + status + ":" + finished_at }
}
struct ServerActivityFeed: Decodable { let items: [ServerActivityItem] }
