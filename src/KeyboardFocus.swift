import ApplicationServices
import Foundation

enum KeyboardFocus {
    private static let textRoles: Set<String> = [
        kAXTextFieldRole as String,
        kAXTextAreaRole as String,
        "AXComboBox",
        "AXSearchField"
    ]

    /// 只有焦点落在 `displayBounds` 这块屏上时才返回 true。传 nil 表示不限制屏幕。
    static func isTextInputFocused(in displayBounds: CGRect? = nil) -> Bool {
        guard AXIsProcessTrusted() else { return false }
        let system = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
              let element = focused,
              CFGetTypeID(element) == AXUIElementGetTypeID() else { return false }
        let axElement = unsafeBitCast(element, to: AXUIElement.self)
        guard isTextInput(axElement) else { return false }
        guard let displayBounds else { return true }

        // 输入框拿不到位置时退回它所在窗口的位置。两者都拿不到就保持原来的行为。
        let center = frameCenter(of: axElement) ?? focusedWindowCenter(system)
        guard let center else { return true }
        return displayBounds.contains(center)
    }

    private static func isTextInput(_ element: AXUIElement) -> Bool {
        var role: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role) == .success,
              let roleText = role as? String else { return false }
        if textRoles.contains(roleText) { return true }

        var subrole: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subrole) == .success,
           let subroleText = subrole as? String,
           subroleText == "AXSearchField" {
            return true
        }
        return false
    }

    private static func frameCenter(of element: AXUIElement) -> CGPoint? {
        guard let frame = frame(of: element), frame.width > 0, frame.height > 0 else { return nil }
        return CGPoint(x: frame.midX, y: frame.midY)
    }

    private static func focusedWindowCenter(_ system: AXUIElement) -> CGPoint? {
        var window: CFTypeRef?
        if AXUIElementCopyAttributeValue(system, kAXFocusedWindowAttribute as CFString, &window) == .success,
           let window,
           CFGetTypeID(window) == AXUIElementGetTypeID(),
           let center = frameCenter(of: unsafeBitCast(window, to: AXUIElement.self)) {
            return center
        }
        var app: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedApplicationAttribute as CFString, &app) == .success,
              let app,
              CFGetTypeID(app) == AXUIElementGetTypeID() else { return nil }
        var appWindow: CFTypeRef?
        guard AXUIElementCopyAttributeValue(unsafeBitCast(app, to: AXUIElement.self),
                                            kAXFocusedWindowAttribute as CFString,
                                            &appWindow) == .success,
              let appWindow,
              CFGetTypeID(appWindow) == AXUIElementGetTypeID() else { return nil }
        return frameCenter(of: unsafeBitCast(appWindow, to: AXUIElement.self))
    }

    /// AX 的屏幕坐标与 CGDisplayBounds 同一套：主屏左上角为原点，y 向下。
    private static func frame(of element: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionRef, let sizeRef,
              CFGetTypeID(positionRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(unsafeBitCast(positionRef, to: AXValue.self), .cgPoint, &origin),
              AXValueGetValue(unsafeBitCast(sizeRef, to: AXValue.self), .cgSize, &size) else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
