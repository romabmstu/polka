import Foundation
import Testing

@testable import PolkaCore

@Suite struct VPNStabilityTests {
    private let header = "Available network connection services in the current set (*=enabled):"
    private let wireGuard = """
        * (Connected)  3F2B0C3E-1A2B-4C5D-8E9F-ABCDEF012345 VPN (com.wireguard.macos) "Work" [VPN:com.wireguard.macos]
        """
    private let happ = """
        * (Connecting) 0A1B2C3D-4E5F-6071-8293-A4B5C6D7E8F9 VPN (su.ffg.happ)  "Happ"  [VPN:su.ffg.happ]
        """

    @Test func neverConfusesConnectingWithConnected() {
        let connections = SCUtilParser.connections(from: [header, wireGuard, happ].joined(separator: "\n"))
        #expect(connections.filter { $0.status.isActive }.map(\.name) == ["Work"])
        #expect(connections.filter { $0.status.canDisconnect }.map(\.name) == ["Work", "Happ"])
    }

    @Test func inFlightConnectionsAreConfirmedWithoutSendingAnotherStart() {
        typealias Status = VPNConnection.Status
        #expect(Status.connecting.change(connect: true) == .wait)
        #expect(Status.connected.change(connect: true) == .done)
        #expect(Status.connecting.change(connect: false) == .send)
        #expect(Status.disconnecting.change(connect: false) == .wait)
        #expect(Status.disconnected.change(connect: false) == .done)
        #expect(Status.disconnecting.change(connect: true) == .unavailable)
        #expect(Status.unknown.change(connect: false) == .unavailable)
        #expect(Status.invalid.change(connect: true) == .unavailable)
    }

    @Test func distinguishesAnEmptyConfigurationFromAnIncompleteList() {
        #expect(SCUtilParser.checkedConnections(from: header + "\n") == [])
        #expect(SCUtilParser.checkedConnections(from: "") == nil)
        #expect(SCUtilParser.checkedConnections(from: "Service unavailable") == nil)
        #expect(SCUtilParser.checkedConnections(from: header + "\n" + happ + "\n* (Disconnected) broken") == nil)
        #expect(SCUtilParser.checkedConnections(from: [header, happ, happ].joined(separator: "\n")) == nil)
    }

    @Test func quotedServiceNamesKeepTheirStatus() throws {
        let row = wireGuard.replacingOccurrences(of: "Work", with: #"Work "DE""#)
        let connections = try #require(SCUtilParser.checkedConnections(from: row))
        #expect(connections.first?.name == #"Work "DE""#)
        #expect(connections.first?.status == .connected)
    }

    @Test func manualAppDoesNotDuplicateItsSystemExtension() throws {
        let app = VPNApp(bundleID: "su.ffg.happ", name: "Happ")
        #expect(app.provides("su.ffg.happ"))
        #expect(app.provides("su.ffg.Happ.tunnel"))
        #expect(!app.provides("su.ffg.happy"))
        #expect(!app.provides(nil))
    }

    @Test func tunnelblickProgressAndIncompleteResponsesAreNotSuccess() {
        #expect(Tunnelblick.status(fromState: "SLEEP") == .connecting)
        #expect(Tunnelblick.status(fromState: "") == .unknown)
        #expect(Tunnelblick.status(fromState: "EXITING") == .disconnected)
        #expect(Tunnelblick.checkedConnections(fromScriptOutput: "") == [])
        #expect(Tunnelblick.checkedConnections(fromScriptOutput: "Office\u{1F}CONNECTED") == nil)
        let record = "Office\u{1F}CONNECTED\u{1E}"
        #expect(Tunnelblick.checkedConnections(fromScriptOutput: record + record) == nil)
        #expect(Tunnelblick.checkedConnections(fromScriptOutput: record)?.first?.status == .connected)
    }
}
