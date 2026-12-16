import Foundation

struct VerifiedPackageDownload: Identifiable {
    let id: String
    let url: URL
    let filename: String
    let sha256: String
}

enum APTBatchPlan {
    enum PlanError: LocalizedError {
        case nothingSelected, tooMany, missingChecksum, invalidMetadata, duplicateOutput
        var errorDescription: String? {
            switch self {
            case .nothingSelected: return "请先选择至少一个 DEB 软件包。"
            case .tooMany: return "每批最多下载 20 个软件包。"
            case .missingChecksum: return "至少一个软件包缺少 SHA-256，已停止批量下载。"
            case .invalidMetadata: return "软件包名称、版本或下载路径不安全。"
            case .duplicateOutput: return "批量下载出现重复输出文件名。"
            }
        }
    }

    static func plan(packages: [APTPackage], selectedIDs: Set<String>, root: URL,
                     limit: Int = 20) throws -> [VerifiedPackageDownload] {
        guard !selectedIDs.isEmpty else { throw PlanError.nothingSelected }
        guard selectedIDs.count <= limit else { throw PlanError.tooMany }
        var selected: [VerifiedPackageDownload] = []
        var outputNames = Set<String>()
        for package in packages where selectedIDs.contains(package.id) {
            guard package.name.range(of: "^[A-Za-z0-9][A-Za-z0-9.+-]{0,119}$", options: .regularExpression) != nil,
                  package.version.range(of: "^[A-Za-z0-9][A-Za-z0-9.+:~_-]{0,80}$", options: .regularExpression) != nil,
                  let url = APTParser.downloadURL(root: root, filename: package.filename) else {
                throw PlanError.invalidMetadata
            }
            guard let digest = package.sha256,
                  digest.range(of: "^[a-f0-9]{64}$", options: .regularExpression) != nil else {
                throw PlanError.missingChecksum
            }
            let simpleVersion = package.version.replacingOccurrences(of: ":", with: "_")
            let name = package.name + "-" + simpleVersion + "-" + digest.prefix(10) + ".deb"
            guard name.utf8.count <= 180 else { throw PlanError.invalidMetadata }
            guard outputNames.insert(name.lowercased()).inserted else { throw PlanError.duplicateOutput }
            selected.append(VerifiedPackageDownload(id: package.id, url: url, filename: name, sha256: digest))
        }
        guard selected.count == selectedIDs.count else { throw PlanError.invalidMetadata }
        return selected
    }
}
