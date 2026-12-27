import Foundation
import StatusBarIPC
import Testing

// MARK: - OldManifestEntry

/// The DTOs as StatusBarKit 1.10.4 declared them, standing in for the older side of a connection.
private struct OldManifestEntry: Codable, Equatable {
    let source: String
    let declaredVersion: String
    let resolvedVersion: String?
    let zipSHA256: String?
    let pluginID: String?
}

// MARK: - OldInstalledPlugin

private struct OldInstalledPlugin: Codable, Equatable {
    let id: String
    let name: String
    let version: String
    let bundleName: String
    let source: String
    let installedAt: Date
}

// MARK: - PluginRestartRequiredTests

/// The app and sbar can come from different releases, so each must read the other's replies.
struct PluginRestartRequiredTests {
    private func entry(restartRequired: Bool?) -> PluginManifestEntryDTO {
        PluginManifestEntryDTO(
            source: "github:acme/foo-widget",
            declaredVersion: "latest",
            resolvedVersion: "1.2.0",
            zipSHA256: "abc123",
            pluginID: "com.acme.foo",
            restartRequired: restartRequired,
        )
    }

    private func installed(restartRequired: Bool?) -> InstalledPluginDTO {
        InstalledPluginDTO(
            id: "com.acme.foo",
            name: "Foo Widget",
            version: "1.2.0",
            bundleName: "FooWidget.statusplugin",
            source: "github:acme/foo-widget",
            installedAt: Date(timeIntervalSince1970: 1_700_000_000),
            restartRequired: restartRequired,
        )
    }

    private func frameBody(_ payload: IPCPayload) throws -> Data {
        try Data(IPCFraming.encode(IPCResponse(requestID: "r1", result: .success(payload))).dropFirst(4))
    }

    /// Decodes a frame body the way `IPCFraming.readFrame` does.
    private func decode(_ body: Data) throws -> IPCResponse {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(IPCResponse.self, from: body)
    }

    @Test(arguments: [true, false, nil])
    func `restartRequired survives a round trip in both replies`(value: Bool?) throws {
        for payload in [
            IPCPayload.pluginList([entry(restartRequired: value)]),
            .pluginInstalled(installed(restartRequired: value)),
        ] {
            let decoded = try decode(frameBody(payload))
            #expect(decoded.result == .success(payload))
        }
    }

    @Test
    func `A reply from an older app reads as not reported`() throws {
        let list = Data("""
        {"version":1,"requestID":"r1","result":{"success":{"_0":{"pluginList":{"_0":[
        {"source":"github:acme/foo-widget","declaredVersion":"latest","resolvedVersion":"1.2.0",
        "zipSHA256":"abc123","pluginID":"com.acme.foo"}]}}}}}
        """.utf8)
        let install = Data("""
        {"version":1,"requestID":"r1","result":{"success":{"_0":{"pluginInstalled":{"_0":
        {"id":"com.acme.foo","name":"Foo Widget","version":"1.2.0","bundleName":"FooWidget.statusplugin",
        "source":"github:acme/foo-widget","installedAt":1700000000}}}}}}
        """.utf8)

        #expect(try decode(list).result
            == .success(.pluginList([entry(restartRequired: nil)])))
        #expect(try decode(install).result
            == .success(.pluginInstalled(installed(restartRequired: nil))))
    }

    @Test(arguments: [true, false, nil])
    func `An older sbar reads the new replies`(value: Bool?) throws {
        let entryData = try JSONEncoder().encode(entry(restartRequired: value))
        let installedData = try JSONEncoder().encode(installed(restartRequired: value))

        #expect(try JSONDecoder().decode(OldManifestEntry.self, from: entryData) == OldManifestEntry(
            source: "github:acme/foo-widget", declaredVersion: "latest", resolvedVersion: "1.2.0",
            zipSHA256: "abc123", pluginID: "com.acme.foo",
        ))
        #expect(try JSONDecoder().decode(OldInstalledPlugin.self, from: installedData) == OldInstalledPlugin(
            id: "com.acme.foo", name: "Foo Widget", version: "1.2.0", bundleName: "FooWidget.statusplugin",
            source: "github:acme/foo-widget", installedAt: Date(timeIntervalSince1970: 1_700_000_000),
        ))
    }

    @Test
    func `The key is left out when nothing is reported`() throws {
        for payload in [
            IPCPayload.pluginList([entry(restartRequired: nil)]),
            .pluginInstalled(installed(restartRequired: nil)),
        ] {
            #expect(try !String(decoding: frameBody(payload), as: UTF8.self).contains("restartRequired"))
        }
    }
}
