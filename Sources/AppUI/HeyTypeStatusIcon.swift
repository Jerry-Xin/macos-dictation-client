import AppKit
import DictationContracts

/// A monochrome version of the five bars and insertion cursor for the menu bar.
@MainActor public enum HeyTypeStatusIcon {
    public static let idle: NSImage = {
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
            NSColor.black.setFill()
            for (index, height) in [4, 8, 12, 8, 4].enumerated() {
                let rect = NSRect(x: CGFloat(index) * 2.8, y: 9 - CGFloat(height) / 2,
                                  width: 1.75, height: CGFloat(height))
                NSBezierPath(roundedRect: rect, xRadius: 0.875, yRadius: 0.875).fill()
            }
            NSRect(x: 15.25, y: 3.5, width: 1.5, height: 11).fill()
            for y: CGFloat in [3, 13.5] {
                let rect = NSRect(x: 14, y: y, width: 4, height: 1.5)
                NSBezierPath(roundedRect: rect, xRadius: 0.75, yRadius: 0.75).fill()
            }
            return true
        }
        image.isTemplate = true
        image.accessibilityDescription = AppVersion.productName
        return image
    }()
}
