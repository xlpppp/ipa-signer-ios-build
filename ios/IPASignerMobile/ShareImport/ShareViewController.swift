import UIKit
import UniformTypeIdentifiers

final class ShareViewController: UIViewController {
    private let message = UILabel()
    private let save = UIButton(type: .system)
    private let cancel = UIButton(type: .system)
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        message.text = "导入 IPA / DEB 到 IPA Signer 文件库"
        message.numberOfLines = 0
        save.setTitle("导入", for: .normal)
        cancel.setTitle("取消", for: .normal)
        save.addTarget(self, action: #selector(importFile), for: .touchUpInside)
        cancel.addTarget(self, action: #selector(cancelImport), for: .touchUpInside)
        let stack = UIStackView(arrangedSubviews: [message, save, cancel])
        stack.axis = .vertical; stack.spacing = 20
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([stack.leadingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.leadingAnchor, constant: 24), stack.trailingAnchor.constraint(equalTo: view.safeAreaLayoutGuide.trailingAnchor, constant: -24), stack.centerYAnchor.constraint(equalTo: view.centerYAnchor)])
    }
    @objc private func cancelImport() { extensionContext?.cancelRequest(withError: NSError(domain: "IPAImport", code: 1)) }
    @objc private func importFile() {
        let providers = (extensionContext?.inputItems as? [NSExtensionItem] ?? []).flatMap { $0.attachments ?? [] }
        guard providers.count == 1, let provider = providers.first,
              let type = provider.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) == true }) else {
            message.text = "请选择一个本地 IPA 或 DEB 文件。"; return
        }
        save.isEnabled = false; cancel.isEnabled = false
        message.text = "正在复制文件…"
        provider.loadFileRepresentation(forTypeIdentifier: type) { [weak self] url, error in
            let result: Result<Void, Error> = Result {
                if let error { throw error }
                guard let url else { throw SharedImportQueue.Failure.invalid }
                let suggested = provider.suggestedName ?? url.lastPathComponent
                let suffix = url.pathExtension.isEmpty ? (UTType(type)?.preferredFilenameExtension ?? "") : url.pathExtension
                let name = URL(fileURLWithPath: suggested).pathExtension.isEmpty && !suffix.isEmpty ? suggested + "." + suffix : suggested
                try SharedImportQueue.enqueue(url, named: name, into: SharedImportQueue.inbox())
            }
            DispatchQueue.main.async {
                guard let self else { return }
                switch result {
                case .success: self.extensionContext?.completeRequest(returningItems: nil)
                case .failure(let error): self.message.text = error.localizedDescription; self.save.isEnabled = true; self.cancel.isEnabled = true
                }
            }
        }
    }
}
