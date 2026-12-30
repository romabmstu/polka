import AppKit
import Foundation
import Testing

@testable import PolkaSystem

@MainActor
@Suite struct CalendarAndClipboardTests {
    @Test func hidingEveryCalendarSkipsTheEventQuery() {
        var reads = 0
        func events(excluding ids: Set<String>) -> [String] {
            CalendarService.queryVisible(["work", "home"], excluding: ids, id: { $0 }) { calendars in
                reads += 1
                return calendars
            }
        }
        #expect(events(excluding: ["work", "home"]).isEmpty)
        #expect(reads == 0)
        #expect(events(excluding: ["home"]) == ["work"])
        #expect(events(excluding: []) == ["work", "home"])
        #expect(reads == 2)
    }

    @Test func bitmapLimitsAccountForPixelCountAndColorDepth() {
        #expect(ClipboardImageCodec.fitsBitmapBudget(width: 6016, height: 3384, depth: 8))
        #expect(!ClipboardImageCodec.fitsBitmapBudget(width: 6016, height: 3384, depth: 16))
        #expect(!ClipboardImageCodec.fitsBitmapBudget(width: 10_000, height: 10_000, depth: 8))
        #expect(!ClipboardImageCodec.fitsBitmapBudget(width: .max, height: .max, depth: .max))
    }

    @Test func clearingHistoryDropsPendingAndUnpolledCopies() async throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        var images = 0
        var texts: [String] = []
        let monitor = PasteboardMonitor(pasteboard: board) { content in
            switch content {
            case .image: images += 1
            case .text(let text): texts.append(text)
            }
        }
        monitor.start()
        defer { monitor.stop() }
        let bitmap = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let png = try #require(bitmap.representation(using: .png, properties: [:]))
        board.clearContents()
        board.setData(png, forType: .png)
        monitor.poll()
        let beforeClear = try #require(monitor.conversion)
        board.clearContents()
        board.setString("before clear", forType: .string)
        monitor.discardPending()
        monitor.poll()
        await beforeClear.value
        #expect(images == 0)
        #expect(texts.isEmpty)
        board.clearContents()
        board.setData(png, forType: .png)
        monitor.poll()
        let afterClear = try #require(monitor.conversion)
        await afterClear.value
        #expect(images == 1)
        board.clearContents()
        board.setString("after clear", forType: .string)
        monitor.poll()
        #expect(texts == ["after clear"])
    }
}
