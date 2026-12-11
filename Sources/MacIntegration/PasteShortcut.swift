import Carbon
import CoreGraphics

enum PasteShortcut {
    static func currentKeyCode() -> CGKeyCode? {
        let keyboardType = UInt32(LMGetKbdType())
        if let source = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
           let key = keyCode(in: source, keyboardType: keyboardType) {
            return key
        }

        // Input methods can use the last ASCII layout to handle Command shortcuts.
        // Standalone layouts keep their own Command mapping.
        guard
            let inputMethod = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
            let property = TISGetInputSourceProperty(inputMethod, kTISPropertyInputSourceType),
            let asciiLayout = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
        else { return nil }
        let type = Unmanaged<CFString>.fromOpaque(property).takeUnretainedValue()
        guard type == kTISTypeKeyboardInputMode || type == kTISTypeKeyboardInputMethodWithoutModes
            || type == kTISTypeKeyboardInputMethodModeEnabled else { return nil }
        return keyCode(in: asciiLayout, keyboardType: keyboardType)
    }

    private static func keyCode(in source: TISInputSource, keyboardType: UInt32) -> CGKeyCode? {
        guard
            let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData)
        else { return nil }
        return withExtendedLifetime(source) {
            let data = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue()
            return keyCode(in: data, keyboardType: keyboardType)
        }
    }

    static func keyCode(in data: CFData, keyboardType: UInt32) -> CGKeyCode? {
        guard
            CFDataGetLength(data) >= MemoryLayout<UCKeyboardLayout>.size,
            let bytes = CFDataGetBytePtr(data)
        else { return nil }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)

        // Match the character with Command held. For instance, Dvorak-QWERTY
        // Command can have a different shortcut position from ordinary Dvorak.
        for keyCode in CGKeyCode(0)...CGKeyCode(127) {
            var deadKeyState: UInt32 = 0
            var outputLength = 0
            var character: UniChar = 0
            let status = UCKeyTranslate(
                layout, keyCode, UInt16(kUCKeyActionDown), UInt32(cmdKey >> 8), keyboardType,
                OptionBits(kUCKeyTranslateNoDeadKeysMask), &deadKeyState, 1, &outputLength, &character
            )
            if status == noErr, outputLength == 1, character == 0x76 || character == 0x56 {
                return keyCode
            }
        }
        return nil
    }
}
