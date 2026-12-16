import Foundation
import AnisetteKit

/// Adapts the pinned AnisetteKit Apple provisioning flow to the strict V3 wire
/// transport. No fallback to legacy v1, no Apple credentials on this connection.
@MainActor final class SideSignV3Provider: AnisetteDataProvider {
    nonisolated var requiresLocalLibraries: Bool { false }
    let endpoint: AnisetteEndpoint
    let transport: AnisetteV3Transport
    init(endpoint: AnisetteEndpoint) throws {
        self.endpoint = endpoint
        transport = try AnisetteV3Transport(endpoint: endpoint)
    }
    func getAnisetteHeaders(libDir: String, provisioningDir: String, identifier: [UInt8], adiPb: [UInt8]) async throws -> AnisetteDataResponse {
        let identity = AnisetteV3Identity(origin: endpoint.url, identifier: Data(identifier), adiPB: Data(adiPb))
        let headers = try await transport.headers(identity: identity)
        return AnisetteDataResponse(oneTimePassword: headers.otp, machineID: headers.machine)
    }
    func startProvision(libDir: String, provisioningDir: String, identifier: [UInt8], spim: [UInt8]) async throws -> (cpim: Data, session: UInt32) {
        try await transport.begin(identifier: Data(identifier), spim: Data(spim))
    }
    func endProvision(libDir: String, provisioningDir: String, identifier: [UInt8], session: UInt32, ptm: [UInt8], tk: [UInt8]) async throws -> Data {
        try await transport.finish(identifier: Data(identifier), token: session, ptm: Data(ptm), tk: Data(tk)).adiPB
    }
}
