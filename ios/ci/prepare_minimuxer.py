#!/usr/bin/env python3
"""Pinned, disposable source preparation for the external LocalDevVPN adapter.
No pairing credentials, network configuration, device commands or signing keys.
"""
from pathlib import Path
import json, re, shutil, subprocess, tempfile

PINS = {
    'Minimuxer': ('SideStore/minimuxer', '12be70dc2627307a16bfd2dc7a009080d5bec909'),
    'RemotePairingKit': ('mahee96/RemotePairingKit', 'e3f70d16c0c551540a533a39d540e78e5b0a60a8'),
}


def replace_once(text, old, new):
    if text.count(old) != 1:
        raise ValueError('Pinned minimuxer source layout changed')
    return text.replace(old, new, 1)


def pin_manifests(root_manifest, gateway_manifest):
    root_manifest = replace_once(root_manifest, '.upToNextMajor(from: "0.9.0")', 'exact: "0.9.20"')
    gateway_manifest = replace_once(gateway_manifest, '.package(url: "https://github.com/mahee96/RemotePairingKit.git", branch: "main")', '.package(path: "../../RemotePairingKit")')
    return root_manifest, gateway_manifest


def suppress_logging(text):
    for fn in ('debugLog', 'verboseLog'):
        anchor = f'func {fn}(_ text: @autoclosure () -> String) {{'
        if text.count(anchor) != 1:
            raise ValueError('Pinned minimuxer logging layout changed')
        start = text.index(anchor) + len(anchor)
        end = text.index('\n}', start)
        text = text[:start] + '\n    #if IPA_SIGNER_UNSAFE_UPSTREAM_LOGGING' + text[start:end] + '\n    #endif' + text[end:]
    return text


def install_lookup(api, implementation):
    """Expose a narrow, read-only installation-proxy lookup on the iDevice backend.
    Never invoke debug services, access the app container or change the device.
    Missing entitlements or build attributes mean evidence is insufficient.
    """
    api = replace_once(api, '    func fetchUDID() async throws -> String\n', '    func fetchUDID() async throws -> String\n    func installedApplicationMatches(bundleId: String, applicationID: String, build: String) async throws -> Bool\n')
    api = replace_once(api, 'public extension DeviceGatewayAPI {', '''public extension DeviceGatewayAPI {
    func installedApplicationMatches(bundleId: String, applicationID: String, build: String) async throws -> Bool { false }
''')
    anchor = '    private func getAppPaths(appId: String) throws -> (container: String, bundlePath: String, executableName: String?) {'
    method = '''    public func installedApplicationMatches(bundleId: String, applicationID: String, build: String) async throws -> Bool {
        try await withFFIDispatch {
            try self.performWithEitherService(
                connectRP: installation_proxy_connect_rsd,
                connectLockdown: installation_proxy_connect,
                cleanup: installation_proxy_client_free,
                serviceName: "instproxy"
            ) { client in
                var result: UnsafeMutableRawPointer? = nil
                var count: Int = 0
                try bundleId.withCString { ptr in
                    var ids: [UnsafePointer<Int8>?] = [ptr]
                    if let err = installation_proxy_get_apps(client, nil, &ids, 1, &result, &count) {
                        idevice_error_free(err)
                        throw IdeviceGatewayError(.serviceError, reason: "Installed application lookup failed")
                    }
                }
                guard let result else { return false }
                let rows = result.assumingMemoryBound(to: plist_t?.self)
                defer {
                    for i in 0..<count { if let row = rows[i] { plist_free(row) } }
                    free(result)
                }
                guard count == 1, let row = rows[0] else { return false }
                func field(_ node: plist_t, _ key: String) -> String? {
                    guard let value = plist_dict_get_item(node, key) else { return nil }
                    return self.getRustPlistString(value)
                }
                guard let ent = plist_dict_get_item(row, "Entitlements") else { return false }
                return field(row, "CFBundleIdentifier") == bundleId &&
                    field(row, "CFBundleVersion") == build &&
                    field(ent, "application-identifier") == applicationID
            }
        }
    }

'''
    return api, replace_once(implementation, anchor, method + anchor)



