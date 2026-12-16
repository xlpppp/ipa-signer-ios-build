import Foundation
import SwiftUI
import Security
import UIKit
import SideSign
import AnisetteKit

/// Persist only in the app's device-only Keychain. Password and verification
/// code are never stored, and the session is bound to one account and V3 origin.
private struct PersonalTeamSession: Codable {
    let alias: String
    let appleID: String
    let endpoint: URL
    let identifier: UUID
    let adiBlob: Data
    let authentication: AuthSession
}

private enum PersonalTeamFailure: LocalizedError {
    case invalidInput, mismatchedAccount, noSession, noFreeTeam, storage, unavailable
    var errorDescription: String? {
        switch self {
        case .invalidInput: return "请输入有效账户别名、Apple ID，并选择 Anisette V3 服务器。"
        case .mismatchedAccount: return "该别名已绑定其他账户或服务器。请使用原配置或新建别名，原记录未修改。"
        case .noSession: return "会话无效或已过期，请重新登录。"
        case .noFreeTeam: return "未发现免费 Personal Team，未申请或修改任何授权。"
        case .storage: return "无法安全保存或读取账户会话，请检查设备钥匙串。"
        case .unavailable: return "Apple 认证或团队查询未完成，请检查 Anisette、网络及账户授权。"
        }
    }
}
private enum PersonalTeamKeychain {
    private static let service = "org.ipasigner.private.personal-team.v1"
    static func query(_ alias: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service, kSecAttrAccount as String: alias]
    }
    static func load(_ alias: String) throws -> PersonalTeamSession? {
        var q = query(alias); q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else { throw PersonalTeamFailure.storage }
        return try JSONDecoder().decode(PersonalTeamSession.self, from: data)
    }
    static func aliases() throws -> [String] {
        let query: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service, kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return [] }
        guard status == errSecSuccess, let rows = result as? [[String: Any]] else { throw PersonalTeamFailure.storage }
        return Array(Set(rows.compactMap { $0[kSecAttrAccount as String] as? String }
            .filter { $0.range(of: "^[A-Za-z0-9_-]{1,80}$", options: .regularExpression) != nil })).sorted()
    }
    static func save(_ session: PersonalTeamSession) throws {
        let data = try JSONEncoder().encode(session)
        let match = query(session.alias)
        var entry = match; entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        entry[kSecValueData as String] = data
        let status = SecItemAdd(entry as CFDictionary, nil)
        if status == errSecDuplicateItem {
            guard SecItemUpdate(match as CFDictionary, [kSecValueData as String:data] as CFDictionary) == errSecSuccess else { throw PersonalTeamFailure.storage }
        } else if status != errSecSuccess { throw PersonalTeamFailure.storage }
    }
}

private final class PersonalAppleRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        // Authentication headers must not cross to a third-party destination.
        let host = request.url?.host?.lowercased() ?? ""
        completionHandler(request.url?.scheme == "https" && (host == "apple.com" || host.hasSuffix(".apple.com")) ? request : nil)
    }
}

