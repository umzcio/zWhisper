import AppKit
import ApplicationServices
import Carbon.HIToolbox
import KeyboardShortcuts

extension KeyboardShortcuts.Name {
    /// Spec §4.1: toggle recording.
    static let toggleRecording = Self("toggleRecording", initial: .init(.space, modifiers: [.option, .shift]))
    /// §3.5 push-to-talk. Legacy read/unregister only (migration to
    /// PTTShortcut in UserDefaults) — never register this name: a handler-less
    /// Carbon hotkey swallows the key system-wide.
    static let pushToTalk = Self("pushToTalk")
    /// §3.5: change mode (cycle), ⌥⇧K.
    static let changeModeCycle = Self("changeModeCycle", initial: .init(.k, modifiers: [.option, .shift]))
    /// §4.2: ⌘1–⌘7 live mode select (built-in library indices).
    static let modeDigit1 = Self("modeDigit1", initial: .init(.one, modifiers: [.command]))
    static let modeDigit2 = Self("modeDigit2", initial: .init(.two, modifiers: [.command]))
    static let modeDigit3 = Self("modeDigit3", initial: .init(.three, modifiers: [.command]))
    static let modeDigit4 = Self("modeDigit4", initial: .init(.four, modifiers: [.command]))
    static let modeDigit5 = Self("modeDigit5", initial: .init(.five, modifiers: [.command]))
    static let modeDigit6 = Self("modeDigit6", initial: .init(.six, modifiers: [.command]))
    static let modeDigit7 = Self("modeDigit7", initial: .init(.seven, modifiers: [.command]))

    /// Bare Return confirms a pending review (PasteGuard). Registered only
    /// while a review waits — a registered Return is exclusive system-wide,
    /// which is exactly why it can't leak a newline into the target app.
    static let confirmReview = Self("confirmReview")

    static let modeDigits: [KeyboardShortcuts.Name] = [
        modeDigit1, modeDigit2, modeDigit3, modeDigit4, modeDigit5, modeDigit6, modeDigit7,
    ]
}

