import AppKit
import PolkaCore

/// Watches the general pasteboard for new text and pictures.
///
/// macOS has no change notification for the pasteboard, so this polls
/// `changeCount` (a cheap integer read) twice a second. Content marked as
/// concealed or transient (passwords, one-time codes) is never read.
/// Pictures are copied off the pasteboard on the main thread, which is fast,
/// and converted in the background, which can take a while for big ones.
@MainActor
public final class PasteboardMonitor {
    private let pasteboard: NSPasteboard
    private var lastChangeCount: Int
    private var timer: Timer?
    /// Clear and Stop invalidate pictures still being decoded.
    private var session = 0
    private(set) var conversion: Task<Void, Never>?
    /// Keeps the TIFF provider for the picture Polka last put on the pasteboard.
    private var tiffProvider: TIFFProvider?
    public enum Content {
        case text(String)
        /// A picture and when it was copied.
        case image(ClipboardImage, copiedAt: Date)
    }

    private let onContent: @MainActor (Content) -> Void

    public init(pasteboard: NSPasteboard = .general, onContent: @escaping @MainActor (Content) -> Void) {
        self.pasteboard = pasteboard
        self.lastChangeCount = pasteboard.changeCount
        self.onContent = onContent
    }

    public var isRunning: Bool { timer != nil }

    public func start() {
        guard timer == nil else { return }
        lastChangeCount = pasteboard.changeCount
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        timer.tolerance = 0.2
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    public func stop() {
        timer?.invalidate()
        timer = nil
        discardPending()
    }

    /// Leave the system pasteboard intact, but ignore everything copied
    /// before the user cleared history, including changes not yet polled.
    public func discardPending() {
        session += 1
        if pasteboard.changeCount != lastChangeCount { tiffProvider = nil }
        lastChangeCount = pasteboard.changeCount
    }

    /// Puts text the user picked from history back on the pasteboard without
    /// recording it again.
    public func copy(_ text: String) {
        pasteboard.clearContents()
        tiffProvider = nil
        pasteboard.setString(text, forType: .string)
        lastChangeCount = pasteboard.changeCount
    }

    /// Puts a picture from history back on the pasteboard as PNG. Apps that
    /// only paste TIFF get one converted when they ask for it.
    public func copy(_ image: ClipboardImage) {
        pasteboard.clearContents()
        tiffProvider = nil
        let item = NSPasteboardItem()
        item.setData(image.png, forType: .png)
        let provider = TIFFProvider(png: image.png)
        if item.setDataProvider(provider, forTypes: [.tiff]) { tiffProvider = provider }
        pasteboard.writeObjects([item])
        lastChangeCount = pasteboard.changeCount
    }

    func poll() {
        guard isRunning else { return }
        let count = pasteboard.changeCount
        guard count != lastChangeCount else { return }
        tiffProvider = nil

        let types = pasteboard.types ?? []
        guard ClipboardPrivacy.shouldRecord(types: types.map(\.rawValue)) else {
            lastChangeCount = count
            return
        }
        if let text = pasteboard.string(forType: .string) {
            guard pasteboard.changeCount == count else { return }
            lastChangeCount = count
            onContent(.text(text))
            return
        }
        // Decode one picture at a time. Until the decoder is free leave any
        // newer picture on the pasteboard, instead of queueing large buffers.
        guard conversion == nil else { return }
        lastChangeCount = count
        // Copied files come with their Finder icon as a picture; that is not
        // what the user copied.
        guard !types.contains(.fileURL), let source = readImageSource(types: types),
            pasteboard.changeCount == count else { return }
        let copiedAt = Date.now
        let session = self.session
        conversion = Task.detached(priority: .utility) { [weak self] in
            let image = ClipboardImageCodec.makeImage(from: source)
            await self?.deliver(image, copiedAt: copiedAt, session: session)
        }
    }

    private func deliver(_ image: ClipboardImage?, copiedAt: Date, session: Int) {
        conversion = nil
        guard let image, session == self.session, isRunning else { return }
        onContent(.image(image, copiedAt: copiedAt))
    }

    /// The picture's bytes, if they are small enough to be worth converting.
    private func readImageSource(types: [NSPasteboard.PasteboardType]) -> ClipboardImageCodec.Source? {
        let limit = ClipboardHistory.maximumImageBytes
        if types.contains(.png), let data = pasteboard.data(forType: .png) {
            return data.count <= limit ? .png(data) : nil
        }
        // Uncompressed TIFF is several times larger than the PNG it becomes.
        if types.contains(.tiff), let tiff = pasteboard.data(forType: .tiff),
            tiff.count <= ClipboardImageCodec.maximumSourceBytes {
            return .other(tiff)
        }
        return nil
    }
}

/// Converts a PNG to TIFF only when an app pastes TIFF.
private final class TIFFProvider: NSObject, NSPasteboardItemDataProvider {
    private let png: Data

    init(png: Data) {
        self.png = png
    }

    func pasteboard(_ pasteboard: NSPasteboard?, item: NSPasteboardItem, provideDataForType type: NSPasteboard.PasteboardType) {
        guard type == .tiff, let tiff = ClipboardImageCodec.tiffData(fromPNG: png) else { return }
        item.setData(tiff, forType: .tiff)
    }
}
