import SwiftUI
import UniformTypeIdentifiers

struct ServerProfileMaintenanceView: View {
    let profile: ServerProfileSummary
    @ObservedObject var client: MobileAPIClient
    let sourceEpoch: UUID
    private var currentSession: Bool { sourceEpoch == client.signingSessionEpoch }
    @State private var revision: String?
    @State private var epoch: UUID?
    @State private var uploads: [String: Data] = [:]
    @State private var filenames: [String: String] = [:]
    @State private var selectedSlot = "main"
    @State private var importer = false
    @State private var confirm = false
    @State private var busy = false
    @State private var message: String?
    @State private var health: ServerProfileHealth?
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Label("更新描述文件", systemImage: "arrow.triangle.2.circlepath").font(.caption.weight(.semibold))
                    Text(profile.name).font(.title2.bold())
                    Text(profile.bundle_pattern).font(.footnote).foregroundStyle(.secondary)
                    Text("\(uploads.count) / \(1 + profile.extensions.count) 份文件已选择").font(.caption.weight(.medium))
                }.foregroundStyle(.primary).padding(20).frame(maxWidth: .infinity, alignment: .leading)
                    .signerHero()
                    .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0)).listRowBackground(Color.clear)
            }
            Section("主程序") { slot(profile.bundle_pattern, id: "main") }
            if !profile.extensions.isEmpty {
                Section("扩展描述文件") { ForEach(profile.extensions) { ext in slot(ext.bundle_pattern, id: ext.id) } }
            }
            Section("证书与描述文件状态") {
                Button { Task { await inspectHealth() } } label: { SignerActionLabel(title: "检查证书有效期与匹配", systemImage: "checkmark.shield") }.disabled(busy)
                if let health {
                    LabeledContent("P12", value: ServerProfileHealth.label(health.certificate_status))
                    if let expiry = health.certificate_expires_at { LabeledContent("证书到期", value: expiry).font(.caption) }
                    ForEach(health.components) { part in
                        VStack(alignment: .leading) { Text(part.id == "main" ? "主程序" : String(part.id.prefix(12))); Text(ServerProfileHealth.label(part.status) + " · " + ServerProfileHealth.label(part.certificate_match)).font(.caption); Text(part.expiration ?? "到期未知").font(.caption2) }
                    }
                    Text("仅检查本地证书及描述文件字节；Apple 吊销、信任链、实际安装均未核验。") .font(.caption).foregroundStyle(.secondary)
                }
            }
            Section("保存变更") {
                Text("只更新原有授权，保持主/扩展绑定和服务器 P12 不变。旧描述文件保留。不要同时在 Web 修改此配置。") .font(.caption)
                Button { confirm = true } label: { SignerActionLabel(title: "提交 \(uploads.count) 份描述文件", systemImage: "checkmark.shield.fill").frame(maxWidth: .infinity) }.buttonStyle(.borderedProminent).disabled(busy || uploads.isEmpty || revision == nil || epoch != client.signingSessionEpoch)
                Button(signerTitle: "重新读取配置状态") { Task { await load() } }.disabled(busy)
                if let message { Text(message).font(.caption) }
            }
        }.disabled(!currentSession).navigationTitle("描述文件更新")
        .task { await load() }
        .onChange(of: client.signingSessionEpoch) { _ in uploads = [:]; filenames = [:]; revision = nil; health = nil; confirm = false; importer = false; message = "服务器已切换，请返回重新选择配置。" }
        .onDisappear { uploads = [:]; filenames = [:] }
        .fileImporter(isPresented: $importer, allowedContentTypes: [.item]) { result in
            do {
                guard currentSession, epoch == client.signingSessionEpoch, revision != nil else { throw MobileAPIError.invalidServer }
                let url = try result.get()
                let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                let info = try url.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
                guard url.pathExtension.lowercased() == "mobileprovision", info.isRegularFile == true, info.isSymbolicLink == false,
                      let size = info.fileSize, (1...2_097_152).contains(size), uploads.count < 16 || uploads[selectedSlot] != nil else { throw ProfileUploadBody.Failure.invalid }
                let data = try Data(contentsOf: url)
                guard data.count == size else { throw ProfileUploadBody.Failure.invalid }
                uploads[selectedSlot] = data; filenames[selectedSlot] = url.lastPathComponent
            } catch { message = error.localizedDescription }
        }
        .confirmationDialog("更新服务器选定描述文件？", isPresented: $confirm) {
            Button("确认更新") { Task { await save() } }
        }
    }
    private func slot(_ label: String, id: String) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: id == "main" ? "app.dashed" : "puzzlepiece.extension").font(.title3).foregroundStyle(Color.accentColor)
            VStack(alignment: .leading, spacing: 5) {
                Text(label).font(.subheadline.weight(.medium))
                if let filename = filenames[id] { Text(filename).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                Button(signerTitle: uploads[id] == nil ? "选择描述文件" : "重新选择") { selectedSlot = id; importer = true }.buttonStyle(.borderless).disabled(busy || revision == nil)
            }
            Spacer(minLength: 0)
            if uploads[id] != nil { Button(role: .destructive) { uploads.removeValue(forKey: id); filenames.removeValue(forKey: id) } label: { SignerGlyph(icon: SignerActionIcon.forSymbol("minus.circle")).accessibilityLabel("取消选择") }.buttonStyle(.borderless).disabled(busy) }
        }.padding(.vertical, 5)
    }
    @MainActor private func load() async {
        guard currentSession, !busy else { return }; busy = true; defer { busy = false }
        revision = nil; health = nil; uploads = [:]; filenames = [:]; let current = client.signingSessionEpoch
        do { let value = try await client.profileMaintenanceState(profileID: profile.id); guard current == client.signingSessionEpoch else { return }; epoch = current; revision = value.revision; message = nil }
        catch { message = error.localizedDescription }
    }
    @MainActor private func inspectHealth() async {
        guard currentSession, !busy else { return }; busy = true; defer { busy = false }
        health = nil
        do { let result = try await client.profileHealth(profileID: profile.id, expectedEpoch: sourceEpoch); if currentSession { health = result; message = nil } }
        catch { if currentSession { message = error.localizedDescription } }
    }
    @MainActor private func save() async {
        guard currentSession, !busy, let revision, epoch == client.signingSessionEpoch else { return }; busy = true; defer { busy = false }
        do { let receipt = try await client.replaceServerProfiles(profileID: profile.id, revision: revision, uploads: uploads); guard currentSession else { return }; self.revision = receipt.revision; health = nil; uploads = [:]; filenames = [:]; message = "已确认服务器更新 \(receipt.updated.count) 份描述文件。返回同步页刷新。" }
        catch { self.revision = nil; message = "未确认更新；重新读取配置后再操作。" + error.localizedDescription }
    }
}