/// Global hotkeys (architecture §3.5). Toggle-style bindings via
/// KeyboardShortcuts; PTT hold (NSEvent monitors) arrives in M7.
@MainActor
final class HotkeyManager {
    func setUp(
        onToggleRecording: @escaping @MainActor () -> Void,
        onCancel: @escaping @MainActor () -> Void,
        onCycleMode: @escaping @MainActor () -> Void,
        onModeDigit: @escaping @MainActor (Int) -> Void,
        onConfirmReview: @escaping @MainActor () -> Void,
        onReviewInterrupted: @escaping @MainActor () -> Void
    ) {
        KeyboardShortcuts.onKeyDown(for: .toggleRecording) {
            Task { @MainActor in onToggleRecording() }
        }
        KeyboardShortcuts.onKeyDown(for: .changeModeCycle) {
            Task { @MainActor in onCycleMode() }
        }
        for (index, name) in KeyboardShortcuts.Name.modeDigits.enumerated() {
            KeyboardShortcuts.onKeyDown(for: name) {
                Task { @MainActor in onModeDigit(index + 1) }
            }
        }
        // ⌘-digits start unclaimed: they are only registered while the popover
        // is open, so iTerm/Chrome keep their tab shortcuts otherwise (§4.2
        // uses them "while recording" anyway).
        setModeDigitsEnabled(false)
        setUpCancelMonitor(onCancel: onCancel)

        KeyboardShortcuts.onKeyDown(for: .confirmReview) {
            Task { @MainActor in onConfirmReview() }
        }
        // Never left registered across launches (KeyboardShortcuts persists it).
        setReviewKeys(.off)
        // While a review waits, any other key means the user moved on: discard,
        // so a Return meant for something else can never paste it later.
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, self.reviewActive, !CancelShortcut.matches(event) else { return }
            Task { @MainActor in onReviewInterrupted() }
        }
    }

    private var reviewActive = false

    /// `.watching`: any key but the cancel chord discards the review.
    /// `.armed`: also claims bare Return to paste it. AppState arms Return
    /// only after a short delay and never under Secure Input, where the
    /// watching monitor is blind.
    func setReviewKeys(_ keys: AppState.ReviewKeys) {
        reviewActive = keys != .off
        KeyboardShortcuts.setShortcut(keys == .armed ? .init(.return) : nil, for: .confirmReview)
    }

    /// §4.2 cancel (Esc by default): an observe-only NSEvent monitor, not a
    /// KeyboardShortcuts registration. A *registered* bare Esc steals Escape
    /// from every app system-wide, and disabling it dynamically breaks the
    /// Recorder's display — so it lives outside KeyboardShortcuts entirely.
    /// AppState.cancel() self-guards (only acts when the popover is open).
    private func setUpCancelMonitor(onCancel: @escaping @MainActor () -> Void) {
        NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            guard CancelShortcut.matches(event) else { return }
            Task { @MainActor in onCancel() }
        }
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if CancelShortcut.matches(event) {
                Task { @MainActor in onCancel() }
            }
            return event
        }
    }

    /// Claims/releases ⌘1–⌘7 globally. Carbon hotkeys are exclusive — while we
    /// hold them, frontmost apps never see the events — so we only hold them
    /// when a mode switch is actually possible (popover open).
    func setModeDigitsEnabled(_ enabled: Bool) {
        for name in KeyboardShortcuts.Name.modeDigits {
            if enabled {
                KeyboardShortcuts.reset([name])
            } else {
                KeyboardShortcuts.setShortcut(nil, for: name)
            }
        }
    }

    // MARK: Push-to-talk (architecture §3.5)

    /// kVK_RightCommand — the PTT default. A modifier-only key, so it arrives
    /// as flagsChanged, and it types nothing (no editable-focus guard needed,
    /// which is why it beats Space as the default).
    private static let rightCommandKeyCode: UInt16 = 54

    private var pttHeld = false

    /// Hand-rolled PTT (KeyboardShortcuts never reports key-up, §3.5). Hold
    /// right ⌘ (or a custom key recorded in Settings → Shortcuts) to dictate;
    /// release to stop + paste. §10.1 mitigations: any other key while held is
    /// an implicit release, and the active-duration cap bounds a stuck hold.
    func setUpPushToTalk(
        onStart: @escaping @MainActor () -> Void,
        onStop: @escaping @MainActor () -> Void
    ) {
        // One-time migration: the M7 KeyboardShortcuts recorder registered the
        // recorded PTT key as a handler-less Carbon hotkey, swallowing it
        // system-wide until relaunch. Move the binding to plain UserDefaults
        // and unregister it.
        if PTTShortcut.current == nil, let legacy = KeyboardShortcuts.getShortcut(for: .pushToTalk) {
            PTTShortcut.store(KeyChord(
                keyCode: UInt16(legacy.carbonKeyCode),
                modifiers: Int(legacy.modifiers.intersection([.command, .option, .control, .shift]).rawValue)
            ))
        }
        KeyboardShortcuts.setShortcut(nil, for: .pushToTalk)

        AppState.logToStderr(
            "ptt setup: ax=\(AXIsProcessTrusted()) listenEvent=\(CGPreflightListenEventAccess()) \(Self.secureInputDescription())"
        )
        watchSecureInput()

        NSEvent.addGlobalMonitorForEvents(matching: [.flagsChanged]) { [weak self] event in
            guard let self, event.keyCode == Self.rightCommandKeyCode else { return }
            AppState.logToStderr("ptt right⌘ \(event.modifierFlags.contains(.command) ? "down" : "up") (global)")
            // Right ⌘ pressed vs released: the .command flag flips with it.
            if event.modifierFlags.contains(.command) {
                self.pttPress(onStart)
            } else {
                self.pttRelease(onStop)
            }
        }
        NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return }
            if let chord = PTTShortcut.current, event.keyCode == chord.keyCode {
                // Release on keyUp regardless of the current modifier mask —
                // the user may lift the modifier before the key.
                if event.type == .keyUp {
                    self.pttRelease(onStop)
                    return
                }
                guard event.type == .keyDown, !event.isARepeat, chord.matches(event) else { return }
                // §10.1: a character-typing PTT key must not fire while a text
                // field is editable (it would type). Right ⌘ types nothing and
                // skips this guard; without AX trust the guard can't run and
                // custom-key PTT stays disabled.
                guard !Self.focusedElementIsEditable() else { return }
                self.pttPress(onStart)
                return
            }
            // §10.1: any other key while held = implicit release (no stuck hold).
            if self.pttHeld, event.type == .keyDown {
                self.pttRelease(onStop)
            }
        }
        // Same handling when our own app is key (e.g. the mode pill).
        NSEvent.addLocalMonitorForEvents(matching: [.flagsChanged]) { [weak self] event in
            guard let self, event.keyCode == Self.rightCommandKeyCode else { return event }
            AppState.logToStderr("ptt right⌘ \(event.modifierFlags.contains(.command) ? "down" : "up") (local)")
            if event.modifierFlags.contains(.command) {
                self.pttPress(onStart)
            } else {
                self.pttRelease(onStop)
            }
            return event
        }
    }

    /// Diagnostics: while Secure Keyboard Entry is on (any app, or a stale
    /// grant left over from loginwindow), global key monitors receive nothing,
    /// so PTT goes dead without an error. Log transitions and the holder.
    private func watchSecureInput() {
        Task { @MainActor in
            var last = IsSecureEventInputEnabled()
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(2))
                let now = IsSecureEventInputEnabled()
                if now != last {
                    AppState.logToStderr("secure input changed: \(Self.secureInputDescription())")
                    last = now
                }
            }
        }
    }

    private static func secureInputDescription() -> String {
        guard IsSecureEventInputEnabled() else { return "secureInput=off" }
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        guard let pid = session?["kCGSSessionSecureInputPID"] as? Int32 else { return "secureInput=on" }
        let name = NSRunningApplication(processIdentifier: pid)?.localizedName ?? "?"
        return "secureInput=on (pid \(pid) \(name))"
    }

    private func pttPress(_ action: @escaping @MainActor () -> Void) {
        guard !pttHeld else {
            AppState.logToStderr("ptt press ignored (already held)")
            return
        }
        pttHeld = true
        Task { @MainActor in action() }
    }

    /// §10.1 editable-focus guard: true when the frontmost app's focused
    /// element is a text-ish control. Without Accessibility trust we can't
    /// know — return true so custom character keys stay disabled (degraded).
    private static func focusedElementIsEditable() -> Bool {
        guard AXIsProcessTrusted() else { return true }
        var element: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            AXUIElementCreateSystemWide(),
            kAXFocusedUIElementAttribute as CFString,
            &element
        ) == .success, let element else { return false }
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(
            element as! AXUIElement,
            kAXRoleAttribute as CFString,
            &role
        ) == .success, let role = role as? String else { return false }
        return [
            kAXTextFieldRole, kAXTextAreaRole, kAXComboBoxRole, "AXSearchField", "AXSecureTextField",
        ].contains(role)
    }

    private func pttRelease(_ action: @escaping @MainActor () -> Void) {
        guard pttHeld else { return }
        pttHeld = false
        Task { @MainActor in action() }
    }
}

