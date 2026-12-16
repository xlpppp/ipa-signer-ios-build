import Foundation
import CryptoKit
import SwiftUI
import WebKit

struct MobileProfileCandidate: Decodable {
    let id: String
    let hint: String
}

struct MobileBoundPlugin: Decodable, Identifiable {
    let id: String
    let name: String
}

struct MobileAppItem: Identifiable, Decodable {
    let id: String
    let title: String
    let bundleId: String
    let version: String
    let sizeBytes: Int64
    let createdAt: String
    let extensionCount: Int
    let sha256: String
    let candidateProfiles: [MobileProfileCandidate]
    let boundPlugins: [MobileBoundPlugin]?
    let requiresComponentReview: Bool
    let ownSigningPreset: String?

    var supportsOwnPreset: Bool {
        ownSigningPreset == "HF16_OWN_APP_EXACT" && bundleId == "com.deerma.ipasigner.mobile" && extensionCount == 1
    }

    func candidate(profileID: String) -> MobileProfileCandidate? {
        candidateProfiles.first { $0.id == profileID }
    }
}

struct MobileProfileItem: Identifiable, Decodable {
    let id: String
    let name: String
    let bundlePattern: String
    let teamId: String
    let profileType: String
}

struct MobileJobItem: Identifiable, Decodable {
    let id: String
    let appId: String
    let profileId: String
    let status: String
    let title: String
    let bundleId: String
    let createdAt: String
    let finishedAt: String?
    let installPath: String?
}

struct MobileJobDetail: Decodable {
    let schema: Int
    let id: String
    let appId: String
    let profileId: String
    let status: String
    let createdAt: String
    let finishedAt: String?
    let failureCode: String?
    let artifactPresent: Bool
    let installPath: String?
    let deliveryState: String?
    let logsHidden: Bool
}

struct MobileCatalog: Decodable {
    let schema: Int
    let apps: [MobileAppItem]
    let profiles: [MobileProfileItem]
    let jobs: [MobileJobItem]
    let csrfToken: String
    let profileMatching: String
    let apiContract: MobileAPIContract?
}

enum MobileAPIError: LocalizedError {
    case needsLogin, invalidServer, invalidResponse, serverRejected, twoFactorRequired, incompatibleAPI
    case componentReviewRequired, noProfileCandidate, jobNotObserved, uploadNotObserved, mutationInProgress, reviewChanged
    var errorDescription: String? {
        switch self {
        case .needsLogin: return "请在 APP 中登录服务器，再刷新应用库。"
        case .twoFactorRequired: return "此账户已启用双重认证，请输入动态码或恢复码并重新登录。"
        case .invalidServer: return "请先配置有效的 HTTPS 签名服务器。"
        case .incompatibleAPI: return "服务器移动接口版本不兼容，请升级匹配版本的 APP。"
        case .invalidResponse: return "移动接口尚未部署或返回数据格式不正确。"
        case .serverRejected: return "服务器拒绝请求或接口尚未升级，请核对服务器版本及授权。"
        case .componentReviewRequired: return "此应用包含扩展，请在应用详情的高级参数与扩展配置中核对 GROUP/VPN 及各组件 Profile。"
        case .noProfileCandidate: return "所选 Profile 与 Bundle ID 没有基础匹配；请在原生签名配置中核对授权。"
        case .reviewChanged: return "原始版本、签名配置或扩展绑定已变化，请返回重新读取并审核。"
        case .jobNotObserved: return "未在服务器发现新建任务；不计为提交成功，请检查原生任务详情及服务器日志。"
        case .mutationInProgress: return "已有一个签名或上传请求尚未结束，请等待结果并核对任务列表。"
        case .uploadNotObserved: return "未在服务器发现相同 SHA-256 的新增 IPA；请核对服务器文件列表及授权。"
        }
    }
}

/// A redirect from a form or API cannot carry a login Cookie to another host.
private final class SameOriginRedirectGuard: NSObject, URLSessionTaskDelegate {
    let origin: URL
    init(origin: URL) { self.origin = origin }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        // Preserve intermediate Set-Cookie. Never replay a signing POST.
        completionHandler(nil)
    }
}

@MainActor
final class MobileAPIClient: ObservableObject {
    @Published private(set) var catalog: MobileCatalog?
    var apiContract: MobileAPIContract? { catalog?.apiContract }
    var apiCompatibilityLabel: String {
        guard catalog != nil else { return "待连接" }; guard let apiContract else { return "旧版 · 未声明" }
        if !apiContract.compatible { return "不兼容" }
        let build = (Bundle.main.object(forInfoDictionaryKey:"CFBundleVersion") as? String).flatMap(Int.init)
        return apiContract.recommendsUpgrade(currentBuild:build) ? "建议升级 APP" : "v1 兼容"
    }
    @Published private(set) var lastSnapshot: ServerCatalogSnapshot?
    @Published private(set) var snapshotWarning: String?
    @Published private(set) var isLoading = false
    @Published var errorMessage: String?
    private let portal: PortalController
    private var origin: URL?
    @Published private var sessionEpoch = UUID()
    private var mutationInProgress = false
    private var authenticating = false
    private var syncCache: ServerSyncConfiguration?
    private var activeArtifactKeys = Set<String>()
    @Published private(set) var libraryRevision = UUID()
    @Published private(set) var jobJournalRevision = UUID()
    @Published private(set) var downloadHistoryRevision = UUID()
    @Published private(set) var downloadHistoryWarning: String?
    @Published private(set) var transferProgress: [String: Double] = [:]

