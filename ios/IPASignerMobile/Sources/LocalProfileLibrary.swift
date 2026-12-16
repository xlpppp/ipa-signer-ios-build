import Foundation
import CryptoKit

/// Private, atomic, per-component-set storage of original CMS files. No P12 or password.
enum LocalProfileLibrary {
    private struct Record: Codable { let schema: Int; let ids: [String]; let profiles: [Data]; var presentation: LocalProfilePresentation? = nil }
    private static let maxBytes = 24 * 1024 * 1024
    private static func location(_ ids: [String]) throws -> URL {
        let sorted = ids.sorted()
        guard !sorted.isEmpty, sorted.count <= 32, Set(sorted).count == sorted.count,
              sorted.allSatisfy({ $0.utf8.count <= 255 && $0.range(of: "^[A-Za-z0-9_-]+(?:\\.[A-Za-z0-9_-]+)+$",options:.regularExpression) != nil }) else { throw LocalProfileMetadata.Failure.invalid }
        let dir = try directory()
        let key = SHA256.hash(data:Data(sorted.joined(separator:"\n").utf8)).map{String(format:"%02x",$0)}.joined()
        return dir.appendingPathComponent(key+".json")
    }
    private static func directory() throws -> URL {
        let fm = FileManager.default
        var dir = try fm.url(for:.applicationSupportDirectory,in:.userDomainMask,appropriateFor:nil,create:true).appendingPathComponent("LocalProfileSets",isDirectory:true)
        try fm.createDirectory(at:dir,withIntermediateDirectories:true,attributes:[.protectionKey:FileProtectionType.complete])
        let info = try dir.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
        guard info.isDirectory == true, info.isSymbolicLink == false else { throw LocalProfileMetadata.Failure.invalid }
        var values = URLResourceValues(); values.isExcludedFromBackup = true; try dir.setResourceValues(values)
        return dir
    }
    // Only metadata is surfaced to the settings UI. Original CMS remains in the private library.
    struct Summary: Identifiable {
        let id: String
        let ids: [String]
        let team: String
        let expiry: Date
        let commonDevices: Int?
        let development: Bool
        let profileSHA256: [String]
        let presentation: LocalProfilePresentation
        var title: String { presentation.title(fallback: ids.first ?? id) }
    }
    static func profileDigests(_ profiles: [LocalProfileMetadata]) -> [String] {
        profiles.map { SHA256.hash(data: $0.rawCMS).map { String(format: "%02x", $0) }.joined() }.sorted()
    }
    /// Bind a confirmation to the old and proposed CMS bytes, not just the
    /// component IDs. An empty proposed set represents removal.
    struct ChangeApproval: Equatable {
        let ids: [String]
        let stored: [String]
        let proposed: [String]

