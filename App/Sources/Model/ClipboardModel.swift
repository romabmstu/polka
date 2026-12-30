import AppKit
import CryptoKit
import ImageIO
import Observation
import PolkaCore
import PolkaSystem

@MainActor
@Observable
final class ClipboardModel {
    private(set) var history = ClipboardHistory(capacity: 30)
    private(set) var lastCopiedID: ClipboardHistory.Entry.ID?

    @ObservationIgnored private var monitor: PasteboardMonitor?
    @ObservationIgnored private var excludedKeys = Set<SHA256.Digest>()
    /// Small previews, made once per picture instead of on every redraw.
    @ObservationIgnored private var thumbnails: [ClipboardHistory.Entry.ID: NSImage] = [:]

    func setEnabled(_ enabled: Bool) {
        if enabled {
            if monitor == nil {
                monitor = PasteboardMonitor { [weak self] content in
                    guard let self else { return }
                    switch content {
                    case .text(let text):
                        self.recordText(text, source: NSWorkspace.shared.frontmostApplication?.bundleIdentifier)
                    case .image(let image, let copiedAt): self.history.record(image, at: copiedAt)
                    }
                    self.pruneThumbnails()
                }
            }
            monitor?.start()
        } else {
            monitor?.stop()
            history.clear(keepingPinned: false)
            thumbnails = [:]
            lastCopiedID = nil
        }
    }

    // FSNT can copy a key as plain text. The clipboard poll may run either
    // before or after it is pasted into Settings. Cover both orders without
    // keeping an extra plaintext copy or changing the system pasteboard.
    func excludeThroneKey(_ text: String) {
        guard let digest = Self.keyDigest(text) else { return }
        excludedKeys.insert(digest)
        for entry in history.entries where Self.keyDigest(entry.text) == digest {
            history.remove(entry.id)
            if lastCopiedID == entry.id { lastCopiedID = nil }
        }
    }

    func recordText(_ text: String, source: String?) {
        if let digest = Self.keyDigest(text),
            excludedKeys.contains(digest) || source?.lowercased() == "moe.throne.macosx" { return }
        history.record(text)
    }

    private static func keyDigest(_ text: String) -> SHA256.Digest? {
        guard text.utf8.count >= 43, text.utf8.count <= ClipboardHistory.maximumTextLength else { return nil }
        return ThroneClient.keyDigest(text)
    }

    func copy(_ entry: ClipboardHistory.Entry) {
        guard history.entries.contains(where: { $0.id == entry.id }) else { return }
        if let image = entry.image {
            monitor?.copy(image)
            history.record(image)
        } else {
            monitor?.copy(entry.text)
            history.record(entry.text)
        }
        lastCopiedID = history.entries.first?.id
        pruneThumbnails()
    }

    /// Decode only the small preview on the main thread.
    func thumbnail(for entry: ClipboardHistory.Entry) -> NSImage? {
        if let cached = thumbnails[entry.id] { return cached }
        guard let image = entry.image, let cgImage = Self.previewImage(for: image) else { return nil }
        let thumbnail = NSImage(cgImage: cgImage, size: NSSize(width: CGFloat(cgImage.width) / 2, height: CGFloat(cgImage.height) / 2))
        thumbnails[entry.id] = thumbnail
        return thumbnail
    }

    private static func previewImage(for image: ClipboardImage) -> CGImage? {
        guard !image.preview.isEmpty, let source = CGImageSourceCreateWithData(image.preview as CFData, nil) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private func pruneThumbnails() {
        let alive = Set(history.entries.map(\.id))
        thumbnails = thumbnails.filter { alive.contains($0.key) }
    }

    func canPin(_ entry: ClipboardHistory.Entry) -> Bool { history.canPin(entry.id) }
    func togglePin(_ entry: ClipboardHistory.Entry) { _ = history.togglePin(entry.id) }
    func remove(_ entry: ClipboardHistory.Entry) {
        history.remove(entry.id)
        pruneThumbnails()
    }

    func clear() {
        monitor?.discardPending()
        history.clear()
        lastCopiedID = nil
        pruneThumbnails()
    }
}