    private func journal() throws -> ServerJobJournal {
        guard let origin else { throw MobileAPIError.invalidServer }
        let scope = SHA256.hash(data: Data(origin.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return ServerJobJournal(file: directory.appendingPathComponent("ServerJobs", isDirectory: true).appendingPathComponent(scope + ".json"))
    }
    func renewalPlan(appID: String) throws -> ServerRenewalPlan? { try journal().renewal(appID: appID) }
    func setRenewalPlan(appID: String, due: Date?) throws {
        guard ServerSyncPolicy.validID(appID) else { throw MobileAPIError.invalidResponse }
        let plan = try due.map { try ServerRenewalPlan.make(appID: appID, due: $0) }
        try journal().setRenewal(appID: appID, plan: plan)
    }
    func trackedJobs(appID: String) throws -> [ServerJobRecord] {
        try journal().orderedRecords().filter { $0.appID == appID }
    }
    func serverJobRecords(expectedEpoch: UUID) throws -> [ServerJobRecord] {
        guard expectedEpoch == sessionEpoch, catalog != nil else { throw MobileAPIError.needsLogin }
        return try journal().orderedRecords()
    }
    func unresolvedServerJobs(expectedEpoch: UUID) throws -> [ServerJobRecord] {
        guard expectedEpoch == sessionEpoch, catalog != nil else { throw MobileAPIError.needsLogin }
        return try journal().unresolvedRecords()
    }
    func recoverJob(_ record: ServerJobRecord, expectedEpoch: UUID? = nil) async throws -> MobileJobDetail {
        let epoch = sessionEpoch
        guard expectedEpoch == nil || expectedEpoch == epoch, catalog != nil else { throw MobileAPIError.needsLogin }
        guard !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        let store = try journal()
        let detail = try await fetchJobDetail(jobID: record.id, expectedEpoch: epoch)
        guard epoch == sessionEpoch, !Task.isCancelled, !mutationInProgress, !authenticating else { throw MobileAPIError.invalidResponse }
        try store.reconcile(record, id: detail.id, appID: detail.appId, profileID: detail.profileId, state: detail.status)
        jobJournalRevision = UUID()
        return detail
    }
    /// Historical navigation may outlive the displayed journal snapshot. Re-read
    /// the same immutable request identity and never substitute another job.
    func refreshTrackedJob(_ reference: ServerJobRecord, expectedEpoch: UUID) async throws -> MobileJobDetail {
        guard expectedEpoch == sessionEpoch, catalog != nil else { throw MobileAPIError.needsLogin }
        let records = try journal().orderedRecords()
        guard let latest = records.first(where: { $0.id == reference.id }),
              latest.appID == reference.appID, latest.profileID == reference.profileID,
              latest.created == reference.created else { throw MobileAPIError.invalidResponse }
        return try await recoverJob(latest, expectedEpoch: expectedEpoch)
    }
    // Explicit user action only after reviewing server job list; not an auto retry.
    func abandonUnknown(_ record: ServerJobRecord) throws {
        guard catalog != nil, !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        try journal().abandon(record)
        jobJournalRevision = UUID()
    }
    func transferFraction(kind: ServerArtifactKind, id: String) -> Double? { transferProgress[kind.rawValue + ":" + id] }
    private enum ServerTransferLimit: LocalizedError {
        case cacheFull
        var errorDescription: String? { "未完成下载缓存超过 8 GiB，请先清理缓存或完成其他下载。" }
    }
    private static func partialCacheBytes(_ root: URL, excluding: URL) throws -> Int64 {
        let fm = FileManager.default
        guard let iterator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey], options: []) else { return 0 }
        var total: Int64 = 0
        for case let url as URL in iterator {
            if url == excluding { iterator.skipDescendants(); continue }
            let attrs = try url.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            if attrs.isSymbolicLink == true { iterator.skipDescendants(); continue }
            if attrs.isRegularFile == true { total += Int64(attrs.fileSize ?? 0) }
        }
        return total
    }
    func clearPartialDownloads() throws {
        guard activeArtifactKeys.isEmpty else { throw MobileAPIError.mutationInProgress }
        let root = try FileManager.default.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true).appendingPathComponent("IPASignerTransfers", isDirectory: true)
        if FileManager.default.fileExists(atPath: root.path) { try FileManager.default.removeItem(at: root) }
    }


    private func metadataStore() throws -> ModeMetadataStore {
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return ModeMetadataStore(directory: root.appendingPathComponent("ServerMetadata", isDirectory: true))
    }
    var serverScope: String? {
        origin.map { SHA256.hash(data: Data($0.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined() }
    }
    private func adoptCatalog(_ value: MobileCatalog) {
        catalog = value
        let snapshot = ServerCatalogSnapshot(fetchedAt: Date(), apps: value.apps.map {
            .init(id: $0.id, title: $0.title, bundleID: $0.bundleId, version: $0.version)
        }, profiles: value.profiles.map {
            .init(id: $0.id, name: $0.name, bundlePattern: $0.bundlePattern, type: $0.profileType)
        }, jobs: value.jobs.map {
            .init(id: $0.id, title: $0.title, bundleID: $0.bundleId, status: $0.status, createdAt: $0.createdAt, finishedAt: $0.finishedAt)
        })
        lastSnapshot = snapshot
        if let scope = serverScope {
            do {
                let store = try metadataStore()
                let merged = try store.merged(snapshot, scope: scope)
                try store.save(merged, scope: scope); lastSnapshot = merged; snapshotWarning = nil
            } catch { snapshotWarning = "服务器已同步，但本地摘要保存失败；原历史未覆盖。" }
        }
    }
    init(portal: PortalController) { self.portal = portal }
    func disconnect() {
        origin = nil; sessionEpoch = UUID(); syncCache = nil; catalog = nil; lastSnapshot = nil; snapshotWarning = nil; downloadHistoryWarning = nil; errorMessage = nil
    }
    func configure(_ server: URL) {
        guard origin != server else { return }
        origin = server
        sessionEpoch = UUID()
        downloadHistoryWarning = nil
        syncCache = nil
        catalog = nil
        lastSnapshot = nil; snapshotWarning = nil
        if let scope = serverScope {
            do { lastSnapshot = try metadataStore().load(scope: scope) }
            catch { snapshotWarning = "本地服务器摘要不可读取；原数据未删除。" }
        }
        errorMessage = nil
    }

    private func fetchCatalog() async throws -> MobileCatalog {
        let (data, _) = try await send(path: "/api/mobile/v1/catalog")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let payload = try decoder.decode(MobileCatalog.self, from: data)
        if let contract = payload.apiContract, !contract.compatible { throw MobileAPIError.incompatibleAPI }
        guard payload.schema == 2,
              payload.profileMatching == "HINT_ONLY_SERVER_AUTHORIZATION_REQUIRED" else {
            throw MobileAPIError.invalidResponse
        }
        return payload
    }

    func fetchJobDetail(jobID: String, expectedEpoch: UUID? = nil) async throws -> MobileJobDetail {
        guard jobID.range(of: "^[0-9a-f]{32}$", options: .regularExpression) != nil else {
            throw MobileAPIError.invalidResponse
        }
        let (data, _) = try await send(path: "/api/mobile/v1/jobs/\(jobID)", expectedEpoch: expectedEpoch)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let detail = try decoder.decode(MobileJobDetail.self, from: data)
        guard detail.schema == 1, detail.id == jobID, detail.logsHidden else {
            throw MobileAPIError.invalidResponse
        }
        // Never use a stale catalog link or an arbitrary server-supplied URL.
        if let path = detail.installPath {
            guard detail.status == "succeeded", detail.artifactPresent,
                  path.range(of: "^/install/[A-Za-z0-9_-]{20,100}$", options: .regularExpression) != nil else {
                throw MobileAPIError.invalidResponse
            }
        }
        return detail
    }

    private struct JobCancelReceipt: Decodable { let id: String; let status: String }
    func cancelQueuedJob(id: String, expectedEpoch: UUID) async throws -> MobileJobDetail {
        guard ServerSyncPolicy.validID(id), expectedEpoch == sessionEpoch, !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        let fresh = try await fetchCatalog()
        guard expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        let (data, _) = try await send(path: "/api/mobile/v1/jobs/\(id)/cancel", method: "POST", body: Data("approve=yes".utf8), csrf: fresh.csrfToken, preserveCatalogOnRejection: true, expectedEpoch: expectedEpoch)
        let receipt = try JSONDecoder().decode(JobCancelReceipt.self, from: data)
        guard receipt.id == id, receipt.status == "cancelled", expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidResponse }
        if let store = try? journal(), let records = try? store.load(), records.contains(where: { $0.id == id }) {
            if (try? store.update(id: id, state: "cancelled")) != nil { jobJournalRevision = UUID() }
        }
        let detail = try await fetchJobDetail(jobID: id, expectedEpoch: expectedEpoch)
        if let updated = try? await fetchCatalog(), expectedEpoch == sessionEpoch { adoptCatalog(updated) }
        return detail
    }

    func fetchAppleAccounts() async throws -> AppleAccountInventory {
        let (data, _) = try await send(path: "/api/mobile/v1/apple-accounts")
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let payload = try decoder.decode(AppleAccountInventory.self, from: data)
        guard payload.schema == 1 && payload.readOnly && !payload.renewalOperationEnabled else {
            throw MobileAPIError.invalidResponse
        }
        return payload
    }

    func fetchAppleProfilePlan(accountAlias: String, bundleID: String) async throws -> AppleProfilePlan {
        guard !accountAlias.isEmpty, !bundleID.isEmpty,
              bundleID.range(of: "^[A-Za-z0-9][A-Za-z0-9.-]{2,199}$", options: .regularExpression) != nil
        else { throw MobileAPIError.invalidResponse }
        var query = URLComponents()
        query.path = "/api/mobile/v1/apple-profile-plan"
        query.queryItems = [URLQueryItem(name: "alias", value: accountAlias),
                            URLQueryItem(name: "bundle_id", value: bundleID)]
        guard let path = query.string else { throw MobileAPIError.invalidResponse }
        let (data, _) = try await send(path: path)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let plan = try decoder.decode(AppleProfilePlan.self, from: data)
        guard plan.schema == 1, plan.accountAlias == accountAlias,
              plan.bundleId == bundleID, !plan.automaticRenewal else {
            throw MobileAPIError.invalidResponse
        }
        return plan
    }

    func fetchAppleRenewalReview(accountAlias: String, bundleIDs: [String]) async throws -> AppleRenewalReview {
        guard !accountAlias.isEmpty, (1...8).contains(bundleIDs.count),
              bundleIDs.count == Set(bundleIDs).count,
              bundleIDs.allSatisfy({ $0.range(of: "^[A-Za-z0-9][A-Za-z0-9.-]{2,199}$",
                                               options: .regularExpression) != nil && !$0.contains("..") }) else {
            throw MobileAPIError.invalidResponse
        }
        var query = URLComponents()
        query.path = "/api/mobile/v1/apple-renewal-review"
        query.queryItems = [URLQueryItem(name: "alias", value: accountAlias)]
            + bundleIDs.map { URLQueryItem(name: "bundle_id", value: $0) }
        guard let path = query.string else { throw MobileAPIError.invalidResponse }
        let (data, _) = try await send(path: path)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        let plan = try decoder.decode(AppleRenewalReview.self, from: data)
        guard plan.schema == 1, plan.accountAlias == accountAlias,
              plan.componentCount == bundleIDs.count,
              plan.components.count == bundleIDs.count,
              Set(plan.components.map(\.bundleId)) == Set(bundleIDs),
              (1...7).contains(plan.nextReviewInDays), !plan.autoRenewalPerformed,
              !plan.appleApiWritePerformed else { throw MobileAPIError.invalidResponse }
        return plan
    }

    private struct SessionChallenge: Decodable { let authenticated: Bool; let csrfToken: String; let apiContract: MobileAPIContract? }
    private struct SessionReceipt: Decodable { let authenticated: Bool; let error: String? }
    func loginNative(username: String, password: String, otp: String = "") async throws {
        guard !authenticating, !mutationInProgress, !isLoading else { throw MobileAPIError.mutationInProgress }
        guard !username.isEmpty, !password.isEmpty else { throw MobileAPIError.needsLogin }
        guard let base = origin, portal.server == base else { throw MobileAPIError.invalidServer }
        authenticating = true; defer { authenticating = false }
        sessionEpoch = UUID(); catalog = nil; syncCache = nil; downloadHistoryWarning = nil
        let epoch = sessionEpoch
        let (challenge, _) = try await send(path: "/api/mobile/v1/session", sessionChallenge: true, expectedEpoch: epoch)
        guard epoch == sessionEpoch, origin == base, portal.server == base, !Task.isCancelled else { throw MobileAPIError.invalidServer }
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let challengeValue = try decoder.decode(SessionChallenge.self, from: challenge)
        if let contract = challengeValue.apiContract, !contract.compatible { throw MobileAPIError.incompatibleAPI }
        let csrf = challengeValue.csrfToken
        var form = URLComponents()
        form.queryItems = [.init(name: "username", value: username), .init(name: "password", value: password), .init(name: "otp", value: otp)]
        let (data, _) = try await send(path: "/api/mobile/v1/session/login", method: "POST", body: Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8), csrf: csrf, expectedEpoch: epoch)
        let result = try JSONDecoder().decode(SessionReceipt.self, from: data)
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        if result.error == "TOTP_REQUIRED" { throw MobileAPIError.twoFactorRequired }
        guard result.authenticated else { throw MobileAPIError.needsLogin }
        let fresh = try await fetchCatalog()
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        adoptCatalog(fresh); errorMessage = nil
    }
    func logoutNative() async throws {
        guard !authenticating, !mutationInProgress, !isLoading, let catalog else { throw MobileAPIError.needsLogin }
        authenticating = true; defer { authenticating = false }
        let epoch = sessionEpoch
        let (data, _) = try await send(path: "/api/mobile/v1/session/logout", method: "POST", body: Data(), csrf: catalog.csrfToken)
        guard try !JSONDecoder().decode(SessionReceipt.self, from: data).authenticated, epoch == sessionEpoch else { throw MobileAPIError.invalidResponse }
        self.catalog = nil; syncCache = nil; sessionEpoch = UUID(); downloadHistoryWarning = nil; errorMessage = "已退出服务器登录。"
    }

    func refresh() async {
        guard !isLoading, !authenticating else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }
        let epoch = sessionEpoch
        do {
            let fresh = try await fetchCatalog()
            if epoch == sessionEpoch, !Task.isCancelled {
                let old = Dictionary((catalog?.jobs ?? []).map { ($0.id, $0.status) }, uniquingKeysWith: { first, _ in first })
                let ended = fresh.jobs.filter { ["succeeded", "failed"].contains($0.status) && ["queued", "running", "pending_review"].contains(old[$0.id] ?? "") }.count
                adoptCatalog(fresh)
                await MobilePushCoordinator.shared.sync(client: self)
                if epoch == sessionEpoch && !Task.isCancelled && ended > 0 && BarkNotifications.wantsForeground() {
                    let backgroundBark = try? await barkStatus()
                    // Prefer one authoritative channel. Unknown readiness cannot prove
                    // that a second notification will not duplicate the server event.
                    if epoch == sessionEpoch && !Task.isCancelled && backgroundBark?.ready == false {
                        await BarkNotifications.notifyForeground(count: ended)
                    }
                }
            }
        } catch {
            if epoch == sessionEpoch, !Task.isCancelled { catalog = nil; errorMessage = error.localizedDescription }
        }
    }

    /// A form redirect is NEVER a successful signing receipt. Confirm the new
    /// job by fetching the authoritative server catalog after the POST.
    /// The job may subsequently fail; this only establishes queue acceptance.
    func submitSign(appID: String, profileID: String,
                    choices: MobileSigningChoices = MobileSigningChoices()) async throws -> MobileJobItem {
        guard !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        guard let previous = catalog, !previous.csrfToken.isEmpty else { throw MobileAPIError.needsLogin }
        guard let app = previous.apps.first(where: { $0.id == appID }) else {
            throw MobileAPIError.invalidResponse
        }
        guard !app.requiresComponentReview else { throw MobileAPIError.componentReviewRequired }
        guard app.candidate(profileID: profileID) != nil else { throw MobileAPIError.noProfileCandidate }
        let epoch = sessionEpoch
        let known = Set(previous.jobs.map(\.id))
        let pairs = try choices.formItems(
            appID: appID, profileID: profileID, csrf: previous.csrfToken,
            availablePluginIDs: Set((app.boundPlugins ?? []).map(\.id)),
            extensionCount: app.extensionCount)
        var components = URLComponents()
        components.queryItems = pairs
        let body = components.percentEncodedQuery?.data(using: .utf8) ?? Data()
        _ = try await send(path: "/api/mobile/v1/jobs/sign", method: "POST", body: body, csrf: previous.csrfToken)
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        let updated = try await fetchCatalog()
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        adoptCatalog(updated)
        let added = updated.jobs.filter {
            !known.contains($0.id) && $0.appId == appID && $0.profileId == profileID
        }
        guard added.count == 1, let receipt = added.first else { throw MobileAPIError.jobNotObserved }
        return receipt
    }

    /// Explicit self-app preset; only the integrated HF16 backend may advertise it.
    /// A catalog hint is not authorization; do not bypass server checks.
    func submitOwnPreset(appID: String) async throws -> MobileJobItem {
        guard !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        guard let previous = catalog, !previous.csrfToken.isEmpty,
              let app = previous.apps.first(where: { $0.id == appID }),
              app.supportsOwnPreset else { throw MobileAPIError.componentReviewRequired }
        let epoch = sessionEpoch
        let known = Set(previous.jobs.map(\.id))
        let possibleProfiles = Set(app.candidateProfiles.filter { $0.hint == "EXACT_ID_HINT" }.map(\.id))
        guard !possibleProfiles.isEmpty else { throw MobileAPIError.noProfileCandidate }
        var components = URLComponents()
        components.queryItems = try MobileSigningChoices.ownPresetItems(appID: appID, csrf: previous.csrfToken)
        let body = components.percentEncodedQuery?.data(using: .utf8) ?? Data()
        _ = try await send(path: "/api/mobile/v1/jobs/sign", method: "POST", body: body, csrf: previous.csrfToken)
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        let updated = try await fetchCatalog()
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        adoptCatalog(updated)
        let added = updated.jobs.filter { !known.contains($0.id) && $0.appId == appID && possibleProfiles.contains($0.profileId) }
        guard added.count == 1, let receipt = added.first else { throw MobileAPIError.jobNotObserved }
        return receipt
    }

    /// Stream an IPA via the platform's existing /apps/upload handler. Multipart
    /// bytes are staged on disk, not loaded into RAM; the source stays immutable.
    @discardableResult
    func uploadOriginalIPA(_ file: URL, expectedEpoch: UUID? = nil) async throws -> MobileAppItem {
        let epoch = expectedEpoch ?? sessionEpoch
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        guard !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        guard file.pathExtension.lowercased() == "ipa" else { throw VaultError.unsupported }
        if catalog == nil { await refresh() }
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        guard let previous = catalog, !previous.csrfToken.isEmpty else { throw MobileAPIError.needsLogin }
        let knownApps = Set(previous.apps.map(\.id))
        let (_, sha256) = try await uploadIPAFile(file, path: "/api/mobile/v1/apps/upload", field: "ipa_files", epoch: epoch)
        let updated = try await fetchCatalog()
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        adoptCatalog(updated)
        let receipts = updated.apps.filter { !knownApps.contains($0.id) && $0.sha256 == sha256 }
        guard receipts.count == 1, let receipt = receipts.first else {
            throw MobileAPIError.uploadNotObserved
        }
        return receipt
    }

    struct ExternalImportReceipt: Decodable { let id: String; let sha256: String; let state: String }
    func uploadExternalIPA(_ file: URL) async throws -> ExternalImportReceipt {
        guard !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        guard file.pathExtension.lowercased() == "ipa", catalog != nil else { throw MobileAPIError.needsLogin }
        let epoch = sessionEpoch
        let (data, digest) = try await uploadIPAFile(file, path: "/api/mobile/v1/external-signed", field: "ipa", epoch: epoch)
        let receipt = try JSONDecoder().decode(ExternalImportReceipt.self, from: data)
        guard epoch == sessionEpoch, ServerSyncPolicy.validID(receipt.id), receipt.sha256 == digest,
              ["IMPORTED_UNVERIFIED", "EXISTING_UNVERIFIED"].contains(receipt.state) else { throw MobileAPIError.uploadNotObserved }
        return receipt
    }
    private func uploadIPAFile(_ file: URL, path: String, field: String, epoch: UUID, allowedExtensions: Set<String> = ["ipa"], maximumBytes: Int64? = nil, preserveCatalogOnRejection: Bool = false) async throws -> (Data, String) {
        let values = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false, let sourceSize = values.fileSize,
              sourceSize > 0, Int64(sourceSize) <= (maximumBytes ?? DocumentVault.maximumSize), allowedExtensions.contains(file.pathExtension.lowercased()) else { throw VaultError.unsafeSource }
        guard let csrf = catalog?.csrfToken, !csrf.isEmpty,
              let base = origin,
              let target = URL(string: path, relativeTo: base)?.absoluteURL,
              ServerAddress.sameOrigin(target, as: base) else { throw MobileAPIError.needsLogin }
        let scoped = try await requestCookies(target: target, origin: base, epoch: epoch)
        let cleanFilename = file.lastPathComponent.map { char -> Character in
            (char.isASCII && (char.isLetter || char.isNumber || "._-".contains(char))) ? char : "_"
        }
        let name = String(cleanFilename)
        guard allowedExtensions.contains((name as NSString).pathExtension.lowercased()), name.utf8.count <= 180 else { throw VaultError.invalidName }
        let boundary = "IPASignerMobile" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".multipart")
        _ = FileManager.default.createFile(atPath: temp.path, contents: nil)
        defer { try? FileManager.default.removeItem(at: temp) }
        let output = try FileHandle(forWritingTo: temp)
        var uploadedDigest = SHA256()
        var stagedSize: Int64 = 0
        do {
            let first = "--\(boundary)\r\nContent-Disposition: form-data; name=\"\(field)\"; filename=\"\(name)\"\r\nContent-Type: application/octet-stream\r\n\r\n"
            try output.write(contentsOf: Data(first.utf8))
            let input = try FileHandle(forReadingFrom: file)
            defer { try? input.close() }
            while true {
                let bytes = try input.read(upToCount: 1024 * 1024) ?? Data()
                if bytes.isEmpty { break }
                stagedSize += Int64(bytes.count)
                guard stagedSize <= Int64(sourceSize) else { throw VaultError.unsafeSource }
                uploadedDigest.update(data: bytes)
                try output.write(contentsOf: bytes)
            }
            guard stagedSize == Int64(sourceSize) else { throw VaultError.unsafeSource }
            try output.write(contentsOf: Data("\r\n--\(boundary)--\r\n".utf8))
            try output.close()
        } catch {
            try? output.close()
            throw error
        }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false
        config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config,
                                 delegate: SameOriginRedirectGuard(origin: base), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: target)
        req.httpMethod = "POST"
        req.timeoutInterval = 3600
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        req.setValue(csrf, forHTTPHeaderField: "X-CSRFToken")
        req.setValue(base.absoluteString, forHTTPHeaderField: "Referer")
        req.setValue(scoped.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        try Task.checkCancellation()
        guard epoch == sessionEpoch, origin == base, portal.server == base else { throw MobileAPIError.invalidServer }
        let (responseData, response) = try await session.upload(for: req, fromFile: temp)
        guard let http = response as? HTTPURLResponse else { throw MobileAPIError.invalidResponse }
        try await consume(http, target: target, origin: base, epoch: epoch, method: "POST", preserveCatalogOnRejection: preserveCatalogOnRejection)
        let sha256 = uploadedDigest.finalize().map { String(format: "%02x", $0) }.joined()
        guard responseData.count < 4_000_000 else { throw MobileAPIError.invalidResponse }
        return (responseData, sha256)
    }

    func syncConfiguration() async throws -> ServerSyncConfiguration {
        let epoch = sessionEpoch
        let revision = syncCache?.revision ?? ""
        let path = "/api/mobile/v1/sync/config" + (revision.isEmpty ? "" : "?revision=" + revision)
        let (data, _) = try await send(path: path)
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        if let unchanged = try? JSONDecoder().decode(ServerSyncUnchanged.self, from: data),
           unchanged.unchanged, unchanged.schema == 1, unchanged.authority == "SERVER",
           let cached = syncCache, cached.revision == unchanged.revision { return cached }
        let value = try JSONDecoder().decode(ServerSyncConfiguration.self, from: data)
        guard value.schema == 1, value.authority == "SERVER",
              Set(value.profiles.map(\.id)).count == value.profiles.count,
              value.revision?.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { throw MobileAPIError.invalidResponse }
        syncCache = value
        return value
    }

    var signingSessionEpoch: UUID { sessionEpoch }
    func savedSigningSchemes(bundleID: String, expectedEpoch: UUID) throws -> SavedSigningSchemeStore {
        guard expectedEpoch == sessionEpoch, catalog != nil, let origin, portal.server == origin else { throw MobileAPIError.needsLogin }
        return try SavedSigningSchemeStore(server: origin, bundleID: bundleID)
    }
    var hasMutationInProgress: Bool { mutationInProgress }

    struct ServerBarkStatus: Decodable { let ready: Bool; let mode: String }
    func barkStatus() async throws -> ServerBarkStatus {
        let (data, _) = try await send(path: "/api/mobile/v1/push/bark-status", preserveCatalogOnRejection: true)
        return try JSONDecoder().decode(ServerBarkStatus.self, from: data)
    }

    func pushStatus(deviceID: String) async throws -> MobilePushStatus {
        guard ServerSyncPolicy.validID(deviceID) else { throw MobileAPIError.invalidResponse }
        let (data, _) = try await send(path: "/api/mobile/v1/push/\(deviceID)", preserveCatalogOnRejection: true)
        return try JSONDecoder().decode(MobilePushStatus.self, from: data)
    }

    func updatePush(deviceID: String, token: String?) async throws -> MobilePushStatus {
        guard ServerSyncPolicy.validID(deviceID), let catalog else { throw MobileAPIError.needsLogin }
        let epoch = sessionEpoch
        var form = URLComponents()
        form.queryItems = [.init(name: "action", value: token == nil ? "disable" : "enable")]
        if let token { form.queryItems?.append(.init(name: "token", value: token)) }
        let (data, response) = try await send(path: "/api/mobile/v1/push/\(deviceID)", method: "POST", body: Data((form.percentEncodedQuery ?? "").utf8), csrf: catalog.csrfToken, preserveCatalogOnRejection: true)
        guard epoch == sessionEpoch, response.statusCode == 200 else { throw MobileAPIError.serverRejected }
        return try JSONDecoder().decode(MobilePushStatus.self, from: data)
    }

    func serverRenewals(appID: String) async throws -> ServerRenewalList {
        guard ServerSyncPolicy.validID(appID) else { throw MobileAPIError.invalidResponse }
        let (data, _) = try await send(path: "/api/mobile/v1/renewal/\(appID)")
        let result = try JSONDecoder().decode(ServerRenewalList.self, from: data)
        guard result.plans.allSatisfy({ $0.app_id == appID && ServerSyncPolicy.validID($0.id) && ServerSyncPolicy.validID($0.profile_id) }) else { throw MobileAPIError.invalidResponse }
        return result
    }

    func scheduleServerRenewal(appID: String, profileID: String, due: Date) async throws -> String {
        guard ServerSyncPolicy.validID(appID), ServerSyncPolicy.validID(profileID), !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        let epoch = sessionEpoch
        let catalog = try await fetchCatalog()
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        var form = URLComponents()
        form.queryItems = [.init(name: "csrf_token", value: catalog.csrfToken), .init(name: "approve", value: "yes"), .init(name: "profile_id", value: profileID), .init(name: "due_at", value: String(Int64(due.timeIntervalSince1970)))]
        let (data, response) = try await send(path: "/api/mobile/v1/renewal/\(appID)", method: "POST", body: Data((form.percentEncodedQuery ?? "").utf8), csrf: catalog.csrfToken)
        let result = try JSONDecoder().decode(ServerRenewalReceipt.self, from: data)
        guard epoch == sessionEpoch, response.statusCode == 201, ServerSyncPolicy.validID(result.id), result.profile_id == profileID else { throw MobileAPIError.invalidResponse }
        return result.id
    }

    func cancelServerRenewal(id: String) async throws {
        guard ServerSyncPolicy.validID(id), !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        let epoch = sessionEpoch
        let catalog = try await fetchCatalog()
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        let (data, response) = try await send(path: "/api/mobile/v1/renewal/cancel/\(id)", method: "POST", body: Data(), csrf: catalog.csrfToken)
        let result = try JSONDecoder().decode(ServerRenewalReceipt.self, from: data)
        guard epoch == sessionEpoch, response.statusCode == 200, result.id == id, result.state == "cancelled" else { throw MobileAPIError.invalidResponse }
    }

    func createServerConfiguration(name: String, password: String, certificate: Data, main: Data, extensions: [Data], replaces: String?, revision: String?) async throws -> ServerConfigurationReceipt {
        guard !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        let epoch = sessionEpoch
        let catalog = try await fetchCatalog()
        guard epoch == sessionEpoch, origin?.scheme == "https" else { throw MobileAPIError.invalidServer }
        let body = try ServerConfigurationBody.make(name:name,password:password,certificate:certificate,main:main,extensions:extensions,replaces:replaces,revision:revision)
        let (data,response) = try await send(path:"/api/mobile/v1/profile-configurations",method:"POST",body:body.data,csrf:catalog.csrfToken,contentType:body.contentType)
        let receipt = try JSONDecoder().decode(ServerConfigurationReceipt.self,from:data)
        guard epoch == sessionEpoch, response.statusCode == 201, receipt.state == "CREATED", ServerSyncPolicy.validID(receipt.profile_id),
              receipt.profile_id != replaces, receipt.extension_count == extensions.count, receipt.replaces == replaces else { throw MobileAPIError.invalidResponse }
        syncCache = nil
        return receipt
    }

    func serverActivity() async throws -> [ServerActivityItem] {
        let (data,_) = try await send(path:"/api/mobile/v1/activity")
        let feed = try JSONDecoder().decode(ServerActivityFeed.self,from:data)
        guard feed.items.count <= 50, feed.items.allSatisfy({ ServerSyncPolicy.validID($0.id) && ServerSyncPolicy.validID($0.app_id) && ["succeeded","failed","pending_review"].contains($0.status) }) else { throw MobileAPIError.invalidResponse }
        return feed.items
    }

    func rescheduleServerRenewal(id: String, due: Date) async throws {
        guard ServerSyncPolicy.validID(id), !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        let epoch = sessionEpoch
        let catalog = try await fetchCatalog()
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        var form = URLComponents()
        form.queryItems = [.init(name:"approve",value:"yes"),.init(name:"due_at",value:String(Int64(due.timeIntervalSince1970)))]
        let (data,response) = try await send(path:"/api/mobile/v1/renewal/reschedule/\(id)",method:"POST",body:Data((form.percentEncodedQuery ?? "").utf8),csrf:catalog.csrfToken)
        let value = try JSONDecoder().decode(ServerRenewalReceipt.self,from:data)
        guard epoch == sessionEpoch, response.statusCode == 200, value.id == id, value.state == "scheduled" else { throw MobileAPIError.invalidResponse }
    }

    func webhookStatus(expectedEpoch: UUID) async throws -> ServerWebhookStatus {
        guard expectedEpoch == sessionEpoch, apiContract?.supports("signed_webhook_status") == true else { throw MobileAPIError.invalidResponse }
        let (data, _) = try await send(path:"/api/mobile/v1/webhook/status",preserveCatalogOnRejection:true,expectedEpoch:expectedEpoch)
        let value = try JSONDecoder().decode(ServerWebhookStatus.self,from:data)
        guard expectedEpoch == sessionEpoch, value.schema == 1, value.deliveries.count <= 100 else { throw MobileAPIError.invalidResponse }
        return value
    }

    func operationAudit(before: Int64?, action: String, expectedEpoch: UUID) async throws -> ServerAuditPage {
        guard expectedEpoch == sessionEpoch, before.map({ $0 > 0 }) ?? true, action.isEmpty || action.range(of: "^[A-Z_]{1,40}$", options: .regularExpression) != nil else { throw MobileAPIError.invalidResponse }
        var query = URLComponents(); query.path = "/api/mobile/v1/audit"
        query.queryItems = [URLQueryItem(name: "action", value: action)] + (before.map { [URLQueryItem(name: "before", value: String($0))] } ?? [])
        guard let path = query.string else { throw MobileAPIError.invalidResponse }
        let (data, _) = try await send(path: path, preserveCatalogOnRejection: true, expectedEpoch: expectedEpoch)
        let page = try JSONDecoder().decode(ServerAuditPage.self, from: data)
        guard expectedEpoch == sessionEpoch, page.schema == 1, page.events.count <= 100, page.events.allSatisfy({ row in row.seq > 0 && (before.map { cursor in row.seq < cursor } ?? true) }), page.next_before.map({ next in before.map { next < $0 } ?? (next > 0) }) ?? true else { throw MobileAPIError.invalidResponse }
        return page
    }

    func profileHealth(profileID: String, expectedEpoch: UUID) async throws -> ServerProfileHealth {
        guard ServerSyncPolicy.validID(profileID), expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidResponse }
        let (data, _) = try await send(path: "/api/mobile/v1/profile-health/" + profileID, preserveCatalogOnRejection: true, expectedEpoch: expectedEpoch)
        let value = try JSONDecoder().decode(ServerProfileHealth.self, from: data)
        guard expectedEpoch == sessionEpoch, value.schema == 1, value.profile_id == profileID, value.revocation == "NOT_CHECKED", value.authority == "LOCAL_BYTES_ONLY_SERVER_PREFLIGHT_REQUIRED" else { throw MobileAPIError.invalidResponse }
        return value
    }

    func scheduleRenewalBatch(targets: [RenewalBatchTarget], due: Date, expectedEpoch: UUID) async throws -> RenewalBatchReceipt {
        guard expectedEpoch == sessionEpoch, (1...10).contains(targets.count), Set(targets.map(\.app_id)).count == targets.count, targets.allSatisfy({ ServerSyncPolicy.validID($0.app_id) && ServerSyncPolicy.validID($0.profile_id) }), !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        let fresh = try await fetchCatalog()
        guard expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        struct Body: Encodable { let approve: String; let due_at: Int64; let items: [RenewalBatchTarget] }
        let body = try JSONEncoder().encode(Body(approve: "yes", due_at: Int64(due.timeIntervalSince1970), items: targets))
        let (data,response) = try await send(path: "/api/mobile/v1/renewal/batch", method: "POST", body: body, csrf: fresh.csrfToken, contentType: "application/json", preserveCatalogOnRejection: true, expectedEpoch: expectedEpoch)
        let result = try JSONDecoder().decode(RenewalBatchReceipt.self, from: data)
        guard expectedEpoch == sessionEpoch, response.statusCode == 201, result.matches(targets) else { throw MobileAPIError.invalidResponse }
        return result
    }

    func profileMaintenanceState(profileID: String, expectedEpoch: UUID? = nil) async throws -> ProfileMaintenanceState {
        let epoch = expectedEpoch ?? sessionEpoch
        guard ServerSyncPolicy.validID(profileID), epoch == sessionEpoch else { throw MobileAPIError.invalidResponse }
        let (data, _) = try await send(path: "/api/mobile/v1/profile-maintenance/\(profileID)", preserveCatalogOnRejection: true, expectedEpoch: epoch)
        let state = try JSONDecoder().decode(ProfileMaintenanceState.self, from: data)
        guard epoch == sessionEpoch, state.profile_id == profileID, state.revision.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else { throw MobileAPIError.invalidResponse }
        return state
    }

    func replaceServerProfiles(profileID: String, revision: String, uploads: [String: Data], expectedEpoch: UUID? = nil) async throws -> ProfileMaintenanceReceipt {
        let epoch = expectedEpoch ?? sessionEpoch
        guard ServerSyncPolicy.validID(profileID), epoch == sessionEpoch, !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        let catalog = try await fetchCatalog()
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        let body = try ProfileUploadBody.make(revision: revision, uploads: uploads)
        let (data, response) = try await send(path: "/api/mobile/v1/profile-maintenance/\(profileID)", method: "POST", body: body.data, csrf: catalog.csrfToken, contentType: body.contentType, preserveCatalogOnRejection: true, expectedEpoch: epoch)
        let value = try JSONDecoder().decode(ProfileMaintenanceReceipt.self, from: data)
        guard epoch == sessionEpoch, response.statusCode == 200, value.state == "UPDATED", value.profile_id == profileID, Set(value.updated) == Set(uploads.keys) else { throw MobileAPIError.invalidResponse }
        syncCache = nil
        return value
    }

    func versionHistory(appID: String, after: String? = nil, expectedEpoch: UUID? = nil) async throws -> ServerVersionHistory {
        guard ServerSyncPolicy.validID(appID), after.map(ServerSyncPolicy.validID) ?? true else { throw MobileAPIError.invalidResponse }
        let (data, _) = try await send(path: "/api/mobile/v1/version-history/\(appID)" + (after.map { "?after=" + $0 } ?? ""), expectedEpoch: expectedEpoch)
        let result = try JSONDecoder().decode(ServerVersionHistory.self, from: data)
        guard result.app_id == appID, result.sources.allSatisfy({ ServerSyncPolicy.validID($0.id) }),
              Set(result.sources.map(\.id)).count == result.sources.count,
              Set(result.jobs.map(\.id)).count == result.jobs.count,
              result.jobs.allSatisfy({ ServerSyncPolicy.validID($0.id) && ServerSyncPolicy.validID($0.app_id) }) else { throw MobileAPIError.invalidResponse }
        return result
    }

    func syncPlan(appID: String, profileID: String? = nil, expectedEpoch: UUID? = nil) async throws -> ServerSigningPlan {
        guard ServerSyncPolicy.validID(appID), profileID.map(ServerSyncPolicy.validID) ?? true else { throw MobileAPIError.invalidResponse }
        let path = "/api/mobile/v1/sync/plan/\(appID)" + (profileID.map { "?profile_id=" + $0 } ?? "")
        let (data, _) = try await send(path: path, expectedEpoch: expectedEpoch)
        let result = try JSONDecoder().decode(ServerSigningPlan.self, from: data)
        guard result.app_id == appID, result.authorization == "SERVER_PREFLIGHT_ON_SUBMISSION" else { throw MobileAPIError.invalidResponse }
        return result
    }

    func originalMetadata(id: String, archive: Bool? = nil, rename: String? = nil, expectedEpoch: UUID? = nil) async throws -> OriginalFileState {
        guard ServerSyncPolicy.validID(id), archive == nil || rename == nil, expectedEpoch == nil || expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidResponse }
        let epoch = sessionEpoch
        let path = "/api/mobile/v1/sync/original/" + id
        let data: Data
        if archive != nil || rename != nil {
            guard !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
            mutationInProgress = true; defer { mutationInProgress = false }
            let catalog = try await fetchCatalog()
            guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
            var form = URLComponents()
            form.queryItems = [.init(name: "approve", value: "yes"), .init(name: "action", value: rename != nil ? "rename" : (archive == true ? "archive" : "restore"))]
            if let rename { form.queryItems?.append(.init(name: "name", value: rename)) }
            let body = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
            (data, _) = try await send(path: path, method: "POST", body: body, csrf: catalog.csrfToken, preserveCatalogOnRejection: true, expectedEpoch: epoch)
        } else { (data, _) = try await send(path: path, preserveCatalogOnRejection: true, expectedEpoch: epoch) }
        let result = try JSONDecoder().decode(OriginalFileState.self, from: data)
        guard epoch == sessionEpoch, result.id == id, ["AVAILABLE", "ARCHIVED", "MISSING", "CONFLICT"].contains(result.state) else { throw MobileAPIError.invalidResponse }
        if rename != nil, result.original_name == nil { throw MobileAPIError.invalidResponse }
        return result
    }
    func originalState(id: String, archive: Bool? = nil) async throws -> String {
        return try await originalMetadata(id: id, archive: archive).state
    }

    func syncLibrary(kind: ServerArtifactKind, after: String? = nil, search: String = "", filter: ServerLibraryFilter? = nil, liveOnly: Bool = true, expectedEpoch: UUID? = nil) async throws -> ServerLibraryPage {
        if let after, !ServerSyncPolicy.validID(after) { throw MobileAPIError.invalidResponse }
        var query = URLComponents(); query.path = "/api/mobile/v1/sync/library"
        query.queryItems = [URLQueryItem(name: "kind", value: kind.rawValue), URLQueryItem(name: "q", value: String(search.prefix(120))), URLQueryItem(name: "live_only", value: liveOnly ? "1" : "0")] + (after.map { [URLQueryItem(name: "after", value: $0)] } ?? [])
        if let filter {
            guard apiContract?.supports("library_filters_v1") == true else { throw MobileAPIError.invalidResponse }
            query.queryItems = (query.queryItems ?? []) + filter.queryItems
        }
        guard let path = query.string else { throw MobileAPIError.invalidResponse }
        let (data, _) = try await send(path: path, preserveCatalogOnRejection: true, expectedEpoch: expectedEpoch)
        let result = try JSONDecoder().decode(ServerLibraryPage.self, from: data)
        guard expectedEpoch == nil || expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        if filter != nil && result.filtered != true { throw MobileAPIError.invalidResponse }
        guard result.kind == kind.rawValue, result.items.allSatisfy({ ServerSyncPolicy.validID($0.id) }),
              result.next_cursor.map({ ServerSyncPolicy.validID($0) && $0 != after }) ?? true else { throw MobileAPIError.invalidResponse }
        return result
    }

    /// Resolve a historical task's precise original ID using the existing HF24
    /// library endpoint. Include missing/archived records for a clear recovery
    /// status; never substitute a similarly named version.
    func originalLibraryItem(id: String, expectedEpoch: UUID) async throws -> ServerLibraryItem? {
        guard ServerSyncPolicy.validID(id), expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidResponse }
        let page = try await syncLibrary(kind: .original, after: ServerLibraryLookup.predecessor(of: id), liveOnly: false, expectedEpoch: expectedEpoch)
        guard expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        let matches = page.items.filter { $0.id == id }
        guard matches.count <= 1 else { throw MobileAPIError.invalidResponse }
        return ServerLibraryLookup.exact(id, in: page.items)
    }

    private struct ExternalCopyReceipt: Decodable { let id: String; let title: String; let bundle_id: String; let version: String; let state: String }
    func externalToOriginal(id: String, expectedEpoch: UUID) async throws -> ServerLibraryItem {
        guard ServerSyncPolicy.validID(id), expectedEpoch == sessionEpoch, !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        let fresh = try await fetchCatalog()
        guard expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        let (data, _) = try await send(path: "/api/mobile/v1/external-signed/\(id)/copy-to-original", method: "POST", body: Data("approve=yes".utf8), csrf: fresh.csrfToken, preserveCatalogOnRejection: true, expectedEpoch: expectedEpoch)
        let result = try JSONDecoder().decode(ExternalCopyReceipt.self, from: data)
        guard expectedEpoch == sessionEpoch, ServerSyncPolicy.validID(result.id), ["EXISTING_ORIGINAL", "COPIED_TO_ORIGINAL"].contains(result.state) else { throw MobileAPIError.invalidResponse }
        return ServerLibraryItem(id: result.id, title: result.title, bundle_id: result.bundle_id, version: result.version)
    }

    func retentionPreview(days:Int,keep:Int,expectedEpoch:UUID) async throws -> ServerRetentionPreview {
        guard expectedEpoch == sessionEpoch, [30,90,180,365].contains(days), (1...5).contains(keep), apiContract?.supports("retention_preview_v1") == true else { throw MobileAPIError.invalidResponse }
        let (data,_) = try await send(path:"/api/mobile/v1/sync/retention-preview?days=\(days)&keep=\(keep)",preserveCatalogOnRejection:true,expectedEpoch:expectedEpoch)
        let value=try JSONDecoder().decode(ServerRetentionPreview.self,from:data)
        guard expectedEpoch == sessionEpoch, value.schema == 1, value.days == days, value.keep == keep, value.policy == "PREVIEW_ARCHIVED_ORIGINAL_ONLY", value.candidates.count <= 100, value.candidates.allSatisfy({ ServerSyncPolicy.validID($0.id) && $0.file_state == "ARCHIVED" }) else { throw MobileAPIError.invalidResponse }
        return value
    }

    func storageSummary(expectedEpoch: UUID) async throws -> ServerStorageSummary {
        guard expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        let (data, _) = try await send(path: "/api/mobile/v1/sync/storage", expectedEpoch: expectedEpoch)
        let result = try JSONDecoder().decode(ServerStorageSummary.self, from: data)
        guard expectedEpoch == sessionEpoch, result.schema == 1,
              result.duplicate_evidence == "RECORDED_SHA256_AND_CURRENT_SIZE_NOT_REHASHED" else { throw MobileAPIError.invalidResponse }
        return result
    }

    private struct ArtifactDeleteReceipt: Decodable { let id: String; let kind: String; let state: String }
    func deleteServerArtifact(kind: ServerArtifactKind, id: String, expectedEpoch: UUID) async throws {
        guard ServerSyncPolicy.validID(id), expectedEpoch == sessionEpoch, !mutationInProgress, !authenticating, !activeArtifactKeys.contains(kind.rawValue + ":" + id) else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        let fresh = try await fetchCatalog()
        guard expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        let (data, _) = try await send(path: "/api/mobile/v1/sync/delete/\(kind.rawValue)/\(id)", method: "POST", body: Data("approve=yes".utf8), csrf: fresh.csrfToken, preserveCatalogOnRejection: true, expectedEpoch: expectedEpoch)
        let result = try JSONDecoder().decode(ArtifactDeleteReceipt.self, from: data)
        guard expectedEpoch == sessionEpoch, result.id == id, result.kind == kind.rawValue, result.state == "DELETED" else { throw MobileAPIError.invalidResponse }
        syncCache = nil
        libraryRevision = UUID()
        if let updated = try? await fetchCatalog(), expectedEpoch == sessionEpoch { adoptCatalog(updated) }
    }

    func signingDylibs(appID: String, expectedEpoch: UUID) async throws -> SigningDylibList {
        guard ServerSyncPolicy.validID(appID), expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        let (data, _) = try await send(path: "/api/mobile/v1/sync/dylibs/" + appID, preserveCatalogOnRejection: true, expectedEpoch: expectedEpoch)
        let value = try JSONDecoder().decode(SigningDylibList.self, from: data)
        guard expectedEpoch == sessionEpoch, value.app_id == appID, value.items.count <= 300 else { throw MobileAPIError.invalidResponse }
        return value
    }

    func appPluginSelection(appID: String, expectedEpoch: UUID) async throws -> ServerPluginSelection {
        guard ServerSyncPolicy.validID(appID), expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        let (data, _) = try await send(path: "/api/mobile/v1/sync/plugins/" + appID, preserveCatalogOnRejection: true, expectedEpoch: expectedEpoch)
        let value = try JSONDecoder().decode(ServerPluginSelection.self, from: data)
        guard expectedEpoch == sessionEpoch, value.app_id == appID else { throw MobileAPIError.invalidResponse }
        return value
    }

    func uploadServerPlugin(_ file: URL, appID: String, expectedEpoch: UUID) async throws -> ServerPluginUploadReceipt {
        guard ServerSyncPolicy.validID(appID), expectedEpoch == sessionEpoch, apiContract?.supports("plugin_upload_v1") == true, !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        let (data, digest) = try await uploadIPAFile(file, path: "/api/mobile/v1/sync/plugins/" + appID + "/upload", field: "plugin", epoch: expectedEpoch, allowedExtensions: ["dylib","zip"], maximumBytes: 256 * 1024 * 1024, preserveCatalogOnRejection: true)
        let result = try JSONDecoder().decode(ServerPluginUploadReceipt.self, from: data)
        guard expectedEpoch == sessionEpoch, result.matches(appID: appID, digest: digest) else { throw MobileAPIError.uploadNotObserved }
        syncCache = nil
        return result
    }

    func updateAppPluginSelection(appID: String, revision: String, selected: [String], expectedEpoch: UUID) async throws -> ServerPluginSelection {
        guard ServerSyncPolicy.validID(appID), expectedEpoch == sessionEpoch, !mutationInProgress, !authenticating,
              revision.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil, selected.count <= 20,
              Set(selected).count == selected.count, selected.allSatisfy({ $0.range(of: "^[A-Za-z0-9_-]{1,128}$", options: .regularExpression) != nil }) else { throw MobileAPIError.invalidResponse }
        mutationInProgress = true; defer { mutationInProgress = false }
        let fresh = try await fetchCatalog()
        guard expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        var form = URLComponents()
        form.queryItems = [.init(name: "approve", value: "yes"), .init(name: "selection_present", value: "1"), .init(name: "revision", value: revision)] + selected.map { .init(name: "plugin_ids", value: $0) }
        let body = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let (data, _) = try await send(path: "/api/mobile/v1/sync/plugins/" + appID, method: "POST", body: body, csrf: fresh.csrfToken, preserveCatalogOnRejection: true, expectedEpoch: expectedEpoch)
        let value = try JSONDecoder().decode(ServerPluginSelection.self, from: data)
        guard expectedEpoch == sessionEpoch, value.app_id == appID, Set(value.bound_ids) == Set(selected) else { throw MobileAPIError.invalidResponse }
        syncCache = nil
        return value
    }

    // Use the same Web POST and server-chosen exact profile. The plan is a
    // preview, not permission: HF16 repeats all component checks on submission.
    func submitServerPreset(appID: String, profileID: String, review: ServerSigningReview, batchReview: ServerBatchExpectation? = nil) async throws -> ServerSignReceipt {
        guard !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        let epoch = sessionEpoch
        let plan = try await syncPlan(appID: appID, profileID: profileID, expectedEpoch: epoch)
        guard epoch == sessionEpoch, plan.state == "AUTO_PROFILE_SELECTED", let profile = plan.profile,
              ServerSyncPolicy.validID(profile.id), profile.id == profileID else { throw MobileAPIError.noProfileCandidate }
        guard review.matches(plan) else { throw MobileAPIError.reviewChanged }
        if let review = batchReview {
            guard review.family != "manual", review.matches(source: plan.source_bundle_id, target: plan.target_bundle_id, family: plan.family, extensions: plan.source_extensions) else { throw MobileAPIError.invalidResponse }
        }
        return try await submitTracked(appID: appID, profileID: profile.id, options: [], epoch: epoch)
    }

    func submitManualServer(appID: String, profileID: String, choices: ServerManualChoices, review: ServerSigningReview, batchReview: ServerBatchExpectation? = nil) async throws -> ServerSignReceipt {
        guard !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        let epoch = sessionEpoch
        let plan = try await syncPlan(appID: appID, expectedEpoch: epoch)
        guard epoch == sessionEpoch, plan.family == "manual", ServerSyncPolicy.validID(profileID) else { throw MobileAPIError.invalidResponse }
        let configuration = try await syncConfiguration()
        guard epoch == sessionEpoch, let selectedProfile = configuration.profiles.first(where: { $0.id == profileID }) else { throw MobileAPIError.noProfileCandidate }
        guard review.profile.id == profileID, review.matches(plan, configuration: configuration) else { throw MobileAPIError.reviewChanged }
        if let review = batchReview {
            guard review.isSimpleManual, plan.state == "WEB_MANUAL",
                  review.matches(source: plan.source_bundle_id, target: plan.target_bundle_id, family: plan.family, extensions: plan.source_extensions),
                  ServerBatchSigningPolicy.profileCovers(selectedProfile.bundle_pattern, bundleID: review.sourceBundleID) else { throw MobileAPIError.noProfileCandidate }
        } else {
            if choices.groupSigning && plan.capabilities?["group_sign"] != true { throw MobileAPIError.invalidResponse }
            if choices.vpnRebundle && plan.capabilities?["vpn_rebundle"] != true { throw MobileAPIError.invalidResponse }
            if choices.vpnMinimal && plan.capabilities?["vpn_minimal"] != true { throw MobileAPIError.invalidResponse }
        }
        let fields = try (batchReview == nil ? choices : ServerManualChoices()).fields(hasExtensions: !plan.source_extensions.isEmpty)
        return try await submitTracked(appID: appID, profileID: profileID, options: fields, epoch: epoch)
    }

    private func submitTracked(appID: String, profileID: String, options: [URLQueryItem], epoch: UUID) async throws -> ServerSignReceipt {
        let before = try await fetchCatalog()
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        let store = try journal()
        let record = try store.begin(appID: appID, profileID: profileID)
        defer { if epoch == sessionEpoch { jobJournalRevision = UUID() } }
        var form = URLComponents()
        form.queryItems = [.init(name: "app_id", value: appID), .init(name: "profile_id", value: profileID),
                           .init(name: "csrf_token", value: before.csrfToken), .init(name: "mobile_job_id", value: record.id)] + options
        let body = Data((form.percentEncodedQuery ?? "").replacingOccurrences(of: "+", with: "%2B").utf8)
        let (data, response) = try await send(path: "/api/mobile/v1/jobs/sign", method: "POST", body: body, csrf: before.csrfToken, receipt: true)
        guard epoch == sessionEpoch, response.statusCode == 202 else { throw MobileAPIError.jobNotObserved }
        let result = try JSONDecoder().decode(ServerSignReceipt.self, from: data)
        guard result.app_id == appID, result.id == record.id, result.profile_id == profileID, result.status == "queued" else { throw MobileAPIError.jobNotObserved }
        try store.update(id: record.id, state: result.status, profileID: result.profile_id)
        return result
    }

    func saveExtensionBindings(appID: String, profileID: String, bindings: [String: String], review: ServerSigningReview) async throws {
        guard !mutationInProgress, !authenticating else { throw MobileAPIError.mutationInProgress }
        mutationInProgress = true; defer { mutationInProgress = false }
        let epoch = sessionEpoch
        let plan = try await syncPlan(appID: appID, expectedEpoch: epoch)
        guard epoch == sessionEpoch, plan.family == "manual", review.profile.id == profileID else { throw MobileAPIError.reviewChanged }
        let config = try await syncConfiguration()
        guard review.matches(plan, configuration: config) else { throw MobileAPIError.reviewChanged }
        guard epoch == sessionEpoch, let profile = config.profiles.first(where: { $0.id == profileID }),
              Set(bindings.keys).isSubset(of: Set(plan.source_extensions)),
              Set(bindings.values).count == bindings.count,
              Set(bindings.values).isSubset(of: Set(profile.extensions.map(\.id))) else { throw MobileAPIError.invalidResponse }
        let catalog = try await fetchCatalog()
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        var form = URLComponents()
        form.queryItems = [.init(name: "profile_id", value: profileID), .init(name: "csrf_token", value: catalog.csrfToken)] + bindings.sorted(by: { $0.key < $1.key }).map { .init(name: "extension_" + $0.key, value: $0.value) }
        let (data, response) = try await send(path: "/api/mobile/v1/apps/\(appID)/permissions", method: "POST", body: Data((form.percentEncodedQuery ?? "").utf8), csrf: catalog.csrfToken, receipt: true)
        let result = try JSONDecoder().decode(ServerBindingReceipt.self, from: data)
        guard epoch == sessionEpoch, response.statusCode == 200, result.app_id == appID, result.profile_id == profileID, result.bindings == bindings else { throw MobileAPIError.invalidResponse }
        syncCache = nil
    }

    // File download is disk-backed. Never expose install token, P12 or Profile
    // files as downloads; only the explicitly authenticated artifact endpoint.
    func serverInstallURL(jobID: String, expectedEpoch: UUID) async throws -> URL? {
        guard expectedEpoch == sessionEpoch, catalog != nil, !Task.isCancelled else { throw MobileAPIError.invalidServer }
        let detail = try await fetchJobDetail(jobID: jobID, expectedEpoch: expectedEpoch)
        guard expectedEpoch == sessionEpoch, catalog != nil, !Task.isCancelled, let base = origin else { throw MobileAPIError.invalidServer }
        guard detail.status == "succeeded", detail.artifactPresent, let path = detail.installPath,
              path.range(of: "^/install/[A-Za-z0-9_-]{20,100}$", options: .regularExpression) != nil,
              let manifest = URL(string: path + "/manifest.plist", relativeTo: base)?.absoluteURL else { return nil }
        var parts = URLComponents(); parts.scheme = "itms-services"; parts.host = ""
        parts.queryItems = [.init(name: "action", value: "download-manifest"), .init(name: "url", value: manifest.absoluteString)]
        guard let target = parts.url, ServerAddress.trustedInstallURL(target, server: base) else { return nil }
        return target
    }

    private func downloadJournal() throws -> ServerDownloadJournal {
        guard let origin else { throw MobileAPIError.invalidServer }
        let scope = SHA256.hash(data: Data(origin.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        let directory = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        return ServerDownloadJournal(file: directory.appendingPathComponent("ServerDownloads", isDirectory: true).appendingPathComponent(scope + ".json"), scope: scope)
    }
    private func downloadPlanStore(expectedEpoch: UUID) throws -> ServerDownloadPlan.Store {
        guard expectedEpoch == sessionEpoch, catalog != nil else { throw MobileAPIError.needsLogin }
        let journal = try downloadJournal()
        let dir = journal.file.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("ServerDownloadPlans", isDirectory: true)
        return .init(file: dir.appendingPathComponent(journal.scope + ".json"), scope: journal.scope)
    }
    func downloadPlans(expectedEpoch: UUID) throws -> [ServerDownloadPlan] {
        try downloadPlanStore(expectedEpoch: expectedEpoch).load()
    }
    func saveDownloadPlan(_ plan: ServerDownloadPlan, expectedEpoch: UUID) throws {
        try downloadPlanStore(expectedEpoch: expectedEpoch).create(plan)
    }
    func markDownloadPlan(_ plan: ServerDownloadPlan, id: String, expectedEpoch: UUID) throws -> ServerDownloadPlan {
        try downloadPlanStore(expectedEpoch: expectedEpoch).mark(plan, id: id)
    }
    func discardUnusedDownloadPlan(_ plan: ServerDownloadPlan, expectedEpoch: UUID) throws {
        let store = try downloadPlanStore(expectedEpoch: expectedEpoch)
        try store.discardUnused(plan, records: downloadRecords(expectedEpoch: expectedEpoch))
    }
    func verifyDownloadPlan(_ plan: ServerDownloadPlan, expectedEpoch: UUID) throws {
        _ = try downloadPlanStore(expectedEpoch: expectedEpoch).exact(plan)
    }
    /// Explicit metadata refresh only; no artifact transfer or mutation.
    func reviewDownloadPlan(_ plan: ServerDownloadPlan, expectedEpoch: UUID) async throws -> [ServerLibraryItem] {
        let store = try downloadPlanStore(expectedEpoch: expectedEpoch)
        _ = try store.exact(plan)
        guard let kind = ServerArtifactKind(rawValue: plan.kind) else { throw MobileAPIError.invalidResponse }
        let ids = try plan.recoveryIDs(records: downloadRecords(expectedEpoch: expectedEpoch))
        var items: [ServerLibraryItem] = []
        for id in ids {
            let page = try await syncLibrary(kind: kind, after: ServerLibraryLookup.predecessor(of: id), liveOnly: true, expectedEpoch: expectedEpoch)
            guard expectedEpoch == sessionEpoch, catalog != nil, !Task.isCancelled else { throw MobileAPIError.invalidServer }
            let matches = page.items.filter { $0.id == id }
            guard matches.count <= 1 else { throw MobileAPIError.invalidResponse }
            if let item = matches.first, kind != .original || !["MISSING", "CONFLICT"].contains(item.file_state ?? "") { items.append(item) }
        }
        _ = try store.exact(plan)
        guard expectedEpoch == sessionEpoch, catalog != nil, !Task.isCancelled,
              try plan.recoveryIDs(records: downloadRecords(expectedEpoch: expectedEpoch)) == ids else { throw MobileAPIError.invalidResponse }
        return items
    }
    func downloadRecords(expectedEpoch: UUID) throws -> [ServerDownloadRecord] {
        guard expectedEpoch == sessionEpoch, catalog != nil else { throw MobileAPIError.needsLogin }
        return try downloadJournal().load()
    }
    /// Resolve only the current library metadata of an exact persisted receipt.
    /// This is not a byte verification and does not start a transfer or task.
    func historicalLibraryItem(_ record: ServerDownloadRecord, expectedEpoch: UUID) async throws -> ServerLibraryItem? {
        guard expectedEpoch == sessionEpoch, catalog != nil, record.valid,
              let kind = ServerArtifactKind(rawValue: record.kind) else { throw MobileAPIError.invalidResponse }
        let store = try downloadJournal()
        _ = try store.exact(record)
        // The HF24 endpoint orders all three categories by ID. A predecessor
        // permits one bounded read even for the smallest possible ID.
        let page = try await syncLibrary(kind: kind, after: ServerLibraryLookup.predecessor(of: record.recordID),
                                         liveOnly: false, expectedEpoch: expectedEpoch)
        guard expectedEpoch == sessionEpoch, catalog != nil, !Task.isCancelled else { throw MobileAPIError.invalidServer }
        _ = try store.exact(record)
        let matches = page.items.filter { $0.id == record.recordID }
        guard matches.count <= 1 else { throw MobileAPIError.invalidResponse }
        return ServerLibraryLookup.exact(record.recordID, in: page.items)
    }
    /// A historical file is exposed only after an explicit current, authenticated
    /// HEAD of the exact server record and a fresh local digest comparison.
    func verifyHistoricalDownload(_ record: ServerDownloadRecord, vault: DocumentVault, expectedEpoch: UUID) async throws -> LocalFileDeletionApproval {
        guard expectedEpoch == sessionEpoch, catalog != nil, record.valid, record.state == .saved,
              let evidence = record.file, let kind = ServerArtifactKind(rawValue: record.kind) else { throw MobileAPIError.invalidResponse }
        let store = try downloadJournal()
        _ = try store.exact(record)
        let (_, head) = try await send(path: "/api/mobile/v1/sync/artifact/\(kind.rawValue)/\(record.recordID)", method: "HEAD", preserveCatalogOnRejection: true, expectedEpoch: expectedEpoch)
        guard expectedEpoch == sessionEpoch, catalog != nil, !Task.isCancelled,
              head.statusCode == 200, head.value(forHTTPHeaderField: "X-Artifact-SHA256") == evidence.sha256,
              head.value(forHTTPHeaderField: "ETag") == "\"" + evidence.sha256 + "\"",
              head.value(forHTTPHeaderField: "Content-Length").flatMap(UInt64.init) == evidence.size else { throw MobileAPIError.invalidResponse }
        vault.refresh()
        guard let approval = evidence.approval(directory: vault.directory) else { throw VaultError.unsafeSource }
        let ref = LocalDownloadedFileReference(id: record.artifactKey, approval: approval, classification: kind.vaultClassification)
        guard let file = vault.downloadedFile(ref, in: [ref]), try vault.sha256(file) == evidence.sha256,
              approval.unchanged else { throw VaultError.unsafeSource }
        _ = try store.exact(record)
        guard expectedEpoch == sessionEpoch, catalog != nil, !Task.isCancelled else { throw MobileAPIError.invalidServer }
        return approval
    }
    func retrieveArtifact(kind: ServerArtifactKind, id: String, vault: DocumentVault, batch: ServerDownloadRecord.BatchContext? = nil) async throws -> URL {
        guard catalog != nil, ServerSyncPolicy.validID(id), origin != nil else { throw MobileAPIError.invalidServer }
        guard activeArtifactKeys.isEmpty else { throw MobileAPIError.mutationInProgress }
        let epoch = sessionEpoch
        var durable: (ServerDownloadJournal, ServerDownloadRecord)?
        downloadHistoryWarning = nil
        do {
            let store = try downloadJournal()
            durable = (store, try store.begin(kind: kind.rawValue, recordID: id, batch: batch))
            downloadHistoryRevision = UUID()
        } catch { downloadHistoryWarning = "下载历史无法写入；仍可手动下载，原历史不会覆盖。" }
        do {
            let (url, digest, snapshot) = try await retrieveArtifactBytes(kind: kind, id: id, vault: vault)
            guard epoch == sessionEpoch, snapshot.unchanged else { throw MobileAPIError.invalidResponse }
            if epoch == sessionEpoch, catalog != nil, let (store, record) = durable {
                do {
                    try store.finish(record, state: .saved, evidence: .init(snapshot: snapshot, sha256: digest))
                } catch { downloadHistoryWarning = "文件已取回，但入库历史未确认；请从文件库核对。" }
                downloadHistoryRevision = UUID()
            }
            return url
        } catch {
            if epoch == sessionEpoch, !Task.isCancelled, !(error is CancellationError), catalog != nil, let (store, record) = durable {
                do { try store.finish(record, state: .failed) }
                catch { downloadHistoryWarning = "下载失败，历史结果未写入；原记录保留。" }
                downloadHistoryRevision = UUID()
            }
            throw error
        }
    }
    private func retrieveArtifactBytes(kind: ServerArtifactKind, id: String, vault: DocumentVault) async throws -> (URL, String, LocalFileDeletionApproval) {
        guard let base = origin, ServerSyncPolicy.validID(id),
              let target = URL(string: "/api/mobile/v1/sync/artifact/\(kind.rawValue)/\(id)", relativeTo: base)?.absoluteURL,
              ServerAddress.sameOrigin(target, as: base) else { throw MobileAPIError.invalidServer }
        let epoch = sessionEpoch
        let key = SHA256.hash(data: Data(target.absoluteString.utf8)).map { String(format: "%02x", $0) }.joined()
        guard activeArtifactKeys.isEmpty, activeArtifactKeys.insert(key).inserted else { throw MobileAPIError.mutationInProgress }
        let progressKey = kind.rawValue + ":" + id
        transferProgress[progressKey] = 0
        defer { activeArtifactKeys.remove(key); transferProgress.removeValue(forKey: progressKey) }
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldSetCookies = false; config.httpCookieAcceptPolicy = .never
        config.timeoutIntervalForResource = 3600
        let session = URLSession(configuration: config, delegate: SameOriginRedirectGuard(origin: base), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        func request(_ method: String) async throws -> URLRequest {
            let cookies = try await requestCookies(target: target, origin: base, epoch: epoch)
            var req = URLRequest(url: target); req.timeoutInterval = 3600; req.httpMethod = method
            req.setValue(cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
            req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            return req
        }
        let (_, metadata) = try await session.data(for: try await request("HEAD"))
        guard let head = metadata as? HTTPURLResponse else { throw MobileAPIError.invalidResponse }
        try await consume(head, target: target, origin: base, epoch: epoch, method: "HEAD")
        guard head.statusCode == 200, let hash = head.value(forHTTPHeaderField: "X-Artifact-SHA256"),
              hash.range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil,
              head.value(forHTTPHeaderField: "ETag") == "\"" + hash + "\"",
              let length = head.value(forHTTPHeaderField: "Content-Length"), let total = Int64(length),
              total > 0, total <= DocumentVault.maximumSize else { throw MobileAPIError.invalidResponse }
        let name = kind.rawValue + "-" + id + "-" + String(key.prefix(16)) + ".ipa"
        let classification = kind == .external ? "server-external-signed" : (kind == .signed ? "server-signed" : "server-original")
        let existing = vault.directory.appendingPathComponent(name)
        let legacy = vault.directory.appendingPathComponent(kind.rawValue + "-" + id + ".ipa")
        guard let revisionName = ServerArtifactLocalPolicy.revisionName(canonical: name, digest: hash) else { throw MobileAPIError.invalidResponse }
        let revision = vault.directory.appendingPathComponent(revisionName)
        vault.refresh()
        for cached in vault.files where cached.url == existing || cached.url == legacy || cached.url == revision {
            if let snapshot = LocalFileDeletionApproval.capture(cached.url),
               (try? vault.sha256(cached)) == hash, snapshot.unchanged, snapshot.size == UInt64(total) {
                vault.classify(cached, as: classification); return (cached.url, hash, snapshot)
            }
        }
        let fm = FileManager.default
        let root = try fm.url(for: .cachesDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("IPASignerTransfers", isDirectory: true).appendingPathComponent(key, isDirectory: true)
        try fm.createDirectory(at: root, withIntermediateDirectories: true)
        // A new remote content revision never appends to an old partial file.
        for old in try fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) where old.lastPathComponent != hash {
            try fm.removeItem(at: old)
        }
        let work = root.appendingPathComponent(hash, isDirectory: true)
        let cacheRoot = root.deletingLastPathComponent()
        let used = try Self.partialCacheBytes(cacheRoot, excluding: work)
        guard used <= 8 * 1024 * 1024 * 1024 - total else { throw ServerTransferLimit.cacheFull }

        try fm.createDirectory(at: work, withIntermediateDirectories: true)
        let named = work.appendingPathComponent(name)
        if !fm.fileExists(atPath: named.path) {
            guard fm.createFile(atPath: named.path, contents: nil, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]) else { throw MobileAPIError.invalidResponse }
        }
        let attrs = try named.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink == false, let bytes = attrs.fileSize, Int64(bytes) <= total else { throw MobileAPIError.invalidResponse }
        var offset = Int64(bytes)
        transferProgress[progressKey] = Double(offset) / Double(total)
        let handle = try FileHandle(forWritingTo: named)
        defer { try? handle.close() }
        while offset < total {
            try Task.checkCancellation()
            let end = min(total - 1, offset + 32 * 1024 * 1024 - 1)
            var req = try await request("GET")
            req.setValue("bytes=\(offset)-\(end)", forHTTPHeaderField: "Range")
            req.setValue("\"" + hash + "\"", forHTTPHeaderField: "If-Match")
            let (file, response) = try await session.download(for: req)
            defer { try? fm.removeItem(at: file) }
            guard let http = response as? HTTPURLResponse else { throw MobileAPIError.invalidResponse }
            try await consume(http, target: target, origin: base, epoch: epoch, method: "GET")
            guard http.statusCode == 206, http.value(forHTTPHeaderField: "X-Artifact-SHA256") == hash,
                  http.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(end)/\(total)",
                  let size = try file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  Int64(size) == end - offset + 1 else { throw MobileAPIError.invalidResponse }
            let data = try Data(contentsOf: file)
            do {
                try handle.seek(toOffset: UInt64(offset)); try handle.write(contentsOf: data); try handle.synchronize()
            } catch { try? handle.truncate(atOffset: UInt64(offset)); throw error }
            offset = end + 1
            transferProgress[progressKey] = Double(offset) / Double(total)
        }
        try handle.close()
        guard epoch == sessionEpoch, try vault.sha256(VaultFile(url: named)) == hash else {
            try? fm.removeItem(at: work); throw MobileAPIError.invalidResponse
        }
        // The partial file keeps its stable path across app versions. If a
        // different revision already occupies the canonical local name, publish
        // the verified bytes under a deterministic alternate name. No overwrite.
        let destination = fm.fileExists(atPath: existing.path) ? revisionName : name
        let result = try vault.importFile(named, destinationName: destination)
        vault.classify(VaultFile(url: result), as: classification)
        guard let snapshot = LocalFileDeletionApproval.capture(result), snapshot.size == UInt64(total),
              try vault.sha256(VaultFile(url: result)) == hash, snapshot.unchanged else { throw VaultError.unsafeSource }
        try? fm.removeItem(at: root)
        return (result, hash, snapshot)
    }

    private func send(path: String, method: String = "GET", body: Data? = nil,
                      csrf: String? = nil, receipt: Bool = false, contentType: String = "application/x-www-form-urlencoded; charset=utf-8", preserveCatalogOnRejection: Bool = false, sessionChallenge: Bool = false, expectedEpoch: UUID? = nil) async throws -> (Data, HTTPURLResponse) {
        guard expectedEpoch == nil || expectedEpoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        try Task.checkCancellation()
        guard let base = origin, path.hasPrefix("/"), !path.hasPrefix("//"),
              let target = URL(string: path, relativeTo: base)?.absoluteURL,
              ServerAddress.sameOrigin(target, as: base) else { throw MobileAPIError.invalidServer }
        let epoch = sessionEpoch
        let applicable = try await requestCookies(target: target, origin: base, epoch: epoch, allowEmpty: sessionChallenge && path == "/api/mobile/v1/session" && method == "GET")
        guard epoch == sessionEpoch, origin == base, portal.server == base else { throw MobileAPIError.invalidServer }
        try Task.checkCancellation()
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let guardDelegate = SameOriginRedirectGuard(origin: base)
        let session = URLSession(configuration: configuration, delegate: guardDelegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        var req = URLRequest(url: target)
        req.httpMethod = method
        req.timeoutInterval = 40
        req.setValue(applicable.map { "\($0.name)=\($0.value)" }.joined(separator: "; "), forHTTPHeaderField: "Cookie")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue("no-store", forHTTPHeaderField: "Cache-Control")
        if let body {
            req.httpBody = body
            req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        }
        if let csrf { req.setValue(csrf, forHTTPHeaderField: "X-CSRFToken"); req.setValue(base.absoluteString, forHTTPHeaderField: "Referer") }
        if receipt { req.setValue("1", forHTTPHeaderField: "X-IPASigner-Mobile-Receipt") }
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw MobileAPIError.invalidResponse }
        try await consume(http, target: target, origin: base, epoch: epoch, method: method, preserveCatalogOnRejection: preserveCatalogOnRejection)
        guard data.count < 4_000_000 else { throw MobileAPIError.serverRejected }
        return (data, http)
    }

    private func requestCookies(target: URL, origin base: URL, epoch: UUID, allowEmpty: Bool = false) async throws -> [HTTPCookie] {
        let cookies = await withCheckedContinuation { continuation in
            portal.cookieStore.getAllCookies {
                continuation.resume(returning: $0)
            }
        }
        guard epoch == sessionEpoch, origin == base, portal.server == base else { throw MobileAPIError.invalidServer }
        let scoped = cookies.filter { MobileSessionPolicy.applicable($0, target: target, origin: base) }
            .sorted { $0.path.count > $1.path.count }
        guard allowEmpty || !scoped.isEmpty else { catalog = nil; throw MobileAPIError.needsLogin }
        return scoped
    }

    private func consume(_ http: HTTPURLResponse, target: URL, origin base: URL, epoch: UUID, method: String, preserveCatalogOnRejection: Bool = false) async throws {
        guard epoch == sessionEpoch, origin == base, portal.server == base,
              let responseURL = http.url, ServerAddress.sameOrigin(responseURL, as: base) else { throw MobileAPIError.invalidServer }
        let fields = http.allHeaderFields.reduce(into: [String: String]()) { result, entry in
            if let key = entry.key as? String, let value = entry.value as? String { result[key] = value }
        }
        let store = portal.cookieStore
        for cookie in HTTPCookie.cookies(withResponseHeaderFields: fields, for: responseURL)
            where MobileSessionPolicy.exactSecureCookie(cookie, origin: base) {
            guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
            if let expiry = cookie.expiresDate, expiry <= Date() {
                await withCheckedContinuation { continuation in store.delete(cookie) { continuation.resume() } }
            } else {
                await withCheckedContinuation { continuation in store.setCookie(cookie) { continuation.resume() } }
            }
        }
        guard epoch == sessionEpoch else { throw MobileAPIError.invalidServer }
        switch MobileSessionPolicy.outcome(status: http.statusCode, location: http.value(forHTTPHeaderField: "Location"), target: target, origin: base, method: method, contentType: http.value(forHTTPHeaderField: "Content-Type") ?? "") {
        case .accepted: return
        case .needsLogin: catalog = nil; throw MobileAPIError.needsLogin
        case .rejected: if !preserveCatalogOnRejection { catalog = nil }; throw MobileAPIError.serverRejected
        }
    }

}

struct NativeDashboardView: View {
    @ObservedObject var client: MobileAPIClient
    @ObservedObject var portal: PortalController
    let onLogin: () -> Void
    @ObservedObject private var deviceInstaller = LocalDeviceInstaller.shared
    @ObservedObject var vault: DocumentVault
    @State private var selectedIDs = Set<String>()
    @State private var searchText = ""
    @State private var profileID = ""
    @State private var selectedPluginIDs = Set<String>()
    @State private var displayName = ""
    @State private var minimumIOS = ""
    @State private var submitting = false
    @State private var banner: String?
    @AppStorage("ipa.pinned-apps.v1") private var pinnedData = Data()
    private var pins: PinnedApplications { (try? PinnedApplications.decode(pinnedData)) ?? PinnedApplications() }
    private func togglePin(_ bundle: String) {
        guard let scope = client.serverScope, client.catalog != nil else { return }
        do { var value = try PinnedApplications.decode(pinnedData); try value.toggle(bundle, scope: scope); pinnedData = try JSONEncoder().encode(value) }
        catch { banner = error.localizedDescription }
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("IPA SIGNER").font(.caption.weight(.semibold)).tracking(2)
                            Text("签名工作台").font(.title2.weight(.bold))
                            Text("服务器 · 应用与签名任务").font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 8)
                        Image(systemName: "signature").font(.system(size: 30, weight: .medium))
                    }
                    if let catalog = client.catalog {
                        HStack(spacing: 12) {
                            dashboardMetric("应用版本", value: catalog.apps.count)
                            dashboardMetric("签名配置", value: catalog.profiles.count)
                            dashboardMetric("任务记录", value: catalog.jobs.count)
                        }
                    } else {
                        if let snapshot = client.lastSnapshot {
                            HStack(spacing: 12) {
                                dashboardMetric("应用版本", value: snapshot.apps.count)
                                dashboardMetric("签名配置", value: snapshot.profiles.count)
                                dashboardMetric("任务记录", value: snapshot.jobs.count)
                            }
                            Text("上次同步 · 只读").font(.caption)
                        } else { Text("尚未同步服务器数据").font(.subheadline) }
                    }
                }
                .foregroundStyle(.primary)
                .padding(20)
                .frame(maxWidth: .infinity, alignment: .leading)
                .signerHero()
                .accessibilityElement(children: .combine)
                .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                .listRowBackground(Color.clear)
            }
            Section("快捷操作") {
                NavigationLink {
                    ServerTaskCenterView(client: client, vault: vault, portal: portal, sourceEpoch: client.signingSessionEpoch)
                } label: {
                    SignerSettingsRow(title: "签名任务工作台", symbol: "list.bullet.rectangle.portrait", color: .blue, subtitle: "批量签名 · 下载 · 安装 · 任务状态")
                }.disabled(client.catalog == nil)
                NavigationLink {
                    ServerSyncView(client: client, vault: vault, portal: portal)
                } label: {
                    SignerActionLabel(title: "应用库与签名配置", systemImage: "square.stack.3d.up")
                }
                NavigationLink {
                    ServerActivityView(client: client, vault: vault, sourceEpoch: client.signingSessionEpoch)
                } label: {
                    SignerActionLabel(title: "签名活动", systemImage: "clock.arrow.circlepath")
                }
                Button { Task { await client.refresh() } } label: {
                    SignerActionLabel(title: "刷新服务器数据", systemImage: "arrow.clockwise")
                }.disabled(client.isLoading)
                if let snapshot = client.lastSnapshot {
                    NavigationLink("历史摘要（包含已观察的旧任务）") { ServerSnapshotView(snapshot: snapshot) }
                }
                if client.isLoading { ProgressView("正在同步应用库…") }
                if let error = client.errorMessage {
                    Text(error).foregroundStyle(.orange).font(.footnote)
                    Button(signerTitle: "登录服务器", action: onLogin)
                }
            }
            if let warning = client.snapshotWarning { Section { Text(warning).font(.caption).foregroundStyle(.orange) } }
            if client.catalog == nil, let snapshot = client.lastSnapshot {
                Section("上次同步 · 只读") {
                    Text(snapshot.fetchedAt.formatted(date: .abbreviated, time: .shortened)).font(.caption)
                    NavigationLink("查看已缓存应用、配置与任务") { ServerSnapshotView(snapshot: snapshot) }
                    Text("需要重新连接并取得当前授权才能签名、上传或安装。").font(.caption).foregroundStyle(.secondary)
                }
            }
            if let catalog = client.catalog {
                Section("设备管理 / JIT") {
                    NavigationLink("电脑助手配对与 JIT 只读预检") {
                        DevicePairingView()
                    }
                    Text("不申请系统级配对权限，不绕过 Developer Mode 或调试器授权。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Section("Apple 开发者账户") {
                    NavigationLink("查看 API 账户、证书与 Profile 到期情况") {
                        AppleAccountsView(client: client)
                    }
                    Text("只读检查；不传 Apple ID 密码，不自动续签或吊销证书。")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Section("应用版本") {
                    NavigationLink("读取配对设备已安装版本") { LocalDeviceAppsView(vault: vault) }
                    if let snapshot = deviceInstaller.catalog, snapshot.pairingID == deviceInstaller.selected {
                        Text("安装状态来自所选配对设备快照：" + snapshot.observedAt.formatted(date:.abbreviated,time:.shortened)).font(.caption).foregroundStyle(.secondary)
                    }
                    ForEach(visibleAppGroups(catalog.apps)) { group in
                        NavigationLink {
                            ServerVersionHistoryView(app: versionHistoryItem(group.representative), client: client, vault: vault, sourceEpoch: client.signingSessionEpoch)
                        } label: {
                            groupedAppLabel(group)
                        }.contextMenu {
                            if let bundle = group.bundleID {
                                Button { togglePin(bundle) } label: { SignerActionLabel(title: pins.contains(bundle, scope: client.serverScope) ? "取消置顶" : "置顶应用", systemImage: "pin") }
                            }
                        }
                    }
                }
                Section("最近任务") {
                    ForEach(visibleJobs(catalog.jobs)) { job in
                        NavigationLink {
                            NativeJobDetailView(job: job, client: client, vault: vault, sourceEpoch: client.signingSessionEpoch)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text(job.title).font(.subheadline.bold())
                                    Spacer()
                                    SigningStatusChip(status: job.status)
                                }
                                Text(job.bundleId).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                if let banner { Section { Text(banner).font(.footnote).foregroundStyle(.secondary) } }
            }
        }
        .navigationTitle("应用")
        .searchable(text: $searchText, prompt: "应用、Bundle ID、版本、任务 ID")
        .task { if client.catalog == nil { await client.refresh() } }
        .onChange(of: client.catalog?.profiles.count ?? 0) { _ in
            if profileID.isEmpty, client.catalog?.profiles.count == 1 {
                profileID = client.catalog?.profiles.first?.id ?? ""
            }
        }
    }

    private func versionHistoryItem(_ app: MobileAppItem) -> ServerLibraryItem {
        ServerLibraryItem(id:app.id,title:app.title,bundle_id:app.bundleId,version:app.version)
    }
    private func groupedAppLabel(_ group: ApplicationVersionGroup<MobileAppItem>) -> some View {
        let sourceIDs = Set(group.items.map(\.id))
        let signedIDs = client.catalog?.jobs.filter { sourceIDs.contains($0.appId) && $0.status == "succeeded" }.map(\.bundleId) ?? []
        let targets = Set(group.bundleID.map { [$0] } ?? []).union(signedIDs)
        let evidence = DeviceVersionEvidence(snapshot:deviceInstaller.catalog,selected:deviceInstaller.selected,identities:targets)
        return VStack(alignment:.leading,spacing:5) {
            SignerSettingsRow(title:group.representative.title,symbol:"app.fill",value:"\(group.items.count) 个原始文件",subtitle:group.bundleID ?? "独立应用记录")
            if pins.contains(group.bundleID, scope: client.serverScope) { Label("已置顶", systemImage: "pin.fill").font(.caption2).foregroundStyle(Color.accentColor) }
            Text(evidence.summary).font(.caption2).foregroundStyle(.secondary).lineLimit(4)
        }
    }
    private func dashboardMetric(_ label: String, value: Int) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(value, format: .number).font(.title2.weight(.semibold)).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    static func statusTitle(_ status: String) -> String {
        switch status {
        case "succeeded": return "已完成"
        case "failed": return "失败"
        case "cancelled": return "已取消"
        case "queued": return "排队中"
        case "running": return "签名中"
        case "pending_review": return "待审核"
        case "interrupted": return "已中断"
        case "user_abandoned_unknown": return "人工放弃待核对"
        case "submission_unknown": return "提交结果待核对"
        default: return status
        }
    }

    static func statusColor(_ status: String) -> Color {
        switch status {
        case "succeeded": return .green
        case "failed": return .red
        case "running", "queued": return .blue
        case "pending_review": return .orange
        default: return .secondary
        }
    }

    private var searchTerms: [String] {
        searchText.split(whereSeparator: { $0.isWhitespace }).map(String.init)
    }

    private func matches(_ values: [String]) -> Bool {
        searchTerms.allSatisfy { term in values.contains { $0.localizedCaseInsensitiveContains(term) } }
    }

    private func visibleAppGroups(_ items: [MobileAppItem]) -> [ApplicationVersionGroup<MobileAppItem>] {
        let matching = ApplicationVersionCatalog.groups(items,identity:{ $0.bundleId }).filter { group in
            group.items.contains { matches([$0.title,$0.bundleId,$0.version,$0.id]) }
        }
        return pins.ordered(matching, scope: client.serverScope, bundle: { $0.bundleID })
    }

    private func visibleJobs(_ items: [MobileJobItem]) -> [MobileJobItem] {
        items.filter { matches([$0.title, $0.bundleId, $0.status, $0.id]) }
    }

    private var commonPlugins: [MobileBoundPlugin] {
        guard let items = client.catalog?.apps.filter({ selectedIDs.contains($0.id) }),
              !items.isEmpty else { return [] }
        let common = items.dropFirst().reduce(Set((items[0].boundPlugins ?? []).map(\.id))) {
            $0.intersection(Set(($1.boundPlugins ?? []).map(\.id)))
        }
        return (items[0].boundPlugins ?? []).filter { common.contains($0.id) }
    }

    @MainActor private func submitOwn(_ appID: String) async {
        guard !submitting else { return }
        submitting = true
        defer { submitting = false }
        do {
            let receipt = try await client.submitOwnPreset(appID: appID)
            banner = "服务器已发现签名任务 \(receipt.id.prefix(12))：\(receipt.status)。请查看最终状态。"
        } catch {
            banner = "未确认签名任务：\(error.localizedDescription)。请先刷新任务列表，不要直接重复提交。"
        }
    }

    @MainActor private func submitBatch() async {
        guard !submitting, !profileID.isEmpty else { return }
        submitting = true
        defer { submitting = false }
        let ordered = client.catalog?.apps.filter { selectedIDs.contains($0.id) } ?? []
        guard !ordered.isEmpty, ordered.count == selectedIDs.count else {
            selectedIDs.removeAll(); selectedPluginIDs.removeAll()
            banner = "应用清单已变化，请重新选择后提交。"
            return
        }
        if ordered.contains(where: { $0.requiresComponentReview }) {
            banner = "包含扩展的应用必须在管理台逐组件核对 Profile、GROUP/VPN 授权；原生批量不自动处理。"
            return
        }
        if ordered.contains(where: { $0.candidate(profileID: profileID) == nil }) {
            banner = "至少一个应用与当前 Profile 不匹配，请逐项核对 Bundle ID 与授权范围。"
            return
        }
        var count = 0
        var failedIDs = [String]()
        for app in ordered {
            do {
                let plan = MobileSigningChoices(
                    displayName: ordered.count == 1 ? displayName : "",
                    minimumIOS: minimumIOS,
                    pluginIDs: commonPlugins.filter { selectedPluginIDs.contains($0.id) }.map(\.id))
                let receipt = try await client.submitSign(appID: app.id, profileID: profileID, choices: plan)
                count += 1
                if receipt.status == "failed" { failedIDs.append(String(receipt.id.prefix(12))) }
            } catch {
                banner = "第 \(count + 1) 项提交被拒绝：\(error.localizedDescription)"
                break
            }
        }
        selectedIDs.removeAll()
        await client.refresh()
        if count == ordered.count {
            banner = failedIDs.isEmpty
                ? "服务器已确认创建 \(count) 项签名任务；请查看最终状态，入队不等于签名成功。"
                : "已创建 \(count) 项任务，其中已有失败记录：\(failedIDs.joined(separator: ", "))。"
        }
    }
}
