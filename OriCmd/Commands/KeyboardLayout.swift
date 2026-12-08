import AppKit
import Carbon.HIToolbox

/// Shortcuts are tied to physical keys, as in Total Commander: ⌃D is the same
/// key on the Russian layout (where it types "в") as on the US one, and so is ⌃`
/// (typed as "]" or "ё" there).
nonisolated enum KeyboardLayout {
    /// Use one reference layout even when the current ASCII-capable layout is AZERTY or Dvorak.
    private static let referenceLayout = layoutData(for: "com.apple.keylayout.US")

    private static func layoutData(for id: String) -> Data? {
        let filter = [kTISPropertyInputSourceID as String: id] as CFDictionary
        guard let sources = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource],
              let source = sources.first,
              let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
        return Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
    }

    static func latinCharacter(keyCode: UInt16, shift: Bool) -> String? {
        guard let referenceLayout,
              let text = character(keyCode: keyCode, shift: shift, on: referenceLayout),
              text.unicodeScalars.allSatisfy({ $0.value >= 0x20 && $0.value < 0xF700 && !(0x7F...0x9F).contains($0.value) })
        else { return nil }
        return text
    }

    #if DEBUG
    /// Simulate a layout in the keyboard harness without switching the user's input source.
    static func character(keyCode: UInt16, shift: Bool, onLayout id: String) -> String? {
        layoutData(for: id).flatMap { character(keyCode: keyCode, shift: shift, on: $0) }
    }
    #endif

    private static func character(keyCode: UInt16, shift: Bool, on layoutData: Data) -> String? {
        var deadKeyState: UInt32 = 0
        var characters = [UniChar](repeating: 0, count: 4)
        var length = 0
        let modifierState = shift ? UInt32(shiftKey >> 8) & 0xFF : 0
        let status = layoutData.withUnsafeBytes { bytes in
            UCKeyTranslate(
                bytes.baseAddress!.assumingMemoryBound(to: UCKeyboardLayout.self),
                keyCode, UInt16(kUCKeyActionDown), modifierState, UInt32(LMGetKbdType()),
                OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState, characters.count, &length, &characters
            )
        }
        guard status == noErr, length > 0 else { return nil }
        return String(utf16CodeUnits: characters, count: length)
    }
}

nonisolated extension NSEvent {
    /// Physical key for shortcut matching. Text entry always uses the original event.
    private var referenceCharacter: String? {
        guard type == .keyDown || type == .keyUp, specialKey == nil else { return nil }
        return KeyboardLayout.latinCharacter(keyCode: keyCode, shift: modifierFlags.contains(.shift))
    }

    var shortcutCharacters: String? {
        (referenceCharacter ?? charactersIgnoringModifiers)?.lowercased()
    }

    /// A key equivalent for AppKit's menus and buttons on the reference layout.
    var latinized: NSEvent? {
        let modifiers = modifierFlags.intersection([.command, .control, .option])
        guard type == .keyDown, !modifiers.isEmpty, let latin = referenceCharacter,
              latin != charactersIgnoringModifiers else { return nil }
        let characters = modifiers == .option ? latin : (self.characters.flatMap { text in
            text.unicodeScalars.allSatisfy { $0.value < 0x20 } ? text : nil
        } ?? latin)
        return NSEvent.keyEvent(
            with: type, location: locationInWindow, modifierFlags: modifierFlags,
            timestamp: timestamp, windowNumber: windowNumber, context: nil,
            characters: characters, charactersIgnoringModifiers: latin,
            isARepeat: isARepeat, keyCode: keyCode
        )
    }
}

/// Match menu shortcuts by position before the typed symbol can trigger another command.
nonisolated final class ShortcutMenu: NSMenu {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        super.performKeyEquivalent(with: event.latinized ?? event)
    }
}
