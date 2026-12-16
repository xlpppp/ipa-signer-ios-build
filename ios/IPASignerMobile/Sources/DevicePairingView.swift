import SwiftUI
import Foundation

/// Pairing here authenticates the phone to an optional companion computer.
/// This is NOT an Apple lockdown pairing record, and does not grant JIT.
private final class PairNoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private struct PairClaimResponse: Decodable {
    let schema: Int
    let accessToken: String
    let expiresIn: Int
    let scope: String
}

private struct PairProbeResponse: Decodable {
    let schema: Int
    let helperPairing: String
    let appleDevicePairing: String
    let jit: String
    let tool: String
    let connectedCount: Int?
}

private struct JITPreflightResponse: Decodable {
    let schema: Int
    let bundleId: String
    let status: String
    let appleDevicePairing: String
    let jitEnabled: Bool
    let required: [String]
}


private struct DeviceAppEntry: Decodable, Identifiable {
    let bundleId: String
    let name: String
    let version: String
    var id: String { bundleId }
}

private struct DeviceAppsResponse: Decodable {
    let schema: Int
    let status: String
    let count: Int
    let truncated: Bool
    let apps: [DeviceAppEntry]
    let uninstallExecuted: Bool
    let jit: String
}

private enum PairUIError: LocalizedError {
    case unsafeOrigin, invalidServerResponse, pairingRejected
    var errorDescription: String? {
        switch self {
        case .unsafeOrigin: return "只允许有效的 HTTPS 设备助手地址。"
        case .invalidServerResponse: return "设备助手响应不符合协议；请确认接口版本。"
        case .pairingRejected: return "配对码无效、过期或已用完，请在电脑上重新启动设备助手。"
        }
    }
}

struct DevicePairingView: View {
    @State private var address = ""
    @State private var otp = ""
    @State private var bundleID = ""
    @State private var token: String?
    @State private var expiresAt: Date?
    @State private var inventorySearch = ""
    @State private var connectedOrigin: URL?
    @State private var deviceState: String?
    @State private var jitState: String?
    @State private var error: String?
    @State private var busy = false
    @State private var appInventoryAvailable = false
    @State private var installedApps: [DeviceAppEntry] = []
    @State private var installedAppCount: Int?
    @State private var installedAppsTruncated = false

