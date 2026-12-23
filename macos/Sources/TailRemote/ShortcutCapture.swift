import AppKit
import ApplicationServices

/// Sends macOS shortcuts (⌘Tab, ⌘Space, ⌃←, ⌘W…) to the remote desktop while a viewer is focused.
///
/// Browsers cannot do this: Chromium drops every system-reserved shortcut on macOS, even under
/// `navigator.keyboard.lock()`. So we remove ⌘/⌃/⌥ from the key event itself. Neither macOS nor the
/// browser then sees a shortcut, while the page still knows the modifier is down from its own key
/// event and adds it back on the wire (`wireModMask` in web/input.js).
///
/// The event is taken out of the system stream and posted straight to the browser: editing it in
/// place still lets macOS act on some shortcuts (⌘Space).
final class ShortcutCapture: @unchecked Sendable {
    static let shared = ShortcutCapture()

    /// web/app.js puts this in the window title only while the remote screen has keyboard focus.
    static let focusMarker = "TailRemote\u{2060}"
    private static let disabledKey = "ShortcutCaptureDisabled"
    private static let modifiers: CGEventFlags = [.maskCommand, .maskControl, .maskAlternate]

    private let lock = NSLock()
    private var browserPID: pid_t?
    private var tap: CFMachPort?
    private var observer: NSObjectProtocol?
    private var captured = Set<Int64>() // Tap thread only.
    private var lastResult = "no shortcut pressed in a browser yet"

    /// For `tailremote status`. Describes the last decision, never which key was pressed.
    @MainActor var statusText: String {
        if !isEnabled { return "off (menu bar)" }
        if !AXIsProcessTrusted() { return "needs Accessibility permission" }
        let (port, last) = lock.withLock { (tap, lastResult) }
        return port == nil ? "waiting for a browser window" : "ready; last: " + last
    }

    @MainActor var isEnabled: Bool {
        get { !UserDefaults.standard.bool(forKey: Self.disabledKey) }
        set {
            UserDefaults.standard.set(!newValue, forKey: Self.disabledKey)
            refresh()
        }
    }

    @MainActor func start() {
        guard observer == nil else { return }
        observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    /// The tap only runs while a browser is frontmost, so other apps' keystrokes never pass through it.
    @MainActor private func refresh() {
        let app = NSWorkspace.shared.frontmostApplication
        let pid = isEnabled && Self.isBrowser(app?.bundleIdentifier) ? app?.processIdentifier : nil
        lock.withLock { browserPID = pid }
        if pid != nil, tap == nil, AXIsProcessTrusted() { installTap() }
        if let tap { CGEvent.tapEnable(tap: tap, enable: pid != nil) }
    }

    static func isBrowser(_ bundleID: String?) -> Bool {
        guard let bundleID else { return false }
        if bundleID.hasPrefix("com.apple.Safari") || bundleID == "org.mozilla.firefox" { return true }
        // Installed web apps run as "<browser>.app.<id>".
        return AppDelegate.isRecognizedChromiumAppModeBundleID(bundleID.components(separatedBy: ".app.")[0])
    }

    static func shouldCapture(keyCode: Int64, flags: CGEventFlags) -> Bool {
        guard !flags.isDisjoint(with: modifiers) else { return false }
        let command = flags.contains(.maskCommand)
        let option = flags.contains(.maskAlternate)
        switch keyCode {
        case 53: // Esc: ⌥⌘Esc (Force Quit) stays local as the way out.
            return !(command && option)
        case 7, 8, 9: // X, C, V: the page needs the real event for clipboard sync.
            let clipboard = (command && !flags.contains(.maskShift)) || flags.contains(.maskControl)
            return option || !clipboard
        case 117, 119: // Forward Delete, End: the page turns Ctrl+Alt+these into Windows SAS.
            return !option
        default:
            return true
        }
    }

    @MainActor private func installTap() {
        let mask = (1 << CGEventType.keyDown.rawValue) | (1 << CGEventType.keyUp.rawValue)
        guard let port = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: CGEventMask(mask),
            callback: { _, type, event, refcon in
                let redirected = Unmanaged<ShortcutCapture>.fromOpaque(refcon!).takeUnretainedValue().handle(type, event)
                return redirected ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ), let source = CFMachPortCreateRunLoopSource(nil, port, 0) else {
            NSLog("TailRemote: could not create the shortcut event tap")
            return
        }
        lock.withLock { tap = port }
        // Own thread: a busy main thread must never delay the user's typing.
        nonisolated(unsafe) let runLoopSource = source
        let thread = Thread {
            CFRunLoopAddSource(CFRunLoopGetCurrent(), runLoopSource, .commonModes)
            CFRunLoopRun()
        }
        thread.name = "TailRemote shortcuts"
        thread.qualityOfService = .userInteractive
        thread.start()
    }

    /// Returns true when the event went to the viewer and must not reach macOS.
    private func handle(_ type: CGEventType, _ event: CGEvent) -> Bool {
        let (pid, port) = lock.withLock { (browserPID, tap) }
        let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
        switch type {
        case .tapDisabledByTimeout:
            if pid != nil, let port { CGEvent.tapEnable(tap: port, enable: true) }
            return false
        case .keyDown:
            let repeating = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
            if !(repeating && captured.contains(keyCode)) {
                captured.remove(keyCode)
                guard let pid, Self.shouldCapture(keyCode: keyCode, flags: event.flags) else { return false }
                let problem = Self.focusProblem(pid)
                lock.withLock { lastResult = problem ?? "sent to remote" }
                guard problem == nil else { return false }
                captured.insert(keyCode)
            }
            // macOS does not deliver redirected events that carry the repeat flag.
            event.setIntegerValueField(.keyboardEventAutorepeat, value: 0)
        case .keyUp:
            // AppKit withholds key-up while ⌘ is down; without the flag the page gets it.
            guard captured.remove(keyCode) != nil else { return false }
        default:
            return false
        }
        guard let pid else { return false }
        event.flags.subtract(Self.modifiers)
        event.postToPid(pid)
        return true
    }

    /// Nil when the remote screen has the keyboard, otherwise why not.
    private static func focusProblem(_ pid: pid_t) -> String? {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.1)
        var window: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &window) == .success,
              let window else { return "kept local, browser window not readable" }
        let element = window as! AXUIElement
        AXUIElementSetMessagingTimeout(element, 0.1)
        // Any page can choose its title, so the URL (set by the browser) decides who may get shortcuts.
        guard let url = string(element, kAXDocumentAttribute), !url.isEmpty else { return "kept local, window URL not readable" }
        guard isViewerURL(url) else { return "kept local, not a TailRemote address" }
        guard string(element, kAXTitleAttribute)?.contains(focusMarker) == true else { return "kept local, remote screen not focused" }
        return nil
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    /// Tailscale viewer (https://<device>.ts.net:7443; Funnel cannot publish that port) or a
    /// Direct Network viewer (http on a private IPv4 address). No public website matches.
    static func isViewerURL(_ raw: String) -> Bool {
        guard let url = URLComponents(string: raw), url.user == nil, let host = url.host?.lowercased() else { return false }
        if url.scheme == "https" { return url.port == TSAccess.remotePort && host.hasSuffix(".ts.net") }
        guard url.scheme == "http" else { return false }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false).map { UInt8($0) }
        guard parts.count == 4, let a = parts[0], let b = parts[1], parts[2] != nil, parts[3] != nil else { return false }
        switch a {
        case 10: return true
        case 100: return (64...127).contains(b)
        case 169: return b == 254
        case 172: return (16...31).contains(b)
        case 192: return b == 168
        default: return false
        }
    }
}