/// A key chord stored in UserDefaults — deliberately NOT registered with
/// KeyboardShortcuts, so recording a binding never creates a handler-less
/// global Carbon hotkey that swallows the key system-wide. Used for cancel
/// (§4.2) and custom push-to-talk (§3.5); observe-only NSEvent monitors match
/// key events against the stored chord.
struct KeyChord: Equatable, Codable, Sendable {
    var keyCode: UInt16
    /// NSEvent.ModifierFlags rawValue masked to ⌃⌥⇧⌘.
    var modifiers: Int

    func matches(_ event: NSEvent) -> Bool {
        guard event.keyCode == keyCode else { return false }
        return event.modifierFlags.intersection([.command, .option, .control, .shift]).rawValue == UInt(modifiers)
    }

    static func load(defaultsKey: String) -> KeyChord? {
        guard let data = UserDefaults.standard.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(KeyChord.self, from: data)
    }

    static func save(_ chord: KeyChord, defaultsKey: String) {
        if let data = try? JSONEncoder().encode(chord) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
        }
    }

    static func clear(defaultsKey: String) {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }

    /// "⌥⇧K" / "esc"-style display for the Settings recorder.
    @MainActor
    var displayText: String {
        var text = ""
        let flags = NSEvent.ModifierFlags(rawValue: UInt(modifiers))
        if flags.contains(.control) { text += "⌃" }
        if flags.contains(.option) { text += "⌥" }
        if flags.contains(.shift) { text += "⇧" }
        if flags.contains(.command) { text += "⌘" }
        return text + Self.keyName(for: keyCode)
    }

    @MainActor
    private static func keyName(for keyCode: UInt16) -> String {
        switch keyCode {
        case 53: return "esc"
        case 49: return "Space"
        case 36: return "↩"
        case 48: return "⇥"
        case 51: return "⌫"
        case 76: return "↵"
        case 123: return "←"
        case 124: return "→"
        case 125: return "↓"
        case 126: return "↑"
        default:
            // Letters/digits via KeyboardShortcuts' formatter where it exists.
            // Main actor only: that's where the library's `description` lives.
            let formatted = KeyboardShortcuts.Shortcut(carbonKeyCode: Int(keyCode), carbonModifiers: 0).description
            return formatted.isEmpty ? "?" : formatted
        }
    }
}

/// The Cancel-dictation binding (§4.2, default Esc) — observe-only monitor,
/// never a registered hotkey (a registered bare Esc steals Escape everywhere).
enum CancelShortcut {
    static let defaultsKey = "zw.cancelShortcut"
    static let escape = KeyChord(keyCode: 53, modifiers: 0)
    static var current: KeyChord { KeyChord.load(defaultsKey: defaultsKey) ?? CancelShortcut.escape }
    static func store(_ chord: KeyChord) { KeyChord.save(chord, defaultsKey: defaultsKey) }
    static func clear() { KeyChord.clear(defaultsKey: defaultsKey) }
    static func matches(_ event: NSEvent) -> Bool { current.matches(event) }
}

/// Settings → Shortcuts "Reset to defaults" (§6.6): ⌥⇧Space toggle, right-⌘
/// PTT, Esc cancel, ⌥⇧K cycle. ⌘-digits are left alone — HotkeyManager
/// claims/releases them with popover visibility.
enum ShortcutDefaults {
    @MainActor
    static func restore() {
        KeyboardShortcuts.reset(.toggleRecording, .changeModeCycle)
        PTTShortcut.clear()
        CancelShortcut.clear()
    }
}

/// Custom push-to-talk key (§3.5). Nil = the default hold on right ⌘.
enum PTTShortcut {
    static let defaultsKey = "zw.pttShortcut"
    static var current: KeyChord? { KeyChord.load(defaultsKey: defaultsKey) }
    static func store(_ chord: KeyChord) { KeyChord.save(chord, defaultsKey: defaultsKey) }
    static func clear() { KeyChord.clear(defaultsKey: defaultsKey) }
}
