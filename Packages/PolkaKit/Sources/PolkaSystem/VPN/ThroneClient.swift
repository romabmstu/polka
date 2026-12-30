import CryptoKit
import Darwin
import Foundation
import PolkaCore
import Security

/// Throne API v1. Only loopback is supported: the key grants full local control.
public struct ThroneClient: Sendable {
    public enum Failure: Error { case invalidKey, connection, protocolError, rejected(Int) }
    private let key: SymmetricKey
    private let port: UInt16

    public init(keyText: String, port: UInt16 = 9095) throws {
        guard port > 0 else { throw Failure.connection }
        guard let bytes = Self.decodedKey(keyText) else { throw Failure.invalidKey }
        key = SymmetricKey(data: bytes)
        self.port = port
    }

    /// Match copies of a configured key, including the URL-safe encoding.
    public static func keyDigest(_ text: String) -> SHA256.Digest? {
        decodedKey(text).map { SHA256.hash(data: $0) }
    }

    private static func decodedKey(_ keyText: String) -> Data? {
        let text = keyText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard text.utf8.count == 43 else { return nil }
        let base64 = text
            .replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let bytes = Data(base64Encoded: base64 + "="), bytes.count == 32 else { return nil }
        return bytes
    }

    public func status() async throws -> VPNConnection.Status {
        let response = try await request(method: "GET", path: "/v1/status", body: nil)
        switch response.state {
        case "running": return .connected
        case "connecting": return .connecting
        case "stopping": return .disconnecting
        case "idle": return .disconnected
        default: return .unknown
        }
    }

    public func setConnected(_ connected: Bool) async throws {
        _ = try await request(
            method: connected ? "PUT" : "DELETE", path: "/v1/connection",
            body: connected ? ["select": "last", "wait": false] : ["wait": false])
    }

    private struct StatusBody: Decodable, Sendable { let state: String? }
    private struct Response: Decodable { let status: Int; let body: StatusBody? }

    private func request(method: String, path: String, body: [String: any Sendable]?) async throws -> StatusBody {
        try Task.checkCancellation()
        let operation = Task.detached {
            let deadline = ContinuousClock.now + .seconds(5)
            let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { throw Failure.connection }
            defer { Darwin.close(fd) }
            var noSigPipe: Int32 = 1
            guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size)) == 0,
                fcntl(fd, F_SETFL, O_NONBLOCK) == 0
            else { throw Failure.connection }
            var address = sockaddr_in()
            address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            address.sin_family = sa_family_t(AF_INET)
            address.sin_port = self.port.bigEndian
            address.sin_addr = in_addr(s_addr: in_addr_t(0x7f000001).bigEndian)
            let result = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            if result != 0 {
                guard errno == EINPROGRESS else { throw Failure.connection }
                try Self.wait(fd: fd, events: Int16(POLLOUT), until: deadline)
                var error: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &size) == 0, error == 0 else {
                    throw Failure.connection
                }
            }
            var nonce = Data(count: 16)
            guard
                nonce.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, 16, $0.baseAddress!) })
                    == errSecSuccess
            else {
                throw Failure.protocolError
            }
            try Self.writeAll(Data([1]) + nonce, fd: fd, until: deadline)
            let server = try Self.readExactly(16, fd: fd, until: deadline)
            let outgoing = Self.derive(key: self.key, label: "throne-api/1 c2s", server: server, client: nonce)
            let incoming = Self.derive(key: self.key, label: "throne-api/1 s2c", server: server, client: nonce)
            var object: [String: Any] = ["method": method, "path": path]
            if let body { object["body"] = body }
            let plain = try JSONSerialization.data(withJSONObject: object)
            let sealedLength = UInt32(plain.count + 16)
            var bigLength = sealedLength.bigEndian
            let header = withUnsafeBytes(of: &bigLength) { Data($0) }
            let frameNonce = try ChaChaPoly.Nonce(data: Data(repeating: 0, count: 12))
            let sealed = try ChaChaPoly.seal(plain, using: outgoing, nonce: frameNonce, authenticating: header)
            try Self.writeAll(header + sealed.ciphertext + sealed.tag, fd: fd, until: deadline)
            let responseHeader = try Self.readExactly(4, fd: fd, until: deadline)
            let length = responseHeader.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
            guard length >= 16, length <= 1_048_576 else { throw Failure.protocolError }
            let frame = try Self.readExactly(Int(length), fd: fd, until: deadline)
            let box = try ChaChaPoly.SealedBox(nonce: frameNonce, ciphertext: frame.dropLast(16), tag: frame.suffix(16))
            let decoded = try ChaChaPoly.open(box, using: incoming, authenticating: responseHeader)
            let response = try JSONDecoder().decode(Response.self, from: decoded)
            guard (200..<300).contains(response.status) else { throw Failure.rejected(response.status) }
            guard let body = response.body else { throw Failure.protocolError }
            return body
        }
        return try await withTaskCancellationHandler {
            try await operation.value
        } onCancel: {
            operation.cancel()
        }
    }

    static func derive(key: SymmetricKey, label: String, server: Data, client: Data) -> SymmetricKey {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(label.utf8) + server + client, using: key)
        return SymmetricKey(data: Data(mac))
    }

    // One deadline covers the entire exchange, including a peer that keeps
    // sending partial frames. Poll briefly so a cancelled refresh exits promptly.
    private static func wait(fd: Int32, events: Int16, until deadline: ContinuousClock.Instant) throws {
        var descriptor = pollfd(fd: fd, events: events, revents: 0)
        while true {
            try Task.checkCancellation()
            let left = ContinuousClock.now.duration(to: deadline)
            guard left > .zero else { throw Failure.connection }
            let ms = min(left, .milliseconds(200)).components.attoseconds / 1_000_000_000_000_000
            let result = Darwin.poll(&descriptor, 1, Int32(max(ms, 1)))
            if result > 0 {
                guard descriptor.revents & events != 0 else { throw Failure.connection }
                try Task.checkCancellation()
                return
            }
            if result < 0 && errno != EINTR { throw Failure.connection }
        }
    }

    private static func writeAll(_ data: Data, fd: Int32, until deadline: ContinuousClock.Instant) throws {
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                try wait(fd: fd, events: Int16(POLLOUT), until: deadline)
                let n = Darwin.send(fd, bytes.baseAddress!.advanced(by: offset), bytes.count - offset, 0)
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard n > 0 else { throw Failure.connection }
                offset += n
            }
        }
    }

    static func readExactly(_ count: Int, fd: Int32, until deadline: ContinuousClock.Instant) throws -> Data {
        var data = Data(count: count)
        try data.withUnsafeMutableBytes { bytes in
            var offset = 0
            while offset < count {
                try wait(fd: fd, events: Int16(POLLIN), until: deadline)
                let n = Darwin.recv(fd, bytes.baseAddress!.advanced(by: offset), count - offset, 0)
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                guard n > 0 else { throw Failure.connection }
                offset += n
            }
        }
        return data
    }
}
