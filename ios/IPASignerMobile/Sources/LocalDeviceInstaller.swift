import Foundation
import SwiftUI
import Security
import CryptoKit
import ZIPFoundation
import Minimuxer

private enum ApplePairingKeychain {
    static let query: [String:Any] = [kSecClass as String:kSecClassGenericPassword, kSecAttrService as String:"org.ipasigner.private.apple-pairings.v1", kSecAttrAccount as String:"records"]
    static func load() throws -> LocalPairingCollection {
        var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &result)
        if status == errSecItemNotFound { return .init() }
        guard status == errSecSuccess, let bytes = result as? Data else { throw LocalInstallError.storage }
        return try JSONDecoder().decode(LocalPairingCollection.self, from: bytes)
    }
    static func save(_ records: LocalPairingCollection) throws {
        let data = try JSONEncoder().encode(records)
        var entry = query; entry[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly; entry[kSecValueData as String] = data
        let status = SecItemAdd(entry as CFDictionary, nil)
        if status == errSecDuplicateItem {
            guard SecItemUpdate(query as CFDictionary, [kSecValueData as String:data] as CFDictionary) == errSecSuccess else { throw LocalInstallError.storage }
        } else if status != errSecSuccess { throw LocalInstallError.storage }
    }
}

/// Prepared from a frozen IPA copy in the app's protected private directory.
/// The embedded profiles are checked for exact device/team and component scope;
/// iOS installation remains the authority for actual signature acceptance.
private struct PreparedLocalInstall: Sendable {
    let record: LocalInstallRecord
    let build: String
    let path: URL
    let size: Int64
    static let transferMaximum = IPAFileChunks.maximumBytes
    static func prepare(source: URL, directory: URL, device: String, operationID: UUID, personal: PersonalProvisionRecord? = nil, expectedDigest: String? = nil) throws -> Self {
        let fm = FileManager.default
        let attrs = try source.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard attrs.isRegularFile == true, attrs.isSymbolicLink == false, let size = attrs.fileSize, size > 0 else { throw LocalInstallError.invalidArtifact }
        guard Int64(size) <= transferMaximum else { throw LocalInstallError.capacity }
        let path = directory.appendingPathComponent("install.ipa")
        try fm.copyItem(at: source, to: path)
        guard try path.resourceValues(forKeys:[.fileSizeKey]).fileSize == size else { throw LocalInstallError.invalidArtifact }
        let digest = try PersonalSignRequest.digest(path)
        guard expectedDigest == nil || digest == expectedDigest else { throw LocalInstallError.invalidArtifact }
        let report = try ArchiveWorkbench.inspect(path)
        guard let main = report.bundleID else { throw LocalInstallError.invalidArtifact }
        let ids = [main] + report.extensionIDs.sorted()
        let archive = try Archive(url:path, accessMode:.read)
        func read(_ name: String) throws -> Data {
            guard let entry = archive[name], entry.type == .file, entry.uncompressedSize <= 4*1024*1024 else { throw LocalInstallError.invalidArtifact }
            var data = Data()
            let crc = try archive.extract(entry) { chunk in
                guard data.count + chunk.count <= 4*1024*1024 else { throw LocalInstallError.invalidArtifact }; data.append(chunk)
            }
            guard crc == entry.checksum, UInt64(data.count) == entry.uncompressedSize else { throw LocalInstallError.invalidArtifact }
            return data
        }
        let plistPaths = report.entries.map(\.path).filter { p in
            let parts = p.split(separator:"/")
            return parts.first == "Payload" && parts.last == "Info.plist" && ((parts.count == 3 && parts[1].hasSuffix(".app")) || (parts.count >= 5 && parts[parts.count-2].hasSuffix(".appex")))
        }
        guard plistPaths.count == ids.count else { throw LocalInstallError.invalidArtifact }
        var profiles: [LocalProfileMetadata] = []; var hashes: [String] = []; var found = Set<String>(); var build = ""
        for path in plistPaths {
            guard let plist = try PropertyListSerialization.propertyList(from:read(path),format:nil) as? [String:Any],
                  let bid = plist["CFBundleIdentifier"] as? String, ids.contains(bid), found.insert(bid).inserted else { throw LocalInstallError.invalidArtifact }
            if bid == main { build = plist["CFBundleVersion"] as? String ?? "" }
            let profile = try read(String(path.dropLast("Info.plist".count))+"embedded.mobileprovision")
            let meta = try LocalProfileMetadata.decode(profile)
            guard meta.appID == meta.team+"."+bid, meta.expires > Date(), meta.allDevices || meta.devices.contains(device) else { throw LocalInstallError.notAuthorized }
            profiles.append(meta); hashes.append(hash(profile))
        }
        let plan = LocalProfilePlan.evaluate(ids:ids, profiles:profiles)
        guard plan.completeMetadata, let team = profiles.first?.team, let expiry = plan.earliestExpiry, !build.isEmpty else { throw LocalInstallError.notAuthorized }
        var effectiveExpiry = expiry
        if let personal {
            guard personal.outputName == source.lastPathComponent, personal.outputSHA256 == digest, personal.deviceID == device,
                  personal.targetIDs == ids, personal.team == team, Set(personal.profiles.map(hash)) == Set(hashes),
                  plan.commonCertificateHashes.contains(personal.certificateSHA256), personal.earliestExpiry > Date() else { throw LocalInstallError.invalidArtifact }
            effectiveExpiry = min(expiry, personal.earliestExpiry)
        }
        var record = try LocalInstallRecord.begin(id:operationID,name:source.lastPathComponent,digest:digest,bundleIDs:ids,team:team,device:device,profiles:hashes,expiry:effectiveExpiry)
        record.build = build; record.personalRecordID = personal?.id
        return .init(record:record,build:build,path:path,size:Int64(size))
    }
    static func hash(_ data: Data) -> String { SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined() }
}