/// Apple credentials are handled by SideSign's Apple authentication client;
/// AnisetteKit sends only the V3 provisioning exchange through our transport.
/// Never use a raw upstream exception as UI or logs.
@MainActor final class SideSignAccountService: ObservableObject {
    static let shared = SideSignAccountService()
    @Published private(set) var alias: String?
    @Published private(set) var teams: [SideSign.Team] = []
    struct SavedAccount: Identifiable {
        let id: String
        let sessionUsable: Bool
        let endpoint: String?
    }
    @Published private(set) var savedAccounts: [SavedAccount] = []
    @Published private(set) var accountListUnavailable = false
    @Published private(set) var accountRevision = UUID()
    @Published private(set) var inventoryTeamID: String?
    @Published private(set) var inventory: Inventory?
    @Published private(set) var challenge: TwoFactorRequest?
    @Published private(set) var busy = false
    @Published var message: String?
    @Published private(set) var signedOutput: URL?
    @Published private(set) var signedRecord: PersonalProvisionRecord?
    @Published private(set) var signedProfileExpiry: Date?
    @Published private(set) var pendingCertificateTeam: String?
    struct Inventory { let appIDs: Int; let devices: Int; let certificates: Int }
    private var continuation: CheckedContinuation<TwoFactorResponse, Never>?
    private var authenticated: PersonalTeamSession?
    private let portal: DeveloperPortal
    private init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        portal = DeveloperPortal(session: URLSession(configuration: configuration, delegate: PersonalAppleRedirect(), delegateQueue: nil))
        SideSignLogging.setLogging(false)
    }
    /// Enumerate only this app's Keychain service. Do not expose Apple ID,
    /// session bytes, device credentials or account data to the UI or server.
    func reloadSavedAccounts() {
        do {
            savedAccounts = try PersonalTeamKeychain.aliases().map { alias in
                let entry = try? PersonalTeamKeychain.load(alias)
                let valid = entry?.alias == alias && entry?.authentication.session.isValid == true
                return SavedAccount(id: alias, sessionUsable: valid, endpoint: entry?.endpoint.absoluteString)
            }
            accountListUnavailable = false
        } catch { accountListUnavailable = true }
    }
    /// End only the active interactive session. Keep the immutable alias
    /// binding and saved session so enrolled renewal plans are not orphaned.
    func deactivate() {
        guard !busy else { return }
        authenticated = nil; alias = nil; teams = []; inventory = nil; inventoryTeamID = nil
        pendingCertificateTeam = nil; signedOutput = nil; signedRecord = nil; signedProfileExpiry = nil
        accountRevision = UUID()
        message = "已退出当前交互账户；已保存账户和续期绑定保留。"
    }
    func verifiedTeams(for expectedAlias: String) -> Set<String> {
        guard alias == expectedAlias, authenticated?.alias == expectedAlias,
              authenticated?.authentication.session.isValid == true else { return [] }
        return Set(teams.filter { $0.type == .free }.map(\.identifier))
    }
    private func validatedAlias(_ raw: String) throws -> String {
        let value = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard value.range(of: "^[A-Za-z0-9_-]{1,80}$", options: .regularExpression) != nil else { throw PersonalTeamFailure.invalidInput }
        return value
    }
    private func headers(endpoint: AnisetteEndpoint, identifier: UUID, existingBlob: Data?) async throws -> (AnisetteData, Data) {
        let provider = try SideSignV3Provider(endpoint: endpoint)
        defer { provider.transport.cancelProvision() }
        let info = try await provider.transport.clientInfo()
        let root = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        var directory = root.appendingPathComponent("PersonalTeamProvisioning", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues(); values.isExcludedFromBackup = true; try directory.setResourceValues(values)
        let client = try AnisetteClient(provisioningDir: directory, clientInfo: info.client_info, userAgent: info.user_agent, provider: provider)
        let response = try await client.getAnisetteData(identifier: identifier, storage: .memory(existingBlob: existingBlob))
        let data = try AnisetteDataManager.validateAndCreateAnisetteData(from: response.headers)
        guard let blob = response.newBlob ?? existingBlob, !blob.isEmpty else { throw PersonalTeamFailure.unavailable }
        return (data, blob)
    }
    func login(alias rawAlias: String, appleID rawID: String, password: String, endpoint: AnisetteEndpoint) async {
        guard !busy else { return }; busy = true; message = nil
        defer { cancelChallenge(); busy = false }
        do {
            let alias = try validatedAlias(rawAlias)
            let appleID = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !appleID.isEmpty, appleID.count <= 254, !password.isEmpty else { throw PersonalTeamFailure.invalidInput }
            let previous = try PersonalTeamKeychain.load(alias)
            if let previous, previous.appleID != appleID || previous.endpoint != endpoint.url { throw PersonalTeamFailure.mismatchedAccount }
            let identifier = previous?.identifier ?? UUID()
            let (data, blob) = try await headers(endpoint: endpoint, identifier: identifier, existingBlob: previous?.adiBlob)
            try Task.checkCancellation()
            let auth = try await portal.authenticate(appleID: appleID, password: password, anisetteData: data,
                xcodeVersion: "26.0", accountRepairHandler: { _, _ in .cancel },
                verificationHandler: { [weak self] request in
                    guard let self else { return .cancel }
                    return await self.prompt(request)
                })
            try Task.checkCancellation()
            guard auth.account.appleID.lowercased() == appleID else { throw PersonalTeamFailure.mismatchedAccount }
            // No Apple write occurs here. Persist session only after Apple
            // confirmed the account and returned its teams.
            let free = try await portal.fetchTeams(for: auth.account, session: auth.session).filter { $0.type == .free }
            guard !free.isEmpty else { throw PersonalTeamFailure.noFreeTeam }
            try Task.checkCancellation()
            let saved = PersonalTeamSession(alias: alias, appleID: appleID, endpoint: endpoint.url, identifier: identifier, adiBlob: blob, authentication: auth)
            try PersonalTeamKeychain.save(saved)
            authenticated = saved; self.alias = alias; teams = free; inventory = nil; pendingCertificateTeam = nil
            inventoryTeamID = nil; accountRevision = UUID(); reloadSavedAccounts()
            message = "账户授权成功，已读取免费开发团队。"
        } catch let error as PersonalTeamFailure { message = error.localizedDescription }
        catch is CancellationError { message = "登录已取消。" }
        catch { message = PersonalTeamFailure.unavailable.localizedDescription }
    }
    /// Restores a prior account with fresh Anisette headers, without persisting a password.
    func restore(alias rawAlias: String) async {
        guard !busy else { return }; busy = true; message = nil; defer { busy = false }
        do {
            let alias = try validatedAlias(rawAlias)
            guard let previous = try PersonalTeamKeychain.load(alias), previous.authentication.session.isValid else { throw PersonalTeamFailure.noSession }
            let endpoint = try AnisetteEndpoint.custom(name: "账户绑定服务器", address: previous.endpoint.absoluteString)
            let (data, blob) = try await headers(endpoint: endpoint, identifier: previous.identifier, existingBlob: previous.adiBlob)
            var session = previous.authentication.session; session.anisetteData = data
            let free = try await portal.fetchTeams(for: previous.authentication.account, session: session).filter { $0.type == .free }
            guard !free.isEmpty else { throw PersonalTeamFailure.noFreeTeam }
            try Task.checkCancellation()
            let saved = PersonalTeamSession(alias: alias, appleID: previous.appleID, endpoint: previous.endpoint, identifier: previous.identifier, adiBlob: blob, authentication: AuthSession(account: previous.authentication.account, session: session))
            try PersonalTeamKeychain.save(saved)
            authenticated = saved; self.alias = alias; teams = free; inventory = nil; pendingCertificateTeam = nil
            inventoryTeamID = nil; accountRevision = UUID(); reloadSavedAccounts()
            message = "已恢复账户会话。"
        } catch let error as PersonalTeamFailure { message = error.localizedDescription }
        catch { message = PersonalTeamFailure.unavailable.localizedDescription }
    }
    func readInventory(teamID: String) async {
        guard !busy else { return }; busy = true; message = nil; defer { busy = false }
        inventory = nil; inventoryTeamID = nil
        do {
            guard let saved = authenticated, saved.authentication.session.isValid, let team = teams.first(where: { $0.identifier == teamID && $0.type == .free }) else { throw PersonalTeamFailure.noSession }
            let endpoint = try AnisetteEndpoint.custom(name: "账户绑定服务器", address: saved.endpoint.absoluteString)
            let (data, blob) = try await headers(endpoint: endpoint, identifier: saved.identifier, existingBlob: saved.adiBlob)
            var session = saved.authentication.session; session.anisetteData = data
            let apps = try await portal.fetchAppIDs(for: team, session: session)
            let devices = try await portal.fetchDevices(for: team, types: [.iPhone,.iPad], session: session)
            let certs = try await portal.fetchCertificates(for: team, session: session)
            let refreshed = PersonalTeamSession(alias: saved.alias, appleID: saved.appleID, endpoint: saved.endpoint, identifier: saved.identifier, adiBlob: blob, authentication: AuthSession(account: saved.authentication.account, session: session))
            try PersonalTeamKeychain.save(refreshed); authenticated = refreshed
            inventory = Inventory(appIDs: apps.count, devices: devices.count, certificates: certs.count)
            inventoryTeamID = teamID
            message = "已读取账户资产；未自动吊销或申请证书。"
        } catch let error as PersonalTeamFailure { message = error.localizedDescription }
        catch { message = PersonalTeamFailure.unavailable.localizedDescription }
    }
    /// User-authorized foreground operation. Prepare exact Apple development
    /// grants, then sign a frozen copy of the selected IPA. Installation is
    /// separate and no LocalInstalledReceipt is produced here.
    @discardableResult func provisionAndSign(_ request: PersonalSignRequest, vault: DocumentVault, storedAccount: Bool = false, recordID: UUID? = nil) async -> PersonalProvisionRecord? {
        guard !busy else { return nil }; busy = true; message = nil; signedOutput = nil; signedProfileExpiry = nil; signedRecord = nil
        defer { busy = false }
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("personal-sign-" + UUID().uuidString, isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        do {
            let candidate = storedAccount ? try PersonalTeamKeychain.load(request.accountAlias) : authenticated
            guard let saved = candidate, saved.alias == request.accountAlias, saved.authentication.session.isValid,
                  request.source.deletingLastPathComponent().standardizedFileURL == vault.directory.standardizedFileURL,
                  let selected = vault.files.first(where: { $0.url == request.source }),
                  ["user-original", "unclassified", "server-original"].contains(vault.classification(selected)) else { throw PersonalTeamFailure.noSession }
            message = "准备原始 IPA 副本…"
            try fm.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.protectionKey: storedAccount ? FileProtectionType.completeUntilFirstUserAuthentication : FileProtectionType.complete])
            let frozen = try await Task.detached(priority: .userInitiated) { try request.freeze(in: work) }.value
            try Task.checkCancellation()
            let endpoint = try AnisetteEndpoint.custom(name: "账户绑定服务器", address: saved.endpoint.absoluteString)
            let (data, blob) = try await headers(endpoint: endpoint, identifier: saved.identifier, existingBlob: saved.adiBlob)
            var session = saved.authentication.session; session.anisetteData = data
            let refreshed = PersonalTeamSession(alias: saved.alias, appleID: saved.appleID, endpoint: saved.endpoint,
                identifier: saved.identifier, adiBlob: blob, authentication: AuthSession(account: saved.authentication.account, session: session))
            let availableTeams = storedAccount ? try await portal.fetchTeams(for: saved.authentication.account, session: session) : teams
            guard let team = availableTeams.first(where: { $0.identifier == request.plan.team && $0.type == .free }) else { throw PersonalTeamFailure.noFreeTeam }
            try PersonalTeamKeychain.save(refreshed)
            if alias == saved.alias { authenticated = refreshed }
            try Task.checkCancellation()
            message = "确认开发证书和设备授权…"
            if alias == saved.alias { pendingCertificateTeam = nil }
            let certificate = try await personalCertificate(alias: saved.alias, team: team, session: session)
            try Task.checkCancellation()
            let deviceType: DeviceType = UIDevice.current.userInterfaceIdiom == .pad ? .iPad : .iPhone
            let devices = try await portal.fetchDevices(for: team, types: [.iPhone, .iPad], session: session)
            let existingDevice = devices.filter { $0.identifier.uppercased() == request.device }
            guard existingDevice.count <= 1 else { throw PersonalCertificateVault.Failure.mismatch }
            if existingDevice.isEmpty {
                try Task.checkCancellation()
                let device = try await portal.registerDevice(name: "IPA Signer Device", identifier: request.device, type: deviceType, team: team, session: session)
                guard device.identifier.uppercased() == request.device else { throw PersonalCertificateVault.Failure.mismatch }
            }
            message = "注册组件 App ID 并申请描述文件…"
            let existingApps = try await portal.fetchAppIDs(for: team, session: session)
            var rawProfiles: [Data] = []
            var expiries: [Date] = []
            for (index, id) in request.plan.targetIDs.enumerated() {
                try Task.checkCancellation()
                let matches = existingApps.filter { $0.bundleIdentifier == id }
                guard matches.count <= 1 else { throw PersonalCertificateVault.Failure.mismatch }
                let app: SideSign.AppID
                if let match = matches.first { app = match }
                else {
                    let label = String(id.suffix(24)).replacingOccurrences(of: "[^A-Za-z0-9]", with: " ", options: .regularExpression)
                    app = try await portal.addAppID(withName: "IPA Signer " + String(index + 1) + " " + label, bundleIdentifier: id, team: team, session: session)
                }
                guard app.bundleIdentifier == id, !app.identifier.isEmpty else { throw PersonalCertificateVault.Failure.mismatch }
                try Task.checkCancellation()
                // The Personal Team endpoint generates/downloads the real Xcode
                // team profile. No manual CMS creation or unsupported capability
                // requests; the resulting profile must authorize this exact key.
                let profile = try await portal.downloadProvisioningProfile(for: app, isTeamProfile: true, subPlatform: nil, deviceType: deviceType, team: team, session: session)
                let meta = try LocalProfileMetadata.decode(profile.data)
                let expiry: Date
                do {
                    expiry = try request.plan.effectiveExpiry(component: id, profileTeam: meta.team, profileAppID: meta.appID,
                        free: profile.isFreeProvisioningProfile, development: meta.development, allDevices: meta.allDevices,
                        devices: meta.devices, selectedDevice: request.device, certificateHashes: meta.certificateHashes,
                        certificateHash: certificate.digest, profileExpiry: meta.expires, certificateExpiry: certificate.expiry)
                } catch { throw PersonalCertificateVault.Failure.mismatch }
                rawProfiles.append(profile.data); expiries.append(expiry)
            }
            guard let expiry = expiries.min() else { throw PersonalCertificateVault.Failure.mismatch }
            let id = recordID ?? UUID()
            var record = PersonalProvisionRecord(id: id, accountAlias: saved.alias, team: team.identifier,
                sourceName: request.source.lastPathComponent, sourceSHA256: request.sourceSHA256,
                sourceIDs: request.plan.sourceIDs, targetIDs: request.plan.targetIDs, certificateSHA256: certificate.digest,
                profiles: rawProfiles, earliestExpiry: expiry, created: Date(), outputName: nil, deviceID: request.device, remap: request.plan.remap)
            try record.save()
            try Task.checkCancellation()
            message = "正在本机签名与重打包…"
            let destination = vault.directory.appendingPathComponent(id.uuidString + ".experimental.ipa")
            let immutableProfiles = rawProfiles
            // Large-file signing runs off the main UI actor. Keep the same
            // signer and authorization checks used by the manual P12 path.
            _ = try await Task.detached(priority: .userInitiated) {
                let profiles = try immutableProfiles.map(LocalProfileMetadata.decode)
                let identity = try LocalSigningIdentity.load(data: certificate.p12, password: certificate.passphrase, authorizedCertificates: [certificate.digest])
                return try NativeIPAArchiveSigner.build(ipa: frozen, profiles: profiles, identity: identity, to: destination, personalPlan: request.plan).componentCount
            }.value
            vault.classify(VaultFile(url: destination), as: "local-experimental-signed"); vault.refresh()
            signedOutput = destination; signedProfileExpiry = expiry
            record.outputName = destination.lastPathComponent
            do {
                record.outputSHA256 = try await Task.detached(priority: .utility) { try PersonalSignRequest.digest(destination) }.value
                try record.save(); signedRecord = record
                try vault.signHistory().append(.init(id: id, sourceName: request.source.lastPathComponent,
                    outputName: destination.lastPathComponent, bundleIDs: request.plan.targetIDs, created: Date(),
                    profileExpiry: expiry, status: "artifact_created_unverified", sourceSHA256: request.sourceSHA256, outputSHA256: record.outputSHA256, personalRecordID: id))
                message = "免费开发证书 IPA 已生成并保留；尚未安装，不能确认应用续期。"
                return record
            } catch { message = "签名产物已保留，但历史记录更新失败；尚未安装。" }
        } catch let error as PersonalTeamFailure { message = error.localizedDescription }
        catch let error as PersonalCertificateVault.Failure { message = error.localizedDescription }
        catch is CancellationError { message = "任务已取消；此前 Apple 已签发的授权及已有文件均保留。" }
        catch { message = "授权申请或本机签名未完成；已有 Apple 资产和原始 IPA 保留。请核对账号授权和描述文件，不自动吊销证书或降低权限。" }
        return nil
    }
    func hasUsableStoredSession(alias: String) -> Bool {
        guard let saved = try? PersonalTeamKeychain.load(alias) else { return false }
        return saved.alias == alias && saved.authentication.session.isValid
    }
    private func personalCertificate(alias: String, team: SideSign.Team, session: SideSign.Session) async throws -> PersonalGeneratedCertificate {
        var state = try PersonalCertificateVault.load(alias: alias, team: team.identifier)
        let existing = try await portal.fetchCertificates(for: team, session: session)
        // Reuse only a matching certificate whose private key remains on this
        // device, and whose certificate is still returned by Apple.
        if let credential = state.certificates.reversed().first(where: { credential in
            credential.expiry > Date() && existing.contains { $0.serialNumberHex == credential.serial }
        }) {
            _ = try LocalSigningIdentity.load(data: credential.p12, password: credential.passphrase, authorizedCertificates: [credential.digest])
            return credential
        }
        guard !state.creationPending else { if self.alias == alias { pendingCertificateTeam = team.identifier }; throw PersonalCertificateVault.Failure.pending }
        try Task.checkCancellation()
        // Persist before an Apple write whose outcome could be uncertain.
        state.creationPending = true
        try PersonalCertificateVault.save(state, alias: alias, team: team.identifier)
        if self.alias == alias { pendingCertificateTeam = team.identifier }
        let keyStore = try await portal.addCertificate(machineName: "IPA Signer", type: .development, to: team, session: session)
        let passphrase = try PersonalCertificateVault.randomPassphrase()
        let p12 = try keyStore.exportP12(password: passphrase)
        let identity = try LocalSigningIdentity.load(data: p12, password: passphrase)
        let expiry: Date = keyStore.certificate.expiryDate
        guard expiry > Date(), !keyStore.certificate.serialNumberHex.isEmpty else { throw PersonalCertificateVault.Failure.mismatch }
        let created = PersonalGeneratedCertificate(serial: keyStore.certificate.serialNumberHex, digest: identity.certificateSHA256, expiry: expiry, p12: p12, passphrase: passphrase)
        state.certificates.append(created); state.creationPending = false
        try PersonalCertificateVault.save(state, alias: alias, team: team.identifier)
        if self.alias == alias { pendingCertificateTeam = nil }
        return created
    }
    /// Only after the user reviews the Apple account externally. No certificate
    /// is removed or automatically re-requested by this acknowledgement.
    func acknowledgeCertificateRequest(accountAlias: String, teamID: String) {
        guard !busy, alias == accountAlias, pendingCertificateTeam == teamID,
              teams.contains(where: { $0.identifier == teamID && $0.type == .free }) else { return }
        do {
            var state = try PersonalCertificateVault.load(alias: accountAlias, team: teamID)
            state.creationPending = false
            try PersonalCertificateVault.save(state, alias: accountAlias, team: teamID)
            pendingCertificateTeam = nil
            message = "已解除未确认申请的暂停状态；下一次签名会重新查询 Apple 证书。"
        } catch { message = PersonalCertificateVault.Failure.storage.localizedDescription }
    }
    private func prompt(_ request: TwoFactorRequest) async -> TwoFactorResponse {
        if Task.isCancelled { return .cancel }
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { result in
                cancelChallenge()
                guard !Task.isCancelled else { result.resume(returning: .cancel); return }
                continuation = result; challenge = request
            }
        }, onCancel: { Task { @MainActor [weak self] in self?.cancelChallenge() } })
    }
    func respond(_ response: TwoFactorResponse) {
        let result = continuation; continuation = nil; challenge = nil; result?.resume(returning: response)
    }
    func cancelChallenge() { respond(.cancel) }
}
