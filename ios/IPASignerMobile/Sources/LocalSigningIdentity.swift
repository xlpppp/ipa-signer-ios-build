import Foundation
import Security
import CryptoKit

/// In-memory PKCS#12 identity and real Security.framework signing primitive.
/// This is not a Mach-O CodeDirectory/CMS assembler or IPA installer.
// Immutable SecKey references and certificate data. Manual signing transfers
// the identity to one worker; it is never persisted or mutated by this class.
final class LocalSigningIdentity: @unchecked Sendable {
    enum Failure: LocalizedError {
        case invalidFile, importFailed, ambiguousIdentity, keyUnavailable, notAuthorized, unsupportedKey, signatureFailed
        var errorDescription: String? {
            switch self {
            case .invalidFile: return "请选择有效的 P12/PFX 文件（不超过 8 MiB）。"
            case .importFailed: return "证书导入失败：请检查 P12 密码和文件格式。"
            case .ambiguousIdentity: return "P12 必须包含唯一签名身份。"
            case .keyUnavailable: return "无法读取签名私钥或证书公钥。"
            case .notAuthorized: return "签名证书不在所有选定描述文件的共同授权范围内。"
            case .unsupportedKey: return "当前签名密钥算法不受支持。"
            case .signatureFailed: return "本机签名或公钥验证失败。"
            }
        }
    }
    let certificateSHA256: String
    let certificateDER: Data
    let certificateChain: [Data]
    let keyKind: NativeDetachedCMS.KeyKind
    private let privateKey: SecKey
    private let publicKey: SecKey
    private let algorithm: SecKeyAlgorithm

    private init(identity: SecIdentity, chain: [SecCertificate]) throws {
        var certificate: SecCertificate?
        var key: SecKey?
        guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess,
              let cert = certificate,
              SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess,
              let secret = key, let pub = SecCertificateCopyKey(cert) else { throw Failure.keyUnavailable }
        let supported: [SecKeyAlgorithm] = [.rsaSignatureMessagePKCS1v15SHA256, .ecdsaSignatureMessageX962SHA256]
        guard let alg = supported.first(where: {
            SecKeyIsAlgorithmSupported(secret, .sign, $0) && SecKeyIsAlgorithmSupported(pub, .verify, $0)
        }) else { throw Failure.unsupportedKey }
        privateKey = secret; publicKey = pub; algorithm = alg
        let der = SecCertificateCopyData(cert) as Data
        certificateDER = der
        certificateChain = chain.map { SecCertificateCopyData($0) as Data }.filter { $0 != der }
        keyKind = alg == .rsaSignatureMessagePKCS1v15SHA256 ? .rsa : .ecdsa
        certificateSHA256 = SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
    }

    static func load(_ url: URL, password: String, authorizedCertificates: Set<String>) throws -> LocalSigningIdentity {
        guard !authorizedCertificates.isEmpty else { throw Failure.notAuthorized }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard url.isFileURL, ["p12", "pfx"].contains(url.pathExtension.lowercased()),
              values.isRegularFile == true, values.isSymbolicLink == false,
              let size = values.fileSize, size > 0, size <= 8 * 1024 * 1024 else { throw Failure.invalidFile }
        let handle = try FileHandle(forReadingFrom: url); defer { try? handle.close() }
        let bytes = try handle.read(upToCount: 8 * 1024 * 1024 + 1) ?? Data()
        guard bytes.count == size else { throw Failure.invalidFile }
        return try load(data: bytes, password: password, authorizedCertificates: authorizedCertificates)
    }

    /// Generated personal-team material is read in memory, never written into the manual P12 library.
    static func load(data bytes: Data, password: String, authorizedCertificates: Set<String>? = nil) throws -> LocalSigningIdentity {
        guard !bytes.isEmpty, bytes.count <= 8 * 1024 * 1024 else { throw Failure.invalidFile }
        var raw: CFArray?
        let options = [kSecImportExportPassphrase as String: password] as CFDictionary
        guard SecPKCS12Import(bytes as CFData, options, &raw) == errSecSuccess,
              let items = raw as? [[String: Any]] else { throw Failure.importFailed }
        let identities = items.compactMap { $0[kSecImportItemIdentity as String] }
        guard identities.count == 1 else { throw Failure.ambiguousIdentity }
        let value = identities[0] as CFTypeRef
        guard CFGetTypeID(value) == SecIdentityGetTypeID() else { throw Failure.importFailed }
        let identity = value as! SecIdentity // CF runtime type checked above
        let chain = items.first?[kSecImportItemCertChain as String] as? [SecCertificate] ?? []
        let result = try LocalSigningIdentity(identity: identity, chain: chain)
        if let authorizedCertificates { guard authorizedCertificates.contains(result.certificateSHA256) else { throw Failure.notAuthorized } }
        // Prove that this identity can actually sign and that its certificate key verifies.
        _ = try result.signAndVerify(Data(("IPA-Signer identity proof v1:" + UUID().uuidString).utf8))
        return result
    }

    /// Build detached RFC 5652 CMS using the same verified private identity.
    /// SHA-256 Apple hash agility included; Apple trust validation remains outside this API.
    func detachedCMS(for codeDirectory: Data) throws -> Data {
        try NativeDetachedCMS.make(content: codeDirectory, certificate: certificateDER, chain: certificateChain,
                                   kind: keyKind, digest: { Data(SHA256.hash(data: $0)) }, appleHashAgility: true, sign: signAndVerify)
    }

    /// Signs exact message bytes, not a precomputed digest.
    func signAndVerify(_ message: Data) throws -> Data {
        guard !message.isEmpty, message.count <= 16 * 1024 * 1024 else { throw Failure.signatureFailed }
        var failure: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(privateKey, algorithm, message as CFData, &failure) else {
            _ = failure?.takeRetainedValue()
            throw Failure.signatureFailed
        }
        guard SecKeyVerifySignature(publicKey, algorithm, message as CFData, sig, nil) else { throw Failure.signatureFailed }
        return sig as Data
    }
}
