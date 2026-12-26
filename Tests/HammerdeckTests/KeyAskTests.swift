import XCTest
import AppKit
import SwiftUI
@testable import HammerdeckKit

/// Two things want one shortcut: who is asked, what an answer does, and what each row says
/// afterwards. The rules themselves are covered headless (key_claims.lua); this is the
/// wiring from a click in the UI to those rules, on the real stack.
///
/// The pair: Password Generator ships on ⌃⌥⌘P, and Insert Date & Time is moved onto it.
@MainActor
final class KeyAskTests: XCTestCase {
    private let newcomer = "password_generator", holder = "insert_datetime"
    private let contested = TriggerSpec(type: "hotkey", mods: ["ctrl", "alt", "cmd"], key: "p")
    private let free = TriggerSpec(type: "hotkey", mods: ["ctrl", "shift"], key: "9")
    private var host: TestHost { TestHost.shared }
    private var store: SettingsStore { host.store }

    private var asked: [KeyQuestion] = []
    private var baseline = 0.0

    override func setUp() async throws {
        store.setEnabled(newcomer, false)
        store.setEnabled(holder, false)
        baseline = liveHandles
        XCTAssertNil(store.setTrigger(holder, "main", contested))
        store.setEnabled(holder, true)
        XCTAssertTrue(isLive(holder), "the fixture must start with the key held")
        XCTAssertFalse(isLive(newcomer))
        asked = []
    }

    override func tearDown() async throws {
        answer(.cancel)
        for rule in store.rules { store.removeRule(rule.id) }
        // Both off before either is reset: a default the other one still holds would be asked about.
        for id in [newcomer, holder] { store.setEnabled(id, false) }
        for id in [newcomer, holder] { XCTAssertNil(store.clearTrigger(id, "main")) }
        for name in ["answers", "owners"] {
            UserDefaults.standard.removeObject(forKey: "hammerdeck.keys.\(name)")
        }
        XCTAssertEqual(liveHandles, baseline, "every hotkey this test registered is released")
    }

    private func answer(_ answers: KeyAskDialog.Answer...) {
        var left = answers
        store.askKey = { [weak self] question in
            self?.asked.append(question)
            return left.count > 1 ? left.removeFirst() : left[0]
        }
    }

    private var liveHandles: Double {
        (store.callValue("platform.registry", "liveHandleCount") as Double?) ?? -1
    }
    private func isLive(_ id: String) -> Bool {
        store.callValue("platform.keyclaims", "isLive", [.string(id + ".main")]) ?? false
    }
    private func action(_ id: String) -> ActionInfo? {
        store.features.first { $0.id == id }?.actions.first { $0.id == "main" }
    }
    private func isOn(_ id: String) -> Bool { store.features.first { $0.id == id }?.enabled ?? false }
    private func name(_ id: String) -> String { store.features.first { $0.id == id }?.name ?? "?" }

    /// Everything stored about shortcuts and switches, to prove "nothing changed".
    private var stored: [String: String] {
        UserDefaults.standard.dictionaryRepresentation()
            .filter { $0.key.hasPrefix("hammerdeck.") }.mapValues { "\($0)" }
    }

    // MARK: switching a feature on

    func testEnableAsksAndCancelLeavesItOff() {
        let before = stored
        answer(.cancel)
        store.requestSetEnabled(newcomer, true)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(asked.first?.shortcut, "⌃⌥⌘P")
        XCTAssertEqual(asked.first?.wants, name(newcomer))
        XCTAssertEqual(asked.first?.holds, name(holder))
        XCTAssertFalse(isOn(newcomer))
        XCTAssertTrue(isLive(holder))
        XCTAssertEqual(stored, before)
    }

    func testEnableTheNewcomerTakesTheKeyAndTheAnswerSticks() {
        answer(.wants)
        store.requestSetEnabled(newcomer, true)
        XCTAssertTrue(isLive(newcomer))
        XCTAssertTrue(isOn(holder), "the one that lost the key stays on")
        XCTAssertFalse(isLive(holder))
        XCTAssertEqual(action(holder)?.waiting?.by, name(newcomer))
        XCTAssertEqual(action(holder)?.waiting?.chosen, true)
        XCTAssertNil(action(holder)?.liveTrigger, "no surface may advertise a key that runs something else")

        store.requestSetEnabled(newcomer, false)
        XCTAssertTrue(isLive(holder), "the key comes back by itself")
        XCTAssertNil(action(holder)?.waiting)
        store.requestSetEnabled(newcomer, true)
        XCTAssertTrue(isLive(newcomer))
        XCTAssertEqual(asked.count, 1, "asked once, never again")
    }

    func testEnableTheHolderKeepsTheKey() {
        answer(.holds)
        store.requestSetEnabled(newcomer, true)
        XCTAssertTrue(isOn(newcomer))
        XCTAssertTrue(isLive(holder))
        XCTAssertEqual(action(newcomer)?.waiting?.chosen, true)
        XCTAssertEqual(action(newcomer)?.waiting?.canTake, false)
    }

