import AppKit
import SwiftUI

// A shortcut two things want: the question put to the user, and the notice on the row
// of whoever is left without it. Who holds what is decided by platform.keyclaims on the
// Lua side; this file only words it.

/// "Who gets this key?" -- keyclaims.question, plus what the user was doing.
struct KeyQuestion: Equatable {
    /// What raised it. It decides what the second line of the popup explains, since
    /// "leave it with the holder" means something different each time.
    enum Situation { case enable, rebind, swap, rule }

    let situation: Situation
    let shortcut: String    // the contested combo, as glyphs
    let wants: String       // who is asking for it
    let holds: String       // who has it now
    let action: String      // enable only: the action id the answer is for
    let wantsIsOff: Bool    // rebind only: the asking feature is switched off

    init?(_ situation: Situation, _ dict: [String: Any]?) {
        guard let dict, let holds = dict["holds"] as? String else { return nil }
        self.situation = situation
        self.shortcut = dict.str("shortcut")
        self.wants = dict.str("wants")
        self.holds = holds
        self.action = dict.str("action")
        self.wantsIsOff = dict.bool("off")
    }

    var title: String {
        String(format: Strings.t("keys.ask.title", default: "%1$@ is in use by %2$@. Who gets it?"),
               shortcut, holds)
    }

    var explanation: String {
        let text: String
        switch situation {
        case .enable:
            text = Strings.t("keys.ask.enable",
                default: "You are turning on %1$@. Whoever does not get the key is still on, and can be given another one. Change nothing, and %1$@ stays off.")
        case .rebind where wantsIsOff:
            text = Strings.t("keys.ask.off",
                default: "%1$@ is off. If you give it the key, %2$@ goes on using it until you turn %1$@ on.")
        case .rebind:
            text = Strings.t("keys.ask.rebind",
                default: "If %1$@ gets it, %2$@ stays on but needs another shortcut. If %2$@ keeps it, %1$@ stays as it is now.")
        case .swap:
            text = Strings.t("keys.ask.swap",
                default: "This swap would give %1$@ the key. If %1$@ gets it, %2$@ stays on but needs another shortcut. If %2$@ keeps it, nothing is swapped.")
        case .rule:
            text = Strings.t("keys.ask.rule",
                default: "The rule is saved and on either way. Whoever does not get the key waits, and has it back once it is free.")
        }
        return String(format: text, wants, holds)
    }
}

/// Why a change to a shortcut or a rule was not made; nil in its place means it was.
enum KeyRefusal: Equatable {
    case unchanged          // the user was asked, and left things as they were
    case refused(String)    // the registry's reason
}

@MainActor
enum KeyAskDialog {
    enum Answer { case wants, holds, cancel }

    private static var isOpen = false

    /// Ask, and wait for the answer. A second question while one is on screen is
    /// answered "change nothing": two stacked popups about one key cannot both be right.
    static func ask(_ question: KeyQuestion) -> Answer {
        guard !isOpen else { return .cancel }
        isOpen = true
        defer { isOpen = false }
        return answer(for: alert(for: question).runModal())
    }

    static func alert(for question: KeyQuestion) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = question.title
        alert.informativeText = question.explanation
        // No default button: Return must not pick a side the user has not read.
        alert.addButton(withTitle: question.wants).keyEquivalent = ""
        alert.addButton(withTitle: question.holds).keyEquivalent = ""
        alert.addButton(withTitle: Strings.t("keys.ask.cancel", default: "Change Nothing"))
            .keyEquivalent = "\u{1b}"
        return alert
    }

    /// Only the two names are an answer; Esc and a popup that was closed for us (the app
    /// quitting) both change nothing.
    static func answer(for response: NSApplication.ModalResponse) -> Answer {
        switch response {
        case .alertFirstButtonReturn:  return .wants
        case .alertSecondButtonReturn: return .holds
        default:                       return .cancel
        }
    }
}

/// Why a shortcut or a rule is switched on but has no key: keyclaims.waiting.
struct KeyWait: Equatable {
    let claim: String       // what to hand back to keyclaims.take
    let by: String          // who has the key
    let chosen: Bool        // the user gave it to them (false = nobody was there to ask)
    let failure: String?    // set instead of `by` when macOS refused the key

    init?(_ dict: [String: Any]?) {
        guard let dict, let claim = dict["claim"] as? String else { return nil }
        self.claim = claim
        self.by = dict.str("by")
        self.chosen = dict.bool("chosen")
        self.failure = dict.strOpt("err")
    }

    /// "Give it to me" is offered only where nobody has been asked yet.
    var canTake: Bool { failure == nil && !chosen }

    var text: String {
        if failure != nil {
            return Strings.t("keys.wait.failed", default: "macOS did not accept this shortcut")
        }
        return String(format: chosen
            ? Strings.t("keys.wait.chosen", default: "The key went to %@")
            : Strings.t("keys.wait.held", default: "In use by %@"), by)
    }
}

/// The line under a shortcut (or a rule) that is waiting for its key.
struct KeyWaitNotice: View {
    let wait: KeyWait
    var compact = false     // the Shortcut Map's status column: no button frame
    let take: () -> Void
    let setAnother: () -> Void

    var body: some View {
        // Beside each other where there is room, else stacked: the name of whoever has the
        // key is the point of the line, so it must not be what gets cut.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 5) { message.lineLimit(1); button }
            VStack(alignment: .leading, spacing: 1) { message.lineLimit(2); button }
        }
        .font(.caption)
    }

    private var message: some View {
        Text(wait.canTake ? wait.text : wait.text + Strings.t("keys.wait.then", default: "."))
            .foregroundStyle(compact ? .primary : .secondary)
            .help(wait.failure ?? wait.text)
    }

    @ViewBuilder private var button: some View {
        if !wait.canTake {
            Button(Strings.t("keys.wait.another", default: "Set another one"), action: setAnother)
                .buttonStyle(.link)
        } else if compact {
            takeButton.buttonStyle(.link)
        } else {
            takeButton.controlSize(.small)
        }
    }

    private var takeButton: some View {
        Button(Strings.t("keys.wait.take", default: "Use It Here"), action: take)
    }
}