        init(ids: [String], proposed: [LocalProfileMetadata]) throws {
            self.ids = ids.sorted()
            stored = LocalProfileLibrary.profileDigests(try LocalProfileLibrary.load(ids: ids))
            self.proposed = LocalProfileLibrary.profileDigests(proposed)
        }
    }
    static func summaries() throws -> [Summary] {
        let root = try directory()
        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey], options: [.skipsHiddenFiles])
        guard files.count <= 64 else { throw LocalProfileMetadata.Failure.invalid }
        return try files.filter { $0.pathExtension == "json" }.map { url in
            let values = try url.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            guard values.isRegularFile == true, values.isSymbolicLink == false,
                  let size = values.fileSize, size > 0, size <= maxBytes else { throw LocalProfileMetadata.Failure.invalid }
            let record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
            guard try location(record.ids) == url else { throw LocalProfileMetadata.Failure.invalid }
            let profiles = try load(ids: record.ids)
            guard let first = profiles.first, let expiry = profiles.map(\.expires).min(),
                  Set(profiles.map(\.team)).count == 1, Set(profiles.map(\.development)).count == 1 else { throw LocalProfileMetadata.Failure.invalid }
            let limited = profiles.filter { !$0.allDevices }
            let common = limited.first.map { initial in limited.dropFirst().reduce(initial.devices) { $0.intersection($1.devices) }.count }
            return Summary(id: url.deletingPathExtension().lastPathComponent, ids: record.ids, team: first.team, expiry: expiry, commonDevices: common, development: first.development, profileSHA256: profileDigests(profiles), presentation: record.presentation.flatMap { $0.valid ? $0 : nil } ?? .empty)
        }.sorted { $0.ids.joined(separator: "|") < $1.ids.joined(separator: "|") }
    }
    /// Re-evaluate original CMS bytes at selection time. Candidate IDs are
    /// taken from one saved set, never synthesized or combined across sets.
    static func reusableProfiles(ids: [String], savedIDs: [String], exactOnly: Bool) throws -> [LocalProfileMetadata] {
        guard LocalProfileReusePolicy.permits(requested: ids, saved: savedIDs, exactOnly: exactOnly) else { throw LocalProfileMetadata.Failure.invalid }
        let selected = try load(ids: savedIDs).filter { profile in
            ids.contains { profile.appID == profile.team + "." + $0 }
        }
        guard selected.count == ids.count, LocalProfilePlan.evaluate(ids: ids, profiles: selected).completeMetadata else { throw LocalProfileMetadata.Failure.invalid }
        return selected
    }
    static func reusableSets(ids: [String], exactOnly: Bool) throws -> [Summary] {
        try summaries().compactMap { summary -> Summary? in
            guard LocalProfileReusePolicy.permits(requested: ids, saved: summary.ids, exactOnly: exactOnly),
                  let profiles = try? reusableProfiles(ids: ids, savedIDs: summary.ids, exactOnly: exactOnly),
                  let expiry = profiles.map(\.expires).min() else { return nil }
            let limited = profiles.filter { !$0.allDevices }
            let devices = limited.first.map { initial in limited.dropFirst().reduce(initial.devices) { $0.intersection($1.devices) }.count }
            return Summary(id: summary.id, ids: summary.ids, team: summary.team, expiry: expiry, commonDevices: devices, development: summary.development, profileSHA256: profileDigests(profiles), presentation: summary.presentation)
        }.sorted {
            let a = Set($0.ids) == Set(ids), b = Set($1.ids) == Set(ids)
            if a != b { return a }
            if $0.presentation.favorite != $1.presentation.favorite { return $0.presentation.favorite }
            if $0.expiry != $1.expiry { return $0.expiry > $1.expiry }
            return $0.id < $1.id
        }
    }
    static func save(ids: [String], profiles matching: [LocalProfileMetadata]) throws {
        guard LocalProfilePlan.evaluate(ids: ids, profiles: matching, requireExactSelection: true).completeMetadata else {
            throw LocalProfileMetadata.Failure.invalid
        }
        let url = try location(ids)
        var presentation: LocalProfilePresentation?
        if FileManager.default.fileExists(atPath:url.path) {
            let old = try load(ids:ids)
            // Preserve display settings only for the same authorization team.
            if Set(old.map(\.team)) == Set(matching.map(\.team)) {
                presentation = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url)).presentation
            }
        }
        else { guard try FileManager.default.contentsOfDirectory(atPath:url.deletingLastPathComponent().path).count < 64 else { throw LocalProfileMetadata.Failure.invalid } }
        let data = try JSONEncoder().encode(Record(schema:1,ids:ids.sorted(),profiles:matching.map(\.rawCMS),presentation:presentation))
        guard data.count <= maxBytes else { throw LocalProfileMetadata.Failure.tooLarge }
        try data.write(to:url,options:[.atomic,.completeFileProtection])
    }
    static func updatePresentation(_ approved: Summary, value: LocalProfilePresentation) throws {
        guard value.valid else { throw LocalProfileMetadata.Failure.invalid }
        let url = try location(approved.ids)
        let original = try load(ids: approved.ids)
        guard !original.isEmpty, profileDigests(original) == approved.profileSHA256,
              url.deletingPathExtension().lastPathComponent == approved.id else { throw LocalProfileMetadata.Failure.invalid }
        var record = try JSONDecoder().decode(Record.self, from: Data(contentsOf: url))
        guard (record.presentation ?? .empty) == approved.presentation else { throw LocalProfileMetadata.Failure.invalid }
        record.presentation = value
        let data = try JSONEncoder().encode(record)
        guard data.count <= maxBytes else { throw LocalProfileMetadata.Failure.tooLarge }
        try data.write(to: url, options: [.atomic, .completeFileProtection])
    }
    static func load(ids:[String]) throws -> [LocalProfileMetadata] {
        let url = try location(ids)
        guard FileManager.default.fileExists(atPath:url.path) else { return [] }
        let values = try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false, let size = values.fileSize, size > 0, size <= maxBytes else { throw LocalProfileMetadata.Failure.invalid }
        let record = try JSONDecoder().decode(Record.self,from:Data(contentsOf:url))
        guard record.schema == 1, record.ids == ids.sorted(), record.profiles.count == ids.count else { throw LocalProfileMetadata.Failure.invalid }
        let profiles = try record.profiles.map(LocalProfileMetadata.decode)
        guard Set(profiles.map{String($0.appID.dropFirst($0.team.count+1))}) == Set(ids) else { throw LocalProfileMetadata.Failure.invalid }
        return profiles // expiry/authorization evaluated again at each use
    }
    static func remove(ids:[String]) throws {
        let url = try location(ids)
        if FileManager.default.fileExists(atPath:url.path) { _ = try load(ids:ids); try FileManager.default.removeItem(at:url) }
    }
}
