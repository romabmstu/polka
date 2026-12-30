import Foundation
import PolkaCore
import Testing

@MainActor
@Suite struct InteractionTests {
    @Test func filesSwitchSectionsOnceAndDoNotOverrideLaterNavigation() {
        let panel = PanelState()
        panel.expand()
        let firstDrop = panel.navigationID
        panel.showDroppedFiles(from: firstDrop)
        #expect(panel.section == .shelf)
        panel.section = .tabs
        panel.showDroppedFiles(from: firstDrop)
        #expect(panel.section == .tabs)
        let secondDrop = panel.navigationID
        panel.collapse()
        panel.expand()
        panel.showDroppedFiles(from: secondDrop)
        #expect(panel.section == .tabs)
    }

    @Test func throneKeysStayOutOfClipboardHistoryInBothPollOrders() {
        let model = ClipboardModel()
        let first = String(repeating: "A", count: 43)
        let second = String(repeating: "B", count: 42) + "A"
        let other = String(repeating: "C", count: 42) + "A"
        model.recordText(first, source: "moe.Throne.macosx")
        #expect(model.history.entries.isEmpty)
        model.recordText(first, source: nil)
        model.recordText(other, source: nil)
        #expect(model.history.entries.count == 2)
        model.excludeThroneKey(" \(first)\n")
        model.excludeThroneKey(second)
        model.recordText(second, source: nil)
        model.recordText(first, source: nil)
        #expect(model.history.entries.map(\.text) == [other])
    }

    @Test func changingSectionsEndsEditingWithoutUnpinning() {
        let panel = PanelState()
        panel.expand(pinned: true)
        panel.section = .translator
        panel.isEditingText = true
        panel.section = .overview
        #expect(!panel.isEditingText)
        #expect(panel.isPinned)
        panel.collapse()
        #expect(!panel.isPinned)
    }

    @Test func repeatedOpenAndCloseNotifyOnce() {
        let panel = PanelState()
        var opens = 0
        var closes = 0
        panel.onExpand = { opens += 1 }
        panel.onCollapse = { closes += 1 }
        panel.expand()
        panel.expand(pinned: true)
        #expect(panel.isPinned)
        panel.collapse()
        panel.collapse()
        #expect(opens == 1 && closes == 1)
    }

    @Test func restoresNewSectionsOnEveryLaunch() throws {
        let name = "PolkaTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        defaults.set(try JSONEncoder().encode(["overview", "tabs"]), forKey: "sections")
        defaults.set(Double.infinity, forKey: "hoverDelay")
        let first = Preferences(defaults: defaults)
        #expect((0...0.6).contains(first.hoverDelay))
        #expect(first.sections == [.overview, .tabs, .translator])
        let second = Preferences(defaults: defaults)
        #expect(second.sections == first.sections)
        second.setEnabled(.translator, false)
        #expect(!Preferences(defaults: defaults).isEnabled(.translator))
    }

    @Test func editedTextRejectsLateTranslationsBeforeDebounce() throws {
        let name = "PolkaTests-\(UUID())"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let translator = TranslatorModel(defaults: defaults)
        translator.input = "hello"
        let first = try #require(translator.makeRequest())
        translator.input = "good morning"
        translator.finish(first, translation: "stale")
        #expect(translator.output.isEmpty)
        #expect(translator.history.entries.isEmpty)
        let second = try #require(translator.makeRequest())
        translator.swapLanguages()
        translator.fail(second, message: "stale")
        #expect(translator.errorText == nil)
        let third = try #require(translator.makeRequest())
        translator.finish(third, translation: "fresh")
        translator.fail(third, message: "late error")
        #expect(translator.output == "fresh")
        translator.input = "different"
        #expect(translator.output.isEmpty)
    }
}