    var body: some View {
        Form {
            Section("电脑助手配对") {
                TextField("https://pair.example.com", text: $address)
                    .keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                SecureField("电脑端一次性 6 位配对码", text: $otp)
                    .keyboardType(.numberPad)
                Button(signerTitle: "配对电脑助手") { Task { await claim() } }
                    .disabled(busy || otp.count != 6 || ServerAddress.normalized(address) == nil)
                Text("电脑助手认证与 Apple USB 配对是两个步骤。Apple USB 配对只能在已连接设备的电脑端由用户明确发起。")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if token != nil {
                Section("设备诊断") {
                    if let expiresAt { LabeledContent("助手会话到期", value: expiresAt.formatted(date: .omitted, time: .shortened)) }
                    Button(signerTitle: "断开助手会话", role: .destructive) { disconnect() }.disabled(busy)
                    Button(signerTitle: "只读检查设备连接") { Task { await checkDevice() } }
                        .disabled(busy)
                    if let deviceState { Text(deviceState).font(.footnote.monospaced()) }
                    TextField("待检查的应用 Bundle ID", text: $bundleID)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button(signerTitle: "检查 JIT 所需条件") { Task { await preflightJIT() } }
                        .disabled(busy || bundleID.isEmpty)
                    if let jitState { Text(jitState).font(.footnote).foregroundStyle(.orange) }
                    if appInventoryAvailable {
                        Button(signerTitle: "读取电脑 USB 设备应用清单（只读）") { Task { await listApps() } }
                            .disabled(busy)
                        if let installedAppCount {
                            Text("用户应用：\(installedAppCount) 个；最多显示 40 个\(installedAppsTruncated ? "（已截断）" : "")")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        TextField("搜索已读取应用", text: $inventorySearch).autocorrectionDisabled()
                        ForEach(installedApps.filter { inventorySearch.isEmpty || $0.bundleId.localizedCaseInsensitiveContains(inventorySearch) || $0.name.localizedCaseInsensitiveContains(inventorySearch) }) { app in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(app.name.isEmpty ? app.bundleId : app.name).font(.subheadline)
                                Text("\(app.bundleId) · \(app.version)")
                                    .font(.caption.monospaced()).foregroundStyle(.secondary)
                                Button(signerTitle: "用于 JIT 条件检查") { bundleID = app.bundleId; jitState = nil }.disabled(busy)
                            }
                        }
                    }
                }
            }
            Section("权限与限制") {
                Text("电脑端可运行 device_usb_cli.py list / validate、device_app_manager.py list；在已批准的开发签名 App 上使用 device_lldb_session.py。卸载只在电脑本地执行，并会删除应用数据。调试启动不等于 JIT 已启用。")
                    .font(.footnote).foregroundStyle(.orange)
                Text("配对 Token 只保留在当前页面内存，不写入偏好设置；辅助服务应置于受信任的 HTTPS 代理后。")
                    .font(.caption).foregroundStyle(.secondary)
                if busy { ProgressView("正在检查…") }
                if let error { Text(error).font(.caption).foregroundStyle(.orange) }
            }
        }
        .navigationTitle("设备助手 / JIT")
        .onChange(of: address) { _ in if !busy { disconnect() } }
    }

    private func disconnect() {
        token = nil; expiresAt = nil; connectedOrigin = nil
        installedApps = []; installedAppCount = nil; installedAppsTruncated = false
        appInventoryAvailable = false; deviceState = nil; jitState = nil
    }

    private func validSession() -> Bool {
        guard let expiresAt, expiresAt > Date(), let connectedOrigin,
              connectedOrigin == ServerAddress.normalized(address) else { disconnect(); return false }
        return true
    }

    private func call(_ path: String, method: String = "GET", body: [String: String]? = nil,
                      bearer: String? = nil, origin: URL,
                      maximumResponseBytes: Int = 16_384) async throws -> Data {
        guard let url = URL(string: path, relativeTo: origin)?.absoluteURL,
              ServerAddress.sameOrigin(url, as: origin) else { throw PairUIError.unsafeOrigin }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        if let bearer { request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization") }
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForRequest = 12
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let (responseData, response) = try await session.data(for: request, delegate: PairNoRedirect())
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              responseData.count <= maximumResponseBytes,
              (http.value(forHTTPHeaderField: "Content-Type") ?? "").contains("application/json") else {
            throw PairUIError.pairingRejected
        }
        return responseData
    }

    @MainActor private func claim() async {
        guard !busy else { return }
        busy = true
        defer { busy = false }
        do {
            guard let origin = ServerAddress.normalized(address) else { throw PairUIError.unsafeOrigin }
            let data = try await call("/v1/pair/claim", method: "POST", body: ["code": otp], origin: origin)
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let reply = try decoder.decode(PairClaimResponse.self, from: data)
            guard reply.schema == 1, (1...3600).contains(reply.expiresIn),
                  reply.accessToken.count >= 40 else { throw PairUIError.invalidServerResponse }
            guard reply.scope == "readiness-only" || reply.scope == "readiness-and-inventory-readonly" else {
                throw PairUIError.invalidServerResponse
            }
            guard origin == ServerAddress.normalized(address) else { disconnect(); throw PairUIError.unsafeOrigin }
            expiresAt = Date().addingTimeInterval(TimeInterval(reply.expiresIn))
            token = reply.accessToken
            appInventoryAvailable = reply.scope == "readiness-and-inventory-readonly"
            installedApps = []
            installedAppCount = nil
            connectedOrigin = origin
            otp = ""
            error = nil
            deviceState = "电脑助手认证成功（不等于 Apple 设备配对）。"
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func checkDevice() async {
        guard !busy, validSession(), let token, let origin = connectedOrigin else { return }
        busy = true
        defer { busy = false }
        do {
            let data = try await call("/v1/device/status", bearer: token, origin: origin)
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let info = try decoder.decode(PairProbeResponse.self, from: data)
            guard validSession(), info.schema == 1, info.helperPairing == "PAIRED" else { throw PairUIError.invalidServerResponse }
            deviceState = "电脑端：\(info.tool)；USB 数量：\(info.connectedCount ?? 0)；Apple 配对：\(info.appleDevicePairing)；JIT：\(info.jit)"
        } catch { self.error = error.localizedDescription }
    }

    @MainActor private func preflightJIT() async {
        guard !busy, validSession(), let token, let origin = connectedOrigin else { return }
        busy = true
        defer { busy = false }
        do {
            let data = try await call("/v1/jit/preflight", method: "POST",
                                      body: ["bundle_id": bundleID], bearer: token, origin: origin)
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let info = try decoder.decode(JITPreflightResponse.self, from: data)
            guard validSession(), info.schema == 1, !info.jitEnabled, info.bundleId == bundleID else {
                throw PairUIError.invalidServerResponse
            }
            jitState = "\(info.status)；需要：" + info.required.joined(separator: "、")
            error = nil
        } catch { self.error = error.localizedDescription }
    }
    @MainActor private func listApps() async {
        guard !busy, validSession(), appInventoryAvailable, let token, let origin = connectedOrigin else { return }
        busy = true
        defer { busy = false }
        do {
            let payload = try await call("/v1/device/apps", bearer: token, origin: origin,
                                         maximumResponseBytes: 64_000)
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            let inventory = try decoder.decode(DeviceAppsResponse.self, from: payload)
            guard validSession(), inventory.schema == 1, inventory.status == "LOCAL_USB_APP_INVENTORY_READONLY",
                  inventory.count >= inventory.apps.count, inventory.apps.count <= 40,
                  !inventory.uninstallExecuted, inventory.jit == "NOT_VERIFIED" else {
                throw PairUIError.invalidServerResponse
            }
            installedApps = inventory.apps
            installedAppCount = inventory.count
            installedAppsTruncated = inventory.truncated
            error = nil
        } catch {
            installedApps = []
            installedAppCount = nil
            self.error = error.localizedDescription
        }
    }

}