    func testABulkEnableNeverAsksAndItsRowOffersTheKey() throws {
        answer(.wants)
        store.setEnabled(newcomer, true)      // what Enable Essentials and an agent call
        XCTAssertTrue(asked.isEmpty)
        XCTAssertTrue(isLive(holder))
        let wait = try XCTUnwrap(action(newcomer)?.waiting)
        XCTAssertEqual(wait.by, name(holder))
        XCTAssertTrue(wait.canTake)

        store.takeKey(wait)
        XCTAssertTrue(asked.isEmpty, "the button is the answer; it does not ask")
        XCTAssertTrue(isLive(newcomer))
        XCTAssertEqual(action(holder)?.waiting?.chosen, true)
    }

    // MARK: rebind, reset, swap

    func testRebindOntoATakenKey() {
        XCTAssertNil(store.setTrigger(newcomer, "main", free))
        store.setEnabled(newcomer, true)
        XCTAssertEqual(store.keyHolder(newcomer, "main", contested), name(holder))
        XCTAssertNil(store.keyHolder(newcomer, "main", free))

        for unchanged in [KeyAskDialog.Answer.cancel, .holds] {
            let before = stored
            answer(unchanged)
            XCTAssertEqual(store.setTrigger(newcomer, "main", contested), .unchanged)
            XCTAssertEqual(action(newcomer)?.liveTrigger?.key, "9", "still on the key that worked")
            XCTAssertTrue(isLive(holder))
            XCTAssertEqual(stored, before)
        }
        answer(.wants)
        XCTAssertNil(store.setTrigger(newcomer, "main", contested))
        XCTAssertEqual(action(newcomer)?.liveTrigger?.key, "p")
        XCTAssertEqual(action(holder)?.waiting?.by, name(newcomer))
    }

    func testResetToATakenDefaultAsks() {
        XCTAssertNil(store.setTrigger(newcomer, "main", free))
        store.setEnabled(newcomer, true)
        answer(.cancel, .wants)
        XCTAssertEqual(store.clearTrigger(newcomer, "main"), .unchanged)
        XCTAssertEqual(action(newcomer)?.triggerOverridden, true)
        XCTAssertNil(store.clearTrigger(newcomer, "main"))
        XCTAssertEqual(asked.count, 2)
        XCTAssertEqual(action(newcomer)?.triggerOverridden, false)
        XCTAssertTrue(isLive(newcomer))
        XCTAssertFalse(isLive(holder))
    }

    /// Password Generator is off, and its ⌃⌥⌘P is Insert Date & Time's. Trading with a third
    /// action would hand that third one a key it cannot have without asking.
    func testSwapAsksWhenAThirdOneHasTheKey() {
        let third = "locate_pointer"
        let action = "locate"
        guard let actions = store.features.first(where: { $0.id == third })?.actions,
              let thirdAction = actions.first(where: { $0.id == action }) ?? actions.first
        else { return XCTFail("no \(third)") }
        store.setEnabled(third, true)
        defer {
            store.clearTrigger(third, thirdAction.id)
            store.setEnabled(third, false)
        }
        let before = stored
        answer(.cancel)
        XCTAssertEqual(store.swapTriggers(third, thirdAction.id, newcomer, "main"), .unchanged)
        XCTAssertEqual(asked.map(\.situation), [.swap])
        XCTAssertEqual(asked.first?.holds, name(holder))
        XCTAssertEqual(stored, before)
        answer(.wants)
        XCTAssertNil(store.swapTriggers(third, thirdAction.id, newcomer, "main"))
        XCTAssertFalse(isLive(holder))
        answer(.cancel)
    }

    // MARK: rules

    private func ruleJSON(_ id: String) -> String {
        """
        {"id":"\(id)","name":"Note","on":{"type":"hotkey","mods":["cmd","alt","ctrl"],"key":"p"},
         "effect":{"kind":"notify","title":"t","text":"x"}}
        """
    }

    func testSavingARuleOnATakenKeyAsks() throws {
        answer(.cancel)
        XCTAssertEqual(store.addRule(ruleJSON("r1")), .unchanged)
        XCTAssertEqual(asked.map(\.situation), [.rule])
        XCTAssertTrue(store.rules.isEmpty, "nothing saved")

        answer(.holds)
        XCTAssertNil(store.addRule(ruleJSON("r1")))
        XCTAssertEqual(store.rules.first?.waiting?.by, name(holder))
        XCTAssertTrue(isLive(holder))

        store.setEnabled(holder, false)
        store.refreshRules()
        XCTAssertNil(store.rules.first?.waiting, "the rule runs the moment the key is free")
        store.setEnabled(holder, true)

        answer(.wants)
        store.removeRule("r1")
        XCTAssertNil(store.addRule(ruleJSON("r2")))
        XCTAssertNil(store.rules.first?.waiting)
        XCTAssertNotNil(action(holder)?.waiting, "the catalog is re-read too")
    }

    func testSwitchingARuleOnAsks() {
        store.setEnabled(holder, false)
        XCTAssertNil(store.addRule(ruleJSON("r1")))
        store.setRuleEnabled("r1", false)
        store.setEnabled(holder, true)
        answer(.cancel)
        store.setRuleEnabled("r1", true)
        XCTAssertEqual(asked.count, 1)
        XCTAssertEqual(store.rules.first?.enabled, false)
        answer(.wants)
        store.setRuleEnabled("r1", true)
        XCTAssertEqual(store.rules.first?.enabled, true)
        XCTAssertFalse(isLive(holder))
    }

