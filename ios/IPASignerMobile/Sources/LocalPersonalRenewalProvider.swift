import Foundation
import CryptoKit

/// The existing background scheduler uses this provider only for explicitly
/// enrolled, device-bound Personal Team plans. No Apple ID password is stored.
@MainActor final class LocalPersonalRenewalProvider: LocalRenewalProvider {
    private let installer = LocalDeviceInstaller.shared
    private let accounts = SideSignAccountService.shared
    private static func bindingMatches(_ record: PersonalProvisionRecord, plan: LocalRenewalPlan, binding: LocalPersonalRenewalBinding) -> Bool {
        record.accountAlias == plan.accountAlias && record.team == binding.teamID &&
        record.deviceID == binding.deviceID && record.remap == binding.remap &&
        record.sourceName == plan.sourceName && record.sourceSHA256 == plan.sourceSHA256 &&
        record.targetIDs == plan.bundleIDs && record.installReference != nil &&
        plan.acceptsArtifact(id:record.id,digest:record.outputSHA256)
    }
    static func receipt(_ installed: LocalInstallRecord, plan: LocalRenewalPlan, operationID: UUID) throws -> LocalRenewalOutcome {
        guard let binding = plan.personal, installed.id == operationID, installed.state == .observed,
              let at = installed.acknowledgedAt, let id = installed.personalRecordID else { return .needsReview }
        let record = try PersonalProvisionRecord.load(id)
        let hashes = Set(record.profiles.map { SHA256.hash(data:$0).map { String(format:"%02x",$0) }.joined() })
        guard bindingMatches(record,plan:plan,binding:binding), installed.device == binding.deviceID,
              installed.team == binding.teamID, installed.artifactName == record.outputName,
              installed.artifactSHA256 == record.outputSHA256, installed.bundleIDs == plan.bundleIDs,
              Set(installed.profileSHA256) == hashes, installed.profileExpiry == record.earliestExpiry else { return .needsReview }
        return .installed(.init(operationID:operationID,accountAlias:plan.accountAlias,sourceSHA256:plan.sourceSHA256,bundleIDs:plan.bundleIDs,teamID:binding.teamID,installedAt:at,earliestExpiry:installed.profileExpiry))
    }
    func refresh(plan: LocalRenewalPlan, operationID: UUID) async throws -> LocalRenewalOutcome {
        guard let binding = plan.personal, !installer.busy, !accounts.busy else { return .deferred }
        // No new Apple writes if the device connection is unavailable.
        do { _ = try await installer.probe(expected:binding.deviceID) }
        catch { return .deferred }
        try Task.checkCancellation()
        // A separately installed update must be adopted before the old source
        // can run again. This does not block other apps on the same account.
        if plan.requiresInstallAdoption(records:try installer.recordedInstalls()) { return .sourceUpdateRequired }
        let vault = DocumentVault()
        guard let original = vault.files.first(where:{$0.name == plan.sourceName}),
              ["user-original","unclassified","server-original"].contains(vault.classification(original)) else { return .deferred }
        let request: PersonalSignRequest
        do {
            request = try await Task.detached(priority:.userInitiated) {
                try PersonalSignRequest.preview(source:original.url,accountAlias:plan.accountAlias,team:binding.teamID,remap:binding.remap,device:binding.deviceID)
            }.value
        } catch { return .deferred }
        guard request.sourceSHA256 == plan.sourceSHA256, request.plan.targetIDs == plan.bundleIDs else { return .deferred }
        var record: PersonalProvisionRecord?
        // The initial action approves only the selected artifact. Missing or
        // expired bytes must never trigger a new Apple request or another ID.
        let candidates = plan.requiresInitialArtifact ? [binding.initialArtifactID] :
            plan.attempts.reversed().filter { $0.state == .deferred }.map(\.id) + [binding.initialArtifactID]
        for id in candidates {
            guard let candidate = try? PersonalProvisionRecord.load(id),
                  Self.bindingMatches(candidate,plan:plan,binding:binding),
                  candidate.earliestExpiry > max(Date(),plan.installedExpiry ?? .distantPast),
                  vault.files.contains(where:{$0.name == candidate.outputName}) else { continue }
            if record == nil || candidate.earliestExpiry > record!.earliestExpiry { record = candidate }
        }
        if record == nil {
            guard !plan.requiresInitialArtifact else { return .deferred }
            guard !accounts.busy else { return .deferred }
            guard accounts.hasUsableStoredSession(alias:plan.accountAlias) else { return .authenticationRequired }
            try Task.checkCancellation()
            record = await accounts.provisionAndSign(request,vault:vault,storedAccount:true,recordID:operationID)
            // A failed Apple write may have taken effect; do not silently replay.
            guard record != nil else { return .needsReview }
        }
        guard let record, Self.bindingMatches(record,plan:plan,binding:binding),
              let file = vault.files.first(where:{$0.name == record.outputName}) else { return .needsReview }
        // Apple can return an existing profile rather than extending it.
        // Do not replace a still-valid installation with a non-extending grant.
        guard record.earliestExpiry > (plan.installedExpiry ?? .distantPast) else { return .deferred }
        try Task.checkCancellation()
        if plan.requiresInstallAdoption(records:try installer.recordedInstalls()) { return .sourceUpdateRequired }
        do {
            let installed = try await installer.install(file,vault:vault,personal:record,operationID:operationID,expectedPersonal:record.installReference)
            return try Self.receipt(installed,plan:plan,operationID:operationID)
        } catch {
            // The installer journals .installing before submitting a command.
            // Only a durable pre-submit state (or no record) permits retry.
            let saved = try installer.recordedOperation(operationID)
            if saved == nil || saved?.state == .transferFailed || saved?.state == .transferring { return .deferred }
            return .needsReview
        }
    }
    func reconcile(plan: LocalRenewalPlan, operationID: UUID) async throws -> LocalRenewalOutcome {
        // No Apple writes or reinstallation are performed in this path.
        let installed = try await installer.reconcile(operationID)
        return try Self.receipt(installed,plan:plan,operationID:operationID)
    }
}
