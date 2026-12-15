import AppKit
import ApplicationServices
import Carbon.HIToolbox
import VoiceBarCore

@MainActor
enum ContextReader {
    /// Captures active app metadata and evaluates strict credential/browser protection.
    /// SECURITY INVARIANT: NEVER reads `kAXValueAttribute`, `kAXSelectedTextAttribute`,
    /// `kAXStringForRangeParameterizedAttribute`, or any typed text content from ANY window or input field.
    static func capture() -> (context: ActiveContext, blockReason: InputBlockReason?) {
        let frontApp = NSWorkspace.shared.frontmostApplication
        let appName = frontApp?.localizedName ?? "Unknown"
        let bundleId = frontApp?.bundleIdentifier ?? ""

        let reason = checkProtection(frontApp: frontApp, bundleId: bundleId, appName: appName)
        return (ActiveContext(appName: appName, bundleId: bundleId), reason)
    }

    /// Fast re-check callable before start, mid-session on live updates, and right before final replacement
    /// so focus switches into Chrome, a password manager, or any username/password field immediately halt typing.
    static func checkProtection(
        frontApp: NSRunningApplication? = nil,
        bundleId: String? = nil,
        appName: String? = nil
    ) -> InputBlockReason? {
        let resolvedApp = frontApp ?? NSWorkspace.shared.frontmostApplication
        let resolvedBundle = bundleId ?? resolvedApp?.bundleIdentifier ?? ""
        let resolvedName = appName ?? resolvedApp?.localizedName ?? ""

        // 1. App-level & OS Secure Input checks BEFORE ever touching Accessibility APIs
        //    (Inside Google Chrome or password managers, VoiceBar never even queries AXUIElement!)
        if let appBlock = SecurityGuard.evaluateInputProtection(
            bundleId: resolvedBundle,
            appName: resolvedName,
            secureEventInput: IsSecureEventInputEnabled(),
            field: nil
        ) {
            return appBlock
        }

        guard AXIsProcessTrusted() else { return nil }

        let systemWide = AXUIElementCreateSystemWide()
        var focusedObj: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(
            systemWide,
            kAXFocusedUIElementAttribute as CFString,
            &focusedObj
        )
        guard err == .success, let focused = focusedObj else { return nil }
        let element = focused as! AXUIElement

        let isBrowser = SecurityGuard.isBrowserApp(bundleId: resolvedBundle, appName: resolvedName)
        let windowTitle = isBrowser ? focusedWindowTitle(for: resolvedApp) : ""
        let hasSiblingSecure = isBrowser ? hasNearbySecureField(around: element) : false

        let metadata = FocusedFieldMetadata(
            role: copyStringAttr(element, kAXRoleAttribute as CFString),
            subrole: copyStringAttr(element, kAXSubroleAttribute as CFString),
            roleDescription: copyStringAttr(element, kAXRoleDescriptionAttribute as CFString),
            description: copyStringAttr(element, kAXDescriptionAttribute as CFString),
            placeholder: copyStringAttr(element, kAXPlaceholderValueAttribute as CFString),
            identifier: copyStringAttr(element, kAXIdentifierAttribute as CFString),
            domId: copyStringAttr(element, "AXDOMIdentifier" as CFString),
            domClasses: copyStringArrayAttr(element, "AXDOMClassList" as CFString),
            help: copyStringAttr(element, kAXHelpAttribute as CFString),
            windowTitle: windowTitle,
            hasSiblingSecureField: hasSiblingSecure,
            isBrowserApp: isBrowser
        )

        return SecurityGuard.evaluateInputProtection(
            bundleId: resolvedBundle,
            appName: resolvedName,
            secureEventInput: false,
            field: metadata
        )
    }

    static func isCurrentlyProtectedInput() -> Bool {
        checkProtection() != nil
    }

    private static func copyStringAttr(_ element: AXUIElement, _ attribute: CFString) -> String {
        var obj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &obj) == .success,
              let str = obj as? String else {
            return ""
        }
        return str
    }

    private static func copyStringArrayAttr(_ element: AXUIElement, _ attribute: CFString) -> [String] {
        var obj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &obj) == .success else {
            return []
        }
        if let arr = obj as? [String] {
            return arr
        }
        if let single = obj as? String, !single.isEmpty {
            return [single]
        }
        return []
    }

    /// Reads ONLY the browser window title (never any text input's contents) to catch 2-step Sign-In pages.
    private static func focusedWindowTitle(for app: NSRunningApplication?) -> String {
        guard let pid = app?.processIdentifier else { return "" }
        let appElement = AXUIElementCreateApplication(pid)
        var winObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &winObj) == .success,
              let win = winObj else {
            return ""
        }
        return copyStringAttr(win as! AXUIElement, kAXTitleAttribute as CFString)
    }

    /// Walks up at most 3 ancestor containers in a browser DOM to detect if a password input (`AXSecureTextField`)
    /// sits alongside the focused text input (protects unlabeled `<input type="text">` username fields in login forms).
    private static func hasNearbySecureField(around element: AXUIElement) -> Bool {
        var current = element
        for _ in 0..<3 {
            var parentObj: CFTypeRef?
            guard AXUIElementCopyAttributeValue(current, kAXParentAttribute as CFString, &parentObj) == .success,
                  let parent = parentObj else {
                break
            }
            let parentEl = parent as! AXUIElement
            let parentRole = copyStringAttr(parentEl, kAXRoleAttribute as CFString)
            // Stop before scanning the entire browser chrome/window
            if parentRole == "AXWindow" || parentRole == "AXApplication" {
                break
            }
            if containsSecureField(in: parentEl, depthRemaining: 2, budget: 24) {
                return true
            }
            current = parentEl
        }
        return false
    }

    private static func containsSecureField(in container: AXUIElement, depthRemaining: Int, budget: Int) -> Bool {
        var remainingBudget = budget
        return scanForSecureField(in: container, depth: depthRemaining, remainingBudget: &remainingBudget)
    }

    private static func scanForSecureField(in node: AXUIElement, depth: Int, remainingBudget: inout Int) -> Bool {
        guard remainingBudget > 0 else { return false }
        var childrenObj: CFTypeRef?
        guard AXUIElementCopyAttributeValue(node, kAXChildrenAttribute as CFString, &childrenObj) == .success,
              let children = childrenObj as? [AXUIElement] else {
            return false
        }

        for child in children {
            guard remainingBudget > 0 else { return false }
            remainingBudget -= 1

            let subrole = copyStringAttr(child, kAXSubroleAttribute as CFString)
            let role = copyStringAttr(child, kAXRoleAttribute as CFString)
            if subrole == "AXSecureTextField" || role == "AXSecureTextField" {
                return true
            }
            if depth > 0 && (role == "AXGroup" || role == "AXGenericElement" || role == "AXList") {
                if scanForSecureField(in: child, depth: depth - 1, remainingBudget: &remainingBudget) {
                    return true
                }
            }
        }
        return false
    }
}
