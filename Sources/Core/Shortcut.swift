import AppKit
import Carbon.HIToolbox
import SwiftUI

/// Un raccourci clavier choisi par l'utilisateur.
struct Shortcut: Codable, Equatable {
    var key: String        // caractère de la touche, en minuscule : « d »
    var code: UInt16       // touche physique (pour le raccourci partout sur le Mac)
    var modifiers: UInt    // NSEvent.ModifierFlags

    static let standard = Shortcut(key: "e", code: UInt16(kVK_ANSI_E), modifiers: NSEvent.ModifierFlags([.option, .shift]).rawValue)

    /// nil si la touche ne peut pas servir seule (il faut ⌘, ⌃ ou ⌥, sinon elle gênerait la saisie).
    init?(_ event: NSEvent) {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard !flags.isDisjoint(with: [.command, .control, .option]),
              let key = event.charactersIgnoringModifiers?.lowercased(), key.count == 1, key.first!.isLetter || key.first!.isNumber else { return nil }
        self.init(key: key, code: event.keyCode, modifiers: flags.rawValue)
    }
    init(key: String, code: UInt16, modifiers: UInt) { self.key = key; self.code = code; self.modifiers = modifiers }

    private var flags: NSEvent.ModifierFlags { NSEvent.ModifierFlags(rawValue: modifiers) }
    /// « ⌃⌥⇧⌘D »
    var label: String {
        (flags.contains(.control) ? "⌃" : "") + (flags.contains(.option) ? "⌥" : "") + (flags.contains(.shift) ? "⇧" : "")
            + (flags.contains(.command) ? "⌘" : "") + key.uppercased()
    }
    var menu: KeyboardShortcut {
        var keys: SwiftUI.EventModifiers = []
        if flags.contains(.command) { keys.insert(.command) }
        if flags.contains(.control) { keys.insert(.control) }
        if flags.contains(.option) { keys.insert(.option) }
        if flags.contains(.shift) { keys.insert(.shift) }
        return KeyboardShortcut(KeyEquivalent(key.first ?? "d"), modifiers: keys)
    }
    fileprivate var carbonModifiers: UInt32 {
        UInt32((flags.contains(.command) ? cmdKey : 0) | (flags.contains(.control) ? controlKey : 0)
               | (flags.contains(.option) ? optionKey : 0) | (flags.contains(.shift) ? shiftKey : 0))
    }
}

/// Raccourci valable dans toutes les apps. (Carbon : le seul moyen qui ne demande pas l'autorisation « Accessibilité ».)
@MainActor
final class GlobalShortcut {
    private static var action: (() -> Void)?
    private static var handlerInstalled = false
    private var current: Shortcut?
    private var reference: EventHotKeyRef?

    /// nil : plus de raccourci global.
    func set(_ shortcut: Shortcut?, action: @escaping () -> Void) {
        Self.action = action
        guard shortcut != current else { return }
        if let reference { UnregisterEventHotKey(reference); self.reference = nil }
        current = shortcut
        guard let shortcut else { return }
        if !Self.handlerInstalled {
            Self.handlerInstalled = true
            var event = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), { _, _, _ in
                Task { @MainActor in GlobalShortcut.action?() }
                return noErr
            }, 1, &event, nil, nil)
        }
        RegisterEventHotKey(UInt32(shortcut.code), shortcut.carbonModifiers, EventHotKeyID(signature: OSType(0x50444655), id: 1),
                            GetApplicationEventTarget(), 0, &reference)
    }
}
