import Foundation
import PolkaCore
import Security
import Testing
@testable import PolkaSystem

@Suite struct UpdateDeliveryTests {
    @Test func cleanupOnlyOwnsItsPrivateWorkspaces() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "PolkaTests-\(UUID())")
        defer { try? FileManager.default.removeItem(at: root) }
        let real = root.appending(path: "PolkaUpdate-\(UUID())")
        let other = root.appending(path: "PolkaUpdate-notes")
        let recent = root.appending(path: "PolkaUpdate-\(UUID())")
        for directory in [real, other, recent] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if directory != recent {
                try FileManager.default.setAttributes([.modificationDate: Date.now - 7200], ofItemAtPath: directory.path)
            }
        }
        Updater.removeOldWorkspaces(in: root)
        #expect(!FileManager.default.fileExists(atPath: real.path))
        #expect(FileManager.default.fileExists(atPath: other.path))
        #expect(FileManager.default.fileExists(atPath: recent.path))
    }

    @Test func preparedAppMustMatchManifest() throws {
        let info = ["CFBundleIdentifier": "test.Polka", "CFBundleVersion": "42", "CFBundleShortVersionString": "1.0"]
        let manifest = UpdateManifest(
            version: "1.0", build: 42, channel: .beta, url: Updater.manifestURL(for: .beta), size: 123,
            sha256: "", signature: "", minimumSystemVersion: "14.0", notes: "", publishedAt: .now)
        try Updater.checkBundle(info, identifier: "test.Polka", manifest: manifest)
        for key in info.keys {
            var different = info
            different[key] = "different"
            #expect(throws: Updater.Failure.wrongApp) {
                try Updater.checkBundle(different, identifier: "test.Polka", manifest: manifest)
            }
        }
    }

    /// Never install or launch the archive. This test needs network access and
    /// the public key of the copy already installed on the maintainer's Mac.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["POLKA_VERIFY_RELEASES"] == "1"),
          arguments: UpdateChannel.allCases)
    func verifyPublishedArchive(_ channel: UpdateChannel) async throws {
        let installed = try #require(Bundle(url: URL(filePath: "/Applications/Polka.app")))
        let key = try #require(installed.object(forInfoDictionaryKey: "PolkaUpdatePublicKey") as? String)
        let updater = Updater(publicKey: key)
        let manifest = try await updater.latest(on: channel)
        let app = try await updater.prepare(manifest, bundleIdentifier: try #require(installed.bundleIdentifier))
        defer { Updater.discardPreparedApp(app) }
        var code: SecStaticCode?
        let created = SecStaticCodeCreateWithPath(installed.bundleURL as CFURL, [], &code)
        try #require(created == errSecSuccess)
        let installedCode = try #require(code)
        var requirement: SecRequirement?
        let copied = SecCodeCopyDesignatedRequirement(installedCode, [], &requirement)
        try #require(copied == errSecSuccess)
        let installedRequirement: SecRequirement = try #require(requirement)
        try CodeSignature.verify(app, requirement: installedRequirement)
        #expect(Bundle(url: app)?.object(forInfoDictionaryKey: "CFBundleVersion") as? String == String(manifest.build))
        print("Verified \(channel.rawValue) \(manifest.version) (\(manifest.build)), \(manifest.size) bytes")
    }
}

private final class TestResponse: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let url = request.url!
        let headers = url.path == "/header" ? ["Content-Length": "900000"] : [:]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        let payload = Data(repeating: 7, count: 65_537)
        client?.urlProtocol(self, didLoad: payload)
        client?.urlProtocolDidFinishLoading(self)
    }
}

extension UpdateDeliveryTests {
    @Test(arguments: [42, 43])
    func failedLaunchOnlyRollsBackItsOwnBuild(_ installedBuild: Int) async throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: "Update Test \(UUID())")
        defer { try? manager.removeItem(at: root) }
        let app = root.appending(path: "Polka.app")
        let info = app.appending(path: "Contents/Info.plist")
        let marker = root.appending(path: "marker")
        try manager.createDirectory(at: info.deletingLastPathComponent(), withIntermediateDirectories: true)
        func plist(_ build: Int) throws -> Data {
            try PropertyListSerialization.data(
                fromPropertyList: ["CFBundleVersion": String(build)], format: .xml, options: 0)
        }
        try plist(41).write(to: info)
        let backup = try Updater.keepPreviousVersion(of: app, in: root)
        try plist(installedBuild).write(to: info)
        // Exercise the real file moves without launching an app or writing defaults.
        let script = Updater.relaunchScript
            .replacingOccurrences(of: "/usr/bin/open -W", with: "/usr/bin/false")
            .replacingOccurrences(of: "/usr/bin/open", with: "/usr/bin/true")
            .replacingOccurrences(of: "/usr/bin/defaults", with: "/usr/bin/true")
        try await CommandRunner().runChecked(
            "/bin/sh", ["-c", script, "polka-relaunch", "99999999", app.path, backup.path, marker.path, "test.Polka", "42"],
            timeout: .seconds(5))
        let expected = try plist(installedBuild == 42 ? 41 : installedBuild)
        #expect(try Data(contentsOf: info) == expected)
        #expect(!manager.fileExists(atPath: marker.path))
    }

    @Test func limitsAndRetriesTransfersWithoutUsingTheNetwork() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [TestResponse.self]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let file = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        for path in ["header", "chunked"] {
            let url = try #require(URL(string: "https://test.invalid/" + path))
            await #expect(throws: Updater.Failure.tooLarge) {
                _ = try await BoundedTransfer.data(for: URLRequest(url: url), in: session, limit: 65536, tooLarge: Updater.Failure.tooLarge)
            }
            await #expect(throws: Updater.Failure.tooLarge) {
                try await BoundedTransfer.archive(from: url, to: file, in: session, size: 65536)
            }
        }
        let url = try #require(URL(string: "https://test.invalid/chunked"))
        await #expect(throws: URLError.self) {
            try await BoundedTransfer.archive(from: url, to: file, in: session, size: 65538)
        }
        try await BoundedTransfer.archive(from: url, to: file, in: session, size: 65537)
        #expect(try Data(contentsOf: file) == Data(repeating: 7, count: 65537))
    }

    @Test func aSecondBackupDoesNotClobberTheFirst() throws {
        let manager = FileManager.default
        let root = manager.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? manager.removeItem(at: root) }
        let app = root.appending(path: "Polka.app")
        try manager.createDirectory(at: app, withIntermediateDirectories: true)
        let content = app.appending(path: "build")
        try Data([1]).write(to: content)
        let first = try Updater.keepPreviousVersion(of: app, in: root)
        try Data([2]).write(to: content)
        let second = try Updater.keepPreviousVersion(of: app, in: root)
        #expect(first != second)
        #expect(try Data(contentsOf: first.appending(path: "build")) == Data([1]))
        #expect(try Data(contentsOf: second.appending(path: "build")) == Data([2]))
        #expect(throws: (any Error).self) { try Updater.keepPreviousVersion(of: app, in: content) }
    }
}
