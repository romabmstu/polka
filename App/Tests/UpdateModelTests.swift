import Foundation
import PolkaCore
import PolkaSystem
import Testing

@MainActor
@Suite struct UpdateModelTests {
    private actor Source: UpdateSource {
        private(set) var attempts = 0
        var respond = true
        func goOffline() { respond = false }

        func latest(on channel: UpdateChannel) async throws -> UpdateManifest {
            guard respond else { throw URLError(.notConnectedToInternet) }
            return UpdateManifest(
                version: "1.0", build: 50000, channel: channel, url: Updater.manifestURL(for: channel),
                size: 123, sha256: "", signature: "", minimumSystemVersion: "14.0", notes: "", publishedAt: .now)
        }

        func prepare(_ manifest: UpdateManifest, bundleIdentifier: String) async throws -> URL {
            attempts += 1
            try await Task.sleep(for: .milliseconds(100))
            throw URLError(.networkConnectionLost)
        }
    }

    @Test func twoInstallClicksStartOnlyOneDownload() async {
        let source = Source()
        let model = UpdateModel(updater: source)
        await model.check(channel: .stable)
        #expect(model.available != nil)
        async let first: Void = model.install()
        async let second: Void = model.install()
        _ = await (first, second)
        #expect(await source.attempts == 1)
        #expect(model.hasFailed)
    }

    @Test func cancelledManualCheckCannotBlockTheNextCheck() async {
        let model = UpdateModel(updater: Source())
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await model.check(channel: .stable)
        }
        await task.value
        #expect(model.state == .idle)
        await model.check(channel: .stable, quietly: true)
        #expect(model.available != nil)
    }

    @Test func cancelledDownloadCanBeRetried() async {
        let source = Source()
        let model = UpdateModel(updater: source)
        await model.check(channel: .beta)
        let offer = model.available
        let download = Task { await model.install() }
        let deadline = ContinuousClock.now + .seconds(2)
        while !model.isInstalling && !model.hasFailed && ContinuousClock.now < deadline { await Task.yield() }
        #expect(model.isInstalling)
        download.cancel()
        await download.value
        #expect(!model.isInstalling)
        #expect(model.available == offer)
    }

    @Test func automaticNetworkErrorDoesNotHideAVerifiedOffer() async {
        let source = Source()
        let model = UpdateModel(updater: source)
        await model.check(channel: .beta)
        let offer = model.available
        #expect(offer != nil)
        await source.goOffline()
        await model.check(channel: .beta, quietly: true)
        #expect(model.available == offer)
        await model.check(channel: .stable)
        #expect(model.available == nil)
        #expect(model.hasFailed)
    }
}