    // MARK: a Window Snap placement

    /// A saved placement's shortcut is shown and recorded in the placement list, not among
    /// the feature's other shortcuts, so the notice has to be there too.
    func testAPlacementRowKnowsItsKeyIsTaken() throws {
        let snap = "window_snap", preset = "preset_t1"
        let option = try XCTUnwrap(store.features.first { $0.id == snap }?.options
            .first { $0.type == "placementList" })
        let wasOn = isOn(snap)
        store.setEnabled(snap, false)
        store.setEnabled(holder, false)
        store.setOptionValue(snap, option, PlacementRow.encode(
            [PlacementRow(id: "t1", name: "Reading", x: 0, y: 0, w: 0.4, h: 1)]))
        store.reload()
        defer {
            store.setEnabled(snap, false)
            store.clearTrigger(snap, preset)
            store.setOptionValue(snap, option, "")
            store.reload()
            store.setEnabled(snap, wasOn)
        }
        XCTAssertNil(store.setTrigger(snap, preset, contested))
        store.setEnabled(holder, true)
        store.setEnabled(snap, true)
        let editor = PlacementListEditor(store: store, featureId: snap, option: option)
        XCTAssertEqual(editor.comboFor("t1").key, "p", "the row still shows the key it wants")
        let wait = try XCTUnwrap(editor.comboFor("t1").waiting, "...and that the key is not its own")
        XCTAssertEqual(wait.by, name(holder))
        XCTAssertTrue(wait.canTake)
        editor.take(wait)
        XCTAssertNil(editor.comboFor("t1").waiting)
        XCTAssertEqual(action(holder)?.waiting?.chosen, true, "the button gave the placement its key")
    }

    // MARK: the popup and the controls behind it

    func testPopupNamesBothSidesAndOnlyANameIsAnAnswer() throws {
        let raw: [String: Any] = ["shortcut": "⌃⌥⌘P", "wants": "Alpha", "holds": "Beta", "off": false]
        var explanations = Set<String>()
        for situation in [KeyQuestion.Situation.enable, .rebind, .swap, .rule] {
            let question = try XCTUnwrap(KeyQuestion(situation, raw))
            let alert = KeyAskDialog.alert(for: question)
            for part in ["⌃⌥⌘P", "Beta"] { XCTAssertTrue(alert.messageText.contains(part)) }
            XCTAssertEqual(alert.buttons.prefix(2).map(\.title), ["Alpha", "Beta"])
            XCTAssertEqual(alert.buttons.map(\.keyEquivalent), ["", "", "\u{1b}"],
                           "Return picks nobody; Esc changes nothing")
            XCTAssertFalse(alert.informativeText.contains("%"), "every slot is filled")
            explanations.insert(alert.informativeText)
        }
        var off = raw
        off["off"] = true
        explanations.insert(try XCTUnwrap(KeyQuestion(.rebind, off)).explanation)
        XCTAssertEqual(explanations.count, 5, "each situation explains its own outcome")
        XCTAssertNil(KeyQuestion(.rebind, nil), "a free key raises no question")

        XCTAssertEqual(KeyAskDialog.answer(for: .alertFirstButtonReturn), .wants)
        XCTAssertEqual(KeyAskDialog.answer(for: .alertSecondButtonReturn), .holds)
        for other in [NSApplication.ModalResponse.alertThirdButtonReturn, .abort, .stop, .cancel] {
            XCTAssertEqual(KeyAskDialog.answer(for: other), .cancel)
        }
    }

    /// The switch flips itself before it reports the click, and a cancelled enable changes
    /// no state for SwiftUI to notice. It must still end up showing "off".
    func testACancelledEnableFlipsTheSwitchBack() throws {
        answer(.cancel)
        let view = NSHostingView(rootView: SwitchFixture(store: store, id: newcomer))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 200, height: 60),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        let control = try XCTUnwrap(Self.firstSwitch(in: view), "SwiftUI draws this toggle as an NSSwitch")
        XCTAssertEqual(control.state, .off)
        control.performClick(nil)
        XCTAssertEqual(asked.count, 1, "the click reached the store")
        let deadline = Date(timeIntervalSinceNow: 2)
        while control.state != .off, Date() < deadline {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        }
        XCTAssertEqual(control.state, .off)
    }

    private struct SwitchFixture: View {
        @ObservedObject var store: SettingsStore
        let id: String
        var body: some View {
            Toggle("", isOn: Binding(get: { store.features.first { $0.id == id }?.enabled ?? false },
                                     set: { store.requestSetEnabled(id, $0) }))
                .toggleStyle(.switch).labelsHidden()
        }
    }

    private static func firstSwitch(in view: NSView) -> NSSwitch? {
        if let s = view as? NSSwitch { return s }
        for sub in view.subviews { if let s = firstSwitch(in: sub) { return s } }
        return nil
    }
}
