import Foundation

/// Reject oversized responses before processing them, including chunked
/// responses with no Content-Length and transparently decompressed bodies.
enum BoundedTransfer {
    static func data(
        for request: URLRequest, in session: URLSession, limit: Int, tooLarge: any Error
    ) async throws -> (Data, URLResponse) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return (Data(), response) }
        guard response.expectedContentLength <= limit else { throw tooLarge }
        var data = Data()
        for try await byte in bytes {
            guard data.count < limit else { throw tooLarge }
            data.append(byte)
        }
        try Task.checkCancellation()
        return (data, response)
    }

    /// Write only full buffers and one final partial buffer. Each retry starts
    /// with an empty file in the same private workspace.
    static func archive(from url: URL, to destination: URL, in session: URLSession, size: Int) async throws {
        let (bytes, response) = try await session.bytes(from: url)
        defer { bytes.task.cancel() }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200 else { throw Updater.Failure.badResponse(status) }
        guard response.expectedContentLength <= size else { throw Updater.Failure.tooLarge }
        try Data().write(to: destination, options: .atomic)
        let file = try FileHandle(forWritingTo: destination)
        defer { try? file.close() }
        let chunkSize = 64 * 1024
        var buffer = [UInt8]()
        buffer.reserveCapacity(chunkSize)
        var remaining = size
        for try await byte in bytes {
            guard remaining > 0 else { throw Updater.Failure.tooLarge }
            remaining -= 1
            buffer.append(byte)
            if buffer.count == chunkSize {
                try Task.checkCancellation()
                try file.write(contentsOf: buffer)
                buffer.removeAll(keepingCapacity: true)
            }
        }
        try Task.checkCancellation()
        guard remaining == 0 else { throw URLError(.networkConnectionLost) }
        if !buffer.isEmpty { try file.write(contentsOf: buffer) }
        try file.synchronize()
    }
}