def install_catalog(api, implementation):
    """User application metadata only; no app container or debugger access."""
    api = replace_once(api, '    func fetchUDID() async throws -> String\n', '    func fetchUDID() async throws -> String\n    func installedUserApplications() async throws -> [[String:String]]\n')
    api = replace_once(api, 'public extension DeviceGatewayAPI {', '''public extension DeviceGatewayAPI {
    func installedUserApplications() async throws -> [[String:String]] { throw CocoaError(.featureUnsupported) }
''')
    anchor = '    private func getAppPaths(appId: String) throws -> (container: String, bundlePath: String, executableName: String?) {'
    method = '''    public func installedUserApplications() async throws -> [[String:String]] {
        try await withFFIDispatch {
            try self.verifyInitialized()
            return try self.performWithEitherService(
                connectRP: installation_proxy_connect_rsd,
                connectLockdown: installation_proxy_connect,
                cleanup: installation_proxy_client_free,
                serviceName: "instproxy"
            ) { client in
                var result: UnsafeMutableRawPointer? = nil
                var count: Int = 0
                if let err = "User".withCString({ installation_proxy_get_apps(client, $0, nil, 0, &result, &count) }) {
                    idevice_error_free(err)
                    throw IdeviceGatewayError(.serviceError, reason: "Installed user applications lookup failed")
                }
                guard let result else {
                    if count == 0 { return [] }
                    throw IdeviceGatewayError(.serviceError, reason: "Missing application lookup result")
                }
                let rows = result.assumingMemoryBound(to: plist_t?.self)
                defer {
                    for i in 0..<count { if let row = rows[i] { plist_free(row) } }
                    free(result)
                }
                guard count <= 10_000 else { throw IdeviceGatewayError(.serviceError, reason: "Too many applications") }
                func field(_ node: plist_t, _ key: String) -> String? {
                    guard let value = plist_dict_get_item(node, key) else { return nil }
                    return self.getRustPlistString(value)
                }
                return (0..<count).compactMap { i -> [String:String]? in
                    guard let row = rows[i], let id = field(row, "CFBundleIdentifier") else { return nil }
                    var item = ["bundleID":id]
                    item["name"] = field(row,"CFBundleDisplayName") ?? field(row,"CFBundleName")
                    item["version"] = field(row,"CFBundleShortVersionString")
                    item["build"] = field(row,"CFBundleVersion")
                    if let ent = plist_dict_get_item(row,"Entitlements") { item["applicationID"] = field(ent,"application-identifier") }
                    return item
                }
            }
        }
    }

'''
    return api, replace_once(implementation, anchor, method + anchor)


def install_streaming(api, implementation):
    """Pinned iDevice AFC API: write_entire returns success only for the whole chunk."""
    api = replace_once(api, '    func sendIpaAfc(bundleId: String, ipaBytes: Data) async throws\n', '    func sendIpaAfc(bundleId: String, ipaBytes: Data) async throws\n    func sendIpaFileAfc(bundleId: String, fileURL: URL, expectedSize: Int64) async throws\n')
    api = replace_once(api, 'public extension DeviceGatewayAPI {', """public extension DeviceGatewayAPI {
    func sendIpaFileAfc(bundleId: String, fileURL: URL, expectedSize: Int64) async throws {
        // No unbounded Data fallback on an unsupported backend.
        throw CocoaError(.featureUnsupported)
    }
""")
    anchor = '    private func syncsendIpaAfc(bundleId: String, ipaBytes: Data) throws {'
    method = r'''    public func sendIpaFileAfc(bundleId: String, fileURL: URL, expectedSize: Int64) async throws {
        guard bundleId.hasPrefix("ipasigner-"), UUID(uuidString: String(bundleId.dropFirst("ipasigner-".count))) != nil else {
            throw IdeviceGatewayError(.serviceError, reason: "Invalid staging identifier")
        }
        try await withFFIDispatch {
            try self.verifyInitialized()
            try self.performWithEitherService(
                connectRP: afc_client_connect_rsd,
                connectLockdown: afc_client_connect,
                cleanup: afc_client_free,
                serviceName: "AFC client"
            ) { client in
                let stagingDir = MinimuxerConstants.pkgPath
                _ = stagingDir.withCString { afc_make_directory(client, $0) }
                let bundleDir = "\(stagingDir)/\(bundleId)"
                _ = bundleDir.withCString { afc_make_directory(client, $0) }
                var handle: OpaquePointer? = nil
                if let err = (bundleDir+"/app.ipa").withCString({ afc_file_open(client, $0, AfcFopenMode(rawValue: 4), &handle) }) {
                    idevice_error_free(err)
                    throw IdeviceGatewayError(.serviceError, reason: "AFC staging open failed")
                }
                guard let handle else { throw IdeviceGatewayError(.serviceError, reason: "AFC staging handle missing") }
                defer { afc_file_close(handle) }
                try IPAFileChunks.transfer(fileURL, expectedSize: expectedSize) { data in
                    try data.withUnsafeBytes { (buf: UnsafeRawBufferPointer) in
                        guard let base = buf.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                            throw IdeviceGatewayError(.serviceError, reason: "Empty AFC chunk")
                        }
                        if let err = afc_file_write(handle, base, data.count) {
                            idevice_error_free(err)
                            throw IdeviceGatewayError(.serviceError, reason: "AFC chunk write failed")
                        }
                    }
                }
            }
        }
    }

'''
    return api, replace_once(implementation, anchor, method + anchor)


