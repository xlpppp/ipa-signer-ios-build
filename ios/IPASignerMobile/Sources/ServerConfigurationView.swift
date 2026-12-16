import SwiftUI
import UniformTypeIdentifiers

struct ServerConfigurationView: View {
    @ObservedObject var client: MobileAPIClient
    @Environment(\.scenePhase) private var phase
    let replaces: ServerProfileSummary?
    let sourceEpoch: UUID
    private var currentSession: Bool { sourceEpoch == client.signingSessionEpoch }
    @State private var name = ""
    @State private var password = ""
    @State private var certificate: Data?
    @State private var main: Data?
    private struct SelectedProfile: Identifiable {
        let id = UUID()
        let name: String
        let data: Data
    }
    @State private var certificateName = ""
    @State private var mainName = ""
    @State private var extensions: [SelectedProfile] = []
    @State private var revision: String?
    @State private var epoch: UUID?
    @State private var selectedSlot = "main"
    @State private var importer = false
    @State private var busy = false
    @State private var finished = false
    @State private var confirm = false
    @State private var message: String?
    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Label("SIGNING CONFIGURATION", systemImage: "checkmark.shield").font(.caption.weight(.semibold)).tracking(1.3)
                    Text(replaces == nil ? "新建签名配置" : "证书更新").font(.title2.bold())
                    if let replaces { Text("原配置：" + replaces.reviewLabel).font(.footnote) }
                    HStack(spacing: 12) {
                        Label("P12", systemImage: certificate == nil ? "circle" : "checkmark.circle.fill")
                        Label("主描述文件", systemImage: main == nil ? "circle" : "checkmark.circle.fill")
                        Spacer(minLength: 0)
                    }.font(.caption.weight(.semibold))
                    Text("签名材料仅上传至当前私有服务器。替代证书会建立新配置，旧配置及历史任务保持不变。")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .foregroundStyle(.primary).padding(20).frame(maxWidth: .infinity, alignment: .leading)
                .signerHero()
                .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0)).listRowBackground(Color.clear)
            }
            Section("配置与证书") {
                TextField("配置名称", text: $name)
                importRow("P12 / PFX 证书", filename: certificateName, slot: "p12", symbol: "creditcard")
                SecureField("P12 密码（仅本次提交）", text: $password)
            }.disabled(busy || finished)
            Section("描述文件") {
                importRow("主程序描述文件", filename: mainName, slot: "main", symbol: "app.badge.checkmark")
                ForEach(extensions) { file in
                    HStack(spacing: 12) {
                        Image(systemName: "puzzlepiece.extension.fill").foregroundStyle(Color.accentColor)
                        VStack(alignment: .leading, spacing: 4) {
                            Text(file.name).font(.subheadline).lineLimit(2)
                            Text("扩展描述文件").font(.caption).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 0)
                        Button(role: .destructive) { extensions.removeAll { $0.id == file.id } } label: {
                            SignerGlyph(icon: "ActionDelete").frame(minWidth: 44, minHeight: 44)
                        }.buttonStyle(.borderless).accessibilityLabel("移除扩展描述文件：" + file.name)
                    }
                }
                Button { select("extension") } label: { SignerActionLabel(title: "添加扩展描述文件（\(extensions.count)/15）", systemImage: "plus.circle") }.disabled(extensions.count >= 15)
            }.disabled(busy || finished)
            Section {
                Button { confirm = true } label: {
                    SignerActionLabel(title: "提交服务器配置", systemImage: "checkmark.shield.fill").frame(maxWidth: .infinity)
                }.buttonStyle(.borderedProminent).disabled(!canSubmit)
                if busy { ProgressView("正在创建签名配置…") }
                if let message { Text(message).font(.footnote).foregroundStyle(.secondary) }
                if finished { Text("返回应用库刷新配置；不会自动删除旧配置。") .font(.caption).foregroundStyle(.secondary) }
            }
        }.disabled(!currentSession).navigationTitle(replaces == nil ? "新增签名配置" : "证书更换")
        .task {
            guard currentSession else { return }; let current = sourceEpoch; epoch = current
            if let replaces { name = replaces.name + " - 新证书"; do {
                let value = try await client.profileMaintenanceState(profileID: replaces.id, expectedEpoch: sourceEpoch)
                if current == client.signingSessionEpoch { revision = value.revision }
            } catch { message = error.localizedDescription } }
        }
        .onDisappear { clearMaterials() }
        .onChange(of: phase) { value in if value != .active { confirm = false } }
        .onChange(of: client.signingSessionEpoch) { _ in clearMaterials(); confirm = false; importer = false; finished = true; message = "服务器已切换，请返回重新选择配置。" }
        .fileImporter(isPresented: $importer, allowedContentTypes: [.item]) { result in
            do {
                guard currentSession, epoch == client.signingSessionEpoch, !busy, !finished else { return }
                let url = try result.get(); let access = url.startAccessingSecurityScopedResource(); defer { if access { url.stopAccessingSecurityScopedResource() } }
                let info = try url.resourceValues(forKeys: [.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
                let limit = selectedSlot == "p12" ? 4_194_304 : 2_097_152
                let allowed = selectedSlot == "p12" ? ["p12","pfx"] : ["mobileprovision"]
                guard allowed.contains(url.pathExtension.lowercased()), info.isRegularFile == true, info.isSymbolicLink == false,
                      let size = info.fileSize, (1...limit).contains(size) else { throw ServerConfigurationBody.Failure.invalid }
                let data = try Data(contentsOf: url); guard data.count == size else { throw ServerConfigurationBody.Failure.invalid }
                switch selectedSlot {
                case "p12":
                    if let certificate, certificate != data { password = "" }
                    certificate = data; certificateName = url.lastPathComponent
                case "main":
                    guard !extensions.contains(where: { $0.data == data }) else { message = "此文件已选作扩展描述文件，主程序选择未变。"; return }
                    main = data; mainName = url.lastPathComponent
                default:
                    guard data != main, !extensions.contains(where: { $0.data == data }) else { message = "该描述文件已选用，未重复添加。"; return }
                    guard extensions.count < 15 else { return }
                    extensions.append(SelectedProfile(name: url.lastPathComponent, data: data))
                }
                if replaces == nil || revision != nil { message = nil }
            } catch { message = error.localizedDescription }
        }
        .confirmationDialog("将签名材料上传至当前私有服务器？", isPresented: $confirm, titleVisibility: .visible) {
            Button("确认创建配置") { Task { await submit() } }
        } message: {
            Text("\(name)\n证书：\(certificateName)\n主描述文件：\(mainName)\n扩展：\(extensions.count) 份")
        }
    }
    private var canSubmit: Bool {
        currentSession && phase == .active && !finished && !busy && certificate != nil && main != nil && !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !password.isEmpty && epoch == sourceEpoch && (replaces == nil || revision != nil)
    }
    private func clearMaterials() {
        password = ""; certificate = nil; main = nil; extensions = []; certificateName = ""; mainName = ""
    }
    private func importRow(_ title: String, filename: String, slot: String, symbol: String) -> some View {
        Button { select(slot) } label: {
            HStack(spacing: 12) {
                SignerIcon(symbol: symbol, color: .accentColor)
                    .frame(width: 40, height: 40).background(Color.accentColor.opacity(0.10), in: RoundedRectangle(cornerRadius: 10))
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(.primary)
                    Text(filename.isEmpty ? "点击选择文件" : filename).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer(minLength: 0)
                Image(systemName: filename.isEmpty ? "plus.circle" : "checkmark.circle.fill").foregroundStyle(filename.isEmpty ? Color.accentColor : Color.green)
            }.padding(.vertical, 4)
        }.buttonStyle(.plain)
    }
    private func select(_ slot: String) { selectedSlot = slot; importer = true }
    @MainActor private func submit() async {
        guard canSubmit, let certificate, let main else { return }
        busy = true; defer { busy = false; password = "" }
        do {
            let receipt = try await client.createServerConfiguration(name:name,password:password,certificate:certificate,main:main,extensions:extensions.map(\.data),replaces:replaces?.id,revision:revision)
            guard currentSession else { return }
            finished = true; message = "已创建服务器配置（\(receipt.extension_count) 个扩展）。"
            clearMaterials()
        } catch { finished = true; clearMaterials(); message = "提交未确认，请返回刷新配置，不要直接重试。" + error.localizedDescription }
    }
}
