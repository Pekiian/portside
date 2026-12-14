import AppKit
import Carbon.HIToolbox

/// A key combination the user recorded. The label is captured at record time,
/// so it reads the way their keyboard layout printed it.
struct Shortcut: Codable, Equatable {
    let keyCode: UInt16
    let modifiers: UInt          // NSEvent.ModifierFlags raw value
    let display: String

    /// Nil for Esc, and for keys without ⌘, ⌥ or ⌃: a bare letter as a global
    /// shortcut would swallow that letter in every app.
    init?(event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
        guard event.keyCode != UInt16(kVK_Escape),
              !flags.intersection([.command, .option, .control]).isEmpty,
              let key = Self.keyName(event)
        else { return nil }
        keyCode = event.keyCode
        modifiers = flags.rawValue
        display = (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "")
            + (flags.contains(.shift) ? "⇧" : "") + (flags.contains(.command) ? "⌘" : "") + key
    }

    var carbonModifiers: UInt32 {
        let flags = NSEvent.ModifierFlags(rawValue: modifiers)
        var carbon: Int = 0
        if flags.contains(.command) { carbon |= cmdKey }
        if flags.contains(.option) { carbon |= optionKey }
        if flags.contains(.control) { carbon |= controlKey }
        if flags.contains(.shift) { carbon |= shiftKey }
        return UInt32(carbon)
    }

    private static let named: [Int: String] = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_DownArrow: "↓", kVK_UpArrow: "↑",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6",
        kVK_F7: "F7", kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12",
    ]

    private static func keyName(_ event: NSEvent) -> String? {
        if let name = named[Int(event.keyCode)] { return name }
        guard let chars = event.charactersIgnoringModifiers, !chars.isEmpty else { return nil }
        return chars.uppercased()
    }
}

/// A system-wide shortcut through Carbon's hot key API: it fires while other
/// apps are frontmost and, unlike an event tap, needs no Accessibility access.
final class HotKey {
    var onPress: () -> Void = {}
    private var ref: EventHotKeyRef?
    private var handler: EventHandlerRef?

    /// Replaces the current shortcut; nil just removes it.
    func set(_ shortcut: Shortcut?) {
        if let ref { UnregisterEventHotKey(ref) }
        ref = nil
        guard let shortcut else { return }
        installHandler()
        RegisterEventHotKey(UInt32(shortcut.keyCode), shortcut.carbonModifiers,
                            EventHotKeyID(signature: 0x5052_5444, id: 1),   // "PRTD"
                            GetApplicationEventTarget(), 0, &ref)
    }

    private func installHandler() {
        guard handler == nil else { return }
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                 eventKind: UInt32(kEventHotKeyPressed))
        // ponytail: the app's one HotKey lives as long as the app, so the
        // unretained pointer never dangles
        InstallEventHandler(GetApplicationEventTarget(), { _, _, context in
            guard let context else { return noErr }
            Unmanaged<HotKey>.fromOpaque(context).takeUnretainedValue().onPress()
            return noErr
        }, 1, &spec, Unmanaged.passUnretained(self).toOpaque(), &handler)
    }
}