def install_staging_cleanup(api, implementation):
    """Nonrecursive cleanup of our own UUID-scoped AFC staging directory."""
    api = replace_once(api, '    func sendIpaFileAfc(bundleId: String, fileURL: URL, expectedSize: Int64) async throws\n', '    func sendIpaFileAfc(bundleId: String, fileURL: URL, expectedSize: Int64) async throws\n    func cleanupIpaStaging(bundleId: String) async throws\n')
    api = replace_once(api, 'public extension DeviceGatewayAPI {', """public extension DeviceGatewayAPI {
    func cleanupIpaStaging(bundleId: String) async throws { throw CocoaError(.featureUnsupported) }
""")
    anchor = '    private func syncsendIpaAfc(bundleId: String, ipaBytes: Data) throws {'
    method = r'''    public func cleanupIpaStaging(bundleId: String) async throws {
        guard bundleId.hasPrefix("ipasigner-"), UUID(uuidString: String(bundleId.dropFirst("ipasigner-".count))) != nil else {
            throw IdeviceGatewayError(.serviceError, reason: "Invalid staging identifier")
        }
        try await withFFIDispatch {
            try self.verifyInitialized()
            try self.performWithEitherService(
                connectRP: afc_client_connect_rsd,
                connectLockdown: afc_client_connect,
                cleanup: afc_client_free,
                serviceName: "AFC client"
            ) { client in
                let directory = "\(MinimuxerConstants.pkgPath)/\(bundleId)"
                // Install proxy may already have removed the file. Do not
                // recurse, follow arbitrary names, or touch app containers.
                if let err = (directory+"/app.ipa").withCString({ afc_remove_path(client, $0) }) { idevice_error_free(err) }
                if let err = directory.withCString({ afc_remove_path(client, $0) }) { idevice_error_free(err) }
            }
        }
    }

'''
    return api, replace_once(implementation, anchor, method + anchor)


def prepare(output):
    output = Path(output).resolve()
    if output.exists():
        raise ValueError('Existing generated dependency tree preserved; choose a fresh path')
    output.parent.mkdir(parents=True, exist_ok=True)
    temp = Path(tempfile.mkdtemp(prefix='ipa-minimuxer-', dir=output.parent))
    try:
        for name, (repo, sha) in PINS.items():
            target = temp / name
            target.mkdir()
            subprocess.run(['git', 'init', '-q', str(target)], check=True)
            subprocess.run(['git', '-C', str(target), 'fetch', '--depth=1', f'https://github.com/{repo}.git', sha], check=True)
            subprocess.run(['git', '-C', str(target), 'checkout', '--detach', 'FETCH_HEAD'], check=True)
            if subprocess.check_output(['git', '-C', str(target), 'rev-parse', 'HEAD'], text=True).strip() != sha:
                raise ValueError('Dependency revision mismatch: ' + name)
        root = temp / 'Minimuxer'
        a, b = root/'Package.swift', root/'DeviceGateway/Package.swift'
        x, y = pin_manifests(a.read_text(), b.read_text())
        a.write_text(x); b.write_text(y)
        for relative in ('Sources/MinimuxerLogging.swift', 'Common/MinimuxerCommonLogging.swift', 'DeviceGateway/DeviceGatewayLogging.swift'):
            p = root / relative
            p.write_text(suppress_logging(p.read_text()), encoding='utf8')
        a, b = root/'DeviceGateway/DeviceGatewayAPI.swift', root/'DeviceGateway/idevice/IdeviceGateway.swift'
        x, y = install_lookup(a.read_text(), b.read_text())
        x, y = install_streaming(x, y)
        x, y = install_catalog(x, y)
        x, y = install_staging_cleanup(x, y)
        a.write_text(x); b.write_text(y)
        shutil.copyfile(Path(__file__).resolve().parents[1]/'IPASignerMobile/Sources/IPAFileChunks.swift', root/'DeviceGateway/idevice/IPAFileChunks.swift')
        # The Rust backend's debug builds otherwise force verbose logging.
        text = b.read_text()
        text = replace_once(text, '        #if DEBUG\n        setLogging(true)\n        #endif', '        setLogging(false)')
        text = replace_once(text, '        #if DEBUG\n        let upperBoundLevel = IdeviceLogLevel(rawValue: 5)\n        #else\n        let upperBoundLevel = IdeviceLogLevel(rawValue: enabled ? 1 : 0)\n        #endif', '        let upperBoundLevel = IdeviceLogLevel(rawValue: enabled ? 1 : 0)')
        # Misagent profile filenames must be UUIDs, not arbitrary path components.
        text = replace_once(text, 'let uuid = innerPlist["UUID"] as? String {', 'let rawUUID = innerPlist["UUID"] as? String, let parsedUUID = UUID(uuidString: rawUUID) {\n                        let uuid = parsedUUID.uuidString')
        b.write_text(text)
        (temp/'source-pins.json').write_text(json.dumps(PINS, indent=2)+'\n')
        temp.rename(output)
    finally:
        if temp.exists(): shutil.rmtree(temp)
    print('MINIMUXER_SOURCE_PREPARED=YES (not a build or device result)')

if __name__ == '__main__':
    prepare(Path(__file__).resolve().parents[2]/'.build/ipa-minimuxer')