@MainActor final class LocalDeviceInstaller: ObservableObject {
    static let shared = LocalDeviceInstaller()
    struct PairingSummary: Identifiable { let id: UUID; let label: String }
    @Published private(set) var pairings: [PairingSummary] = []
    @Published private(set) var selected: UUID?
    @Published private(set) var device: String?
    @Published private(set) var records: [LocalInstallRecord] = []
    @Published private(set) var catalog: LocalDeviceAppSnapshot?
    @Published private(set) var busy = false
    @Published var message: String?
    private let mux = Minimuxer.shared
    private init() { reload() }
    private func journal() throws -> LocalInstallJournal {
        let root = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        return .init(file:root.appendingPathComponent("LocalInstall/history.json"))
    }
    private func catalogStore() throws -> LocalAppCatalogStore {
        let root = try FileManager.default.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true)
        return .init(directory:root.appendingPathComponent("LocalInstall/catalogs",isDirectory:true))
    }
    func reload() {
        do {
            let collection = try ApplePairingKeychain.load()
            selected = collection.selected
            pairings = collection.entries.map { record in
                .init(id:record.id,label:(record.kind == .lockdown ? "Lockdown" : "Remote Pairing") + " · " + (record.device.map { "…"+String($0.suffix(8)) } ?? "待连接") + " · " + record.importedAt.formatted(date:.abbreviated,time:.omitted))
            }
            // Never reinterpret an in-flight operation while this instance owns it.
            records = busy ? try journal().load() : try journal().recoverInterrupted()
            catalog = nil
            if let id = selected { catalog = try catalogStore().load(pairingID:id) }
        } catch { message = LocalInstallError.storage.localizedDescription }
    }
    func importPairing(_ url: URL) {
        guard !busy else { return }
        let scoped = url.startAccessingSecurityScopedResource(); defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        do {
            let attrs = try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            guard attrs.isRegularFile == true, attrs.isSymbolicLink == false, let size = attrs.fileSize, size > 0, size <= LocalApplePairing.maximumBytes else { throw LocalInstallError.invalidPairing }
            let reader = try FileHandle(forReadingFrom:url); defer { try? reader.close() }
            let bytes = try reader.read(upToCount:LocalApplePairing.maximumBytes+1) ?? Data()
            var collection = try ApplePairingKeychain.load(); collection.append(try LocalApplePairing.parse(bytes)); try ApplePairingKeychain.save(collection)
            device = nil; reload(); message = "配对资料已保存；以前的配对与安装历史均保留。"
        } catch { message = LocalInstallError.invalidPairing.localizedDescription }
    }
    func select(_ id: UUID) {
        guard !busy else { return }
        do {
            var collection = try ApplePairingKeychain.load()
            guard collection.entries.contains(where:{$0.id == id}) else { throw LocalInstallError.invalidPairing }
            collection.selected = id; try ApplePairingKeychain.save(collection); device = nil; reload()
        } catch { message = LocalInstallError.storage.localizedDescription }
    }
    private func close() async {
        try? await mux.core.stop(); _ = await mux.network.stop()
    }
    private func connect(in directory: URL, expected: String? = nil) async throws -> String {
        var collection = try ApplePairingKeychain.load()
        guard let pairing = collection.entries.first(where:{$0.id == collection.selected}) else { throw LocalInstallError.invalidPairing }
        mux.core.setLogging(false)
        // No remote endpoint, no VPN configuration, no DDI/JIT operation.
        await mux.core.bindConnectionConfig(.init(setTunnelIfaceIp:{_ in},setTunnelPeerIp:{_ in},setTunnelPeerSubnetMask:{_ in},setTunnelPeerReachable:{_ in},setTunnelIfaceSubnetMask:{_ in},getRemoteServerIp:{""},setRemoteReachable:{_ in},getOverrideTunnelPeerIp:{""},setOverrideTunnelPeerReachable:{_ in},getConnectionMode:{.localVPN}))
        try await mux.core.start(pairingFile:pairing.xml,mountPath:directory.path,preferred:pairing.kind == .lockdown ? .lockdown : .rppairing)
        await mux.network.refreshEndpoint()
        guard case .success(true) = await mux.core.isReady(withNetworkCheck:true,withDDIMountCheck:false) else { throw LocalInstallError.connection }
        let actual = try LocalApplePairing.udid(await mux.core.fetchUDID())
        guard expected == nil || actual == expected else { throw LocalInstallError.wrongDevice }
        try collection.bindSelected(actual); try ApplePairingKeychain.save(collection)
        device = actual; reload(); return actual
    }
    private func privateDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("paired-install-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:url,withIntermediateDirectories:false,attributes:[.protectionKey:FileProtectionType.completeUntilFirstUserAuthentication])
        return url
    }
    func probe(expected: String? = nil) async throws -> String {
        guard !busy else { throw LocalInstallError.busy }
        busy = true; message = nil; device = nil
        defer { busy = false }
        let directory = try privateDirectory(); defer { try? FileManager.default.removeItem(at:directory) }
        do {
            let actual = try await connect(in:directory,expected:expected)
            await close(); message = "已读取配对设备，可用于申请描述文件。"; return actual
        } catch { await close(); throw error }
    }
    func readDevice() async {
        do { _ = try await probe() }
        catch { message = (error as? LocalInstallError)?.localizedDescription ?? LocalInstallError.connection.localizedDescription }
    }
    /// Read-only catalog refresh through the already-authorized local pairing.
    /// Profile queries may fail independently of the application list.
    @discardableResult func refreshCatalog() async throws -> LocalDeviceAppSnapshot {
        guard !busy, let pairingID = selected else { throw LocalInstallError.busy }
        busy = true; message = "正在读取设备应用…"; defer { busy = false }
        let directory = try privateDirectory(); defer { try? FileManager.default.removeItem(at:directory) }
        do {
            let actual = try await connect(in:directory)
            let fields = try await mux.gateway.installedUserApplications()
            records = try journal().load()
            let appIDs = Set(fields.compactMap { LocalDeviceApplication(fields:$0)?.applicationID })
            // Retain profile summaries only for exact installed app identities or
            // their known component IDs, never raw CMS or unrelated profiles.
            let relevant = appIDs.union(records.filter{$0.device == actual}.flatMap { record in record.bundleIDs.map { record.team+"."+$0 } })
            let summaries = try? await readCatalogProfiles(in:directory,device:actual,relevant:relevant)
            guard try LocalApplePairing.udid(await mux.core.fetchUDID()) == actual, selected == pairingID else { throw LocalInstallError.wrongDevice }
            let result = try LocalDeviceAppSnapshot.make(pairingID:pairingID,device:actual,fields:fields,profiles:summaries)
            try catalogStore().save(result); catalog = result
            await close(); message = summaries == nil ? "应用清单已更新；设备描述文件查询不可用。" : "应用清单及设备授权集合已更新。"
            return result
        } catch { await close(); message = "设备应用读取失败，保留此前缓存。"; throw error }
    }
    private func readCatalogProfiles(in directory: URL, device: String, relevant: Set<String>) async throws -> [LocalDeviceProfileSummary] {
        let raw = try await mux.core.dumpProfiles(docsPath:directory.path,mode:.raw)
        let root = URL(fileURLWithPath:raw,isDirectory:true).standardizedFileURL
        guard root.path == directory.appendingPathComponent("Profiles",isDirectory:true).standardizedFileURL.path else { throw LocalInstallError.unresolved }
        let entries = try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        var summaries: [LocalDeviceProfileSummary] = []
        for file in entries where file.pathExtension == "mobileprovision" {
            let attrs = try file.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            guard attrs.isRegularFile == true, attrs.isSymbolicLink == false, let n = attrs.fileSize, n > 0, n <= 4*1024*1024 else { continue }
            let data = try Data(contentsOf:file)
            guard let meta = try? LocalProfileMetadata.decode(data), relevant.contains(meta.appID),
                  meta.appID.hasPrefix(meta.team+"."), meta.allDevices || meta.devices.contains(device) else { continue }
            summaries.append(.init(applicationID:meta.appID,sha256:PreparedLocalInstall.hash(data),expiry:meta.expires))
        }
        return summaries
    }
    /// User-initiated, or explicitly opted-in renewal. The operation ID binds
    /// durable history to a single install request. Never replay an unknown one.
    @discardableResult func install(_ file: VaultFile, vault: DocumentVault, personal suppliedPersonal: PersonalProvisionRecord? = nil, operationID: UUID = UUID(), retryOperationID: UUID? = nil, expectedArtifactDigest: String? = nil, expectedPersonal: PersonalInstallReference? = nil) async throws -> LocalInstallRecord {
        guard !busy else { throw LocalInstallError.busy }
        guard file.url.deletingLastPathComponent().standardizedFileURL == vault.directory.standardizedFileURL,
              vault.classification(file) == "local-experimental-signed", file.name.hasSuffix(".experimental.ipa") else { throw LocalInstallError.invalidArtifact }
        let store = try journal()
        let retry = try retryOperationID.map { id -> LocalInstallRecord in
            let records = try store.load()
            guard let previous = records.first(where:{$0.id == id}),
                  previous.permitsRetry(in: records), previous.artifactName == file.name else { throw LocalInstallError.unresolved }
            return previous
        }
        let pending = try vault.manualPublications().pending()
        let historyDigest = try vault.signHistory().installationDigest(outputName:file.name, pending:pending)
        let history = try vault.signHistory().load()
        let requiredPersonalID = try PersonalInstallReference.requiredID(name: file.name, claims: [
            suppliedPersonal?.id, expectedPersonal?.id, retry?.personalRecordID,
            history.first(where: { $0.outputName == file.name })?.personalRecordID
        ])
        let personal: PersonalProvisionRecord?
        if let requiredPersonalID {
            personal = try PersonalProvisionRecord.load(requiredPersonalID)
        } else if let candidateID = PersonalInstallReference.nameID(file.name) {
            personal = try PersonalProvisionRecord.loadIfPresent(candidateID)
        } else { personal = nil }
        guard personal == nil || personal?.installReference != nil,
              suppliedPersonal == nil || suppliedPersonal == personal,
              retry == nil || retry?.personalRecordID == personal?.id else { throw LocalInstallError.invalidArtifact }
        try PersonalInstallReference.validate(name: file.name, requiredID: requiredPersonalID, loaded: personal?.installReference,
            expected: expectedPersonal, historyDigest: historyDigest, retryDigest: retry?.artifactSHA256)
        guard retry == nil || historyDigest == nil || retry?.artifactSHA256 == historyDigest,
              retry == nil || personal == nil || retry?.device == personal?.deviceID else { throw LocalInstallError.invalidArtifact }
        guard expectedArtifactDigest == nil || (historyDigest == expectedArtifactDigest && (retry == nil || retry?.artifactSHA256 == expectedArtifactDigest)) else { throw LocalInstallError.invalidArtifact }
        if let expectedArtifactDigest {
            guard LocalSignRecord.publishedDigest(outputName: file.name, mainID: nil, history: history, pending: pending) == expectedArtifactDigest else { throw LocalInstallError.invalidArtifact }
        }
        let expectedDigest = personal?.installReference?.digest ?? expectedArtifactDigest ?? retry?.artifactSHA256 ?? historyDigest
        busy = true; message = "正在连接配对设备…"; device = nil
        defer { busy = false; reload() }
        let directory = try privateDirectory(); defer { try? FileManager.default.removeItem(at:directory) }
        do {
            let actual = try await connect(in:directory,expected:retry?.device ?? personal?.deviceID)
            let prepared = try await Task.detached(priority:.userInitiated) { try PreparedLocalInstall.prepare(source:file.url,directory:directory,device:actual,operationID:operationID,personal:personal,expectedDigest:expectedDigest) }.value
            var record = prepared.record
            let journal = try journal(); try journal.begin(record); reload()
            do {
                try Task.checkCancellation()
                message = "正在流式传输签名 IPA…"
                // Unique staging path; not the app ID. The install proxy reads
                // the exact same operation-scoped file and cannot reuse old bytes.
                let stagingID = record.stagingID
                try await mux.gateway.sendIpaFileAfc(bundleId:stagingID,fileURL:prepared.path,expectedSize:prepared.size)
                try Task.checkCancellation()
                guard try LocalApplePairing.udid(await mux.core.fetchUDID()) == actual else { throw LocalInstallError.wrongDevice }
                try record.move(.installing); try journal.update(record); reload()
                message = "正在安装应用…"
                try await mux.core.installIpa(bundleId:stagingID)
                try record.move(.acknowledged); try journal.update(record)
            } catch {
                if record.state == .transferring { try? record.move(.transferFailed) }
                else if record.state == .installing { try? record.move(.unknown) }
                if (try? journal.update(record)) != nil, record.state == .transferFailed {
                    await cleanupStaging(record)
                }
                throw error
            }
            await cleanupStaging(record)
            message = "设备已返回安装完成，正在读取安装状态…"
            // This is a device-observed receipt, not an app launch test. Only
            // a successful installation acknowledgement permits this check.
            do {
                let confirmed = try await observe(record, directory:directory)
                try journal.update(confirmed); record = confirmed
                message = "已确认安装回执、应用标识及描述文件集合；尚未验证应用启动。"
            } catch { message = "设备已应答安装完成，但回读证据不完整；未确认续期。" }
            await close()
            await LocalOperationNotices.post(record.state == .observed ? .installObserved : .installUnconfirmed)
            return record
        } catch {
            await close(); message = (error as? LocalInstallError)?.localizedDescription ?? "设备安装未完成或结果待确认，原始 IPA 与历史均保留。"
            await LocalOperationNotices.post(.installUnconfirmed)
            throw error
        }
    }
    private func cleanupStaging(_ record: LocalInstallRecord) async {
        guard record.permitsStagingCleanup,
              let current = try? await mux.core.fetchUDID(),
              (try? LocalApplePairing.udid(current)) == record.device else { return }
        try? await mux.gateway.cleanupIpaStaging(bundleId:record.stagingID)
    }
    private func observe(_ entry: LocalInstallRecord, directory: URL) async throws -> LocalInstallRecord {
        guard entry.state == .acknowledged, let build = entry.build else { throw LocalInstallError.unresolved }
        let matches = try await mux.gateway.installedApplicationMatches(bundleId:entry.bundleIDs[0],applicationID:entry.team+"."+entry.bundleIDs[0],build:build)
        let raw = try await mux.core.dumpProfiles(docsPath:directory.path,mode:.raw)
        let root = URL(fileURLWithPath:raw,isDirectory:true).standardizedFileURL
        guard root.path == directory.appendingPathComponent("Profiles",isDirectory:true).standardizedFileURL.path else { throw LocalInstallError.unresolved }
        var hashes = Set<String>()
        for p in try FileManager.default.contentsOfDirectory(at:root,includingPropertiesForKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]) where p.pathExtension == "mobileprovision" {
            let a = try p.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            guard a.isRegularFile == true, a.isSymbolicLink == false, let n = a.fileSize, n > 0, n <= 4*1024*1024 else { continue }
            hashes.insert(PreparedLocalInstall.hash(try Data(contentsOf:p)))
        }
        var record = entry
        try record.observe(device:try await mux.core.fetchUDID(),appMatches:matches,profiles:hashes)
        return record
    }
    func recordedInstalls() throws -> [LocalInstallRecord] { try journal().load() }
    func recordedOperation(_ id: UUID) throws -> LocalInstallRecord? {
        try journal().load().first(where:{$0.id == id})
    }
    /// Never retry installation during reconciliation. Corroborate the prior
    /// acknowledgement by readback, then clean only its own staging file.
    func reconcile(_ id: UUID) async throws -> LocalInstallRecord {
        guard !busy else { throw LocalInstallError.busy }
        let store = try journal()
        guard let record = try store.load().first(where:{$0.id == id}) else { throw LocalInstallError.unresolved }
        if record.state == .observed { return record }
        guard record.state == .acknowledged else { throw LocalInstallError.unresolved }
        busy = true; defer { busy = false; reload() }
        let directory = try privateDirectory(); defer { try? FileManager.default.removeItem(at:directory) }
        do {
            _ = try await connect(in:directory,expected:record.device)
            let confirmed = try await observe(record,directory:directory)
            try store.update(confirmed); await cleanupStaging(confirmed); await close(); return confirmed
        } catch { await close(); throw error }
    }
    /// A pre-submit interrupted transfer can leave a partial operation-scoped
    /// AFC file. Only explicit cleanup, on the same authorized device, is allowed.
    /// The upstream helper is best-effort: do not claim that storage was freed.
    func retryTransferCleanup(_ id: UUID) async throws {
        guard !busy else { throw LocalInstallError.busy }
        let record = try journal().load().first(where:{$0.id == id})
        guard let record, record.state == .transferFailed else { throw LocalInstallError.unresolved }
        busy = true; defer { busy = false; reload() }
        let directory = try privateDirectory(); defer { try? FileManager.default.removeItem(at:directory) }
        do {
            _ = try await connect(in:directory,expected:record.device)
            try await mux.gateway.cleanupIpaStaging(bundleId:record.stagingID)
            await close(); message = "已尝试清理该次临时传输文件；原始 IPA 与历史保留。"
        } catch { await close(); throw error }
    }
    /// Do not swallow journal errors when renewal review depends on this write.
    func acknowledgeRenewalReview(_ plan: LocalRenewalPlan, operationID: UUID) throws {
        guard !busy, plan.pendingOperation == operationID else { throw LocalInstallError.busy }
        try journal().acknowledgeRenewalReview(operationID: operationID, device: plan.personal?.deviceID,
                                               team: plan.personal?.teamID, bundleIDs: plan.bundleIDs)
        reload()
    }
    /// Explicit acknowledgement permits another manual attempt, but never
    /// creates a success receipt or advances any expiry.
    func acknowledgeReview(_ id: UUID) {
        guard !busy else { return }
        do {
            let store = try journal()
            guard var record = try store.load().first(where:{$0.id == id}),record.unresolved else { throw LocalInstallError.unresolved }
            try record.move(.reviewed); try store.update(record); reload()
            message = "已记录人工核对；未将该次安装标记为成功。"
        } catch { message = LocalInstallError.storage.localizedDescription }
    }
}
