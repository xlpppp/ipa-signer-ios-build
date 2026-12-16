import SwiftUI

struct ServerSnapshotView: View {
    let snapshot: ServerCatalogSnapshot
    @State private var search = ""
    private func matches(_ text: String) -> Bool { search.isEmpty || text.localizedCaseInsensitiveContains(search) }
    var body: some View {
        List {
            Section {
                Label("离线摘要 · 只读", systemImage: "clock.arrow.circlepath").font(.headline)
                Text("同步于 " + snapshot.fetchedAt.formatted(date: .abbreviated, time: .shortened)).font(.caption).foregroundStyle(.secondary)
            }
            Section("应用版本") {
                ForEach(snapshot.apps.filter { matches($0.title + " " + $0.bundleID + " " + $0.version) }) { app in
                    VStack(alignment: .leading, spacing: 4) { Text(app.title).font(.headline); Text(app.bundleID + " · " + app.version).font(.caption).foregroundStyle(.secondary) }
                }
            }
            Section("签名配置") {
                ForEach(snapshot.profiles.filter { matches($0.name + " " + $0.bundlePattern) }) { profile in
                    VStack(alignment: .leading, spacing: 4) { Text(profile.name); Text(profile.bundlePattern + " · " + profile.type).font(.caption).foregroundStyle(.secondary) }
                }
            }
            Section("任务记录") {
                ForEach(snapshot.jobs.filter { matches($0.title + " " + $0.bundleID + " " + $0.status) }) { job in
                    VStack(alignment: .leading, spacing: 5) {
                        HStack { Text(job.title).font(.headline); Spacer(); SigningStatusChip(status: job.status) }
                        Text(job.bundleID).font(.caption).foregroundStyle(.secondary)
                        Text(job.finishedAt ?? job.createdAt).font(.caption2).foregroundStyle(.secondary)
                    }
                }
            }
        }.navigationTitle("服务器历史摘要").searchable(text: $search)
    }
}
