import CoreGraphics
import XCTest
@testable import TailRemote

final class ShortcutCaptureTests: XCTestCase {
    func testCapturesSystemShortcutsButLeavesTypingAndClipboardAlone() {
        let cases: [(name: String, key: Int64, flags: CGEventFlags, captured: Bool)] = [
            ("Cmd+Tab", 48, .maskCommand, true),
            ("Cmd+Space", 49, .maskCommand, true),
            ("Ctrl+Left", 123, [.maskControl, .maskSecondaryFn], true),
            ("Cmd+Shift+4", 21, [.maskCommand, .maskShift], true),
            ("Cmd+Q", 12, .maskCommand, true),
            ("Opt+Space", 49, .maskAlternate, true),
            ("Cmd+Opt+Esc", 53, [.maskCommand, .maskAlternate], false),
            ("a", 0, [], false),
            ("Shift+a", 0, .maskShift, false),
            ("Cmd+C", 8, .maskCommand, false),
            ("Cmd+V", 9, .maskCommand, false),
            ("Ctrl+V", 9, .maskControl, false),
            ("Cmd+Shift+V", 9, [.maskCommand, .maskShift], true),
            ("Ctrl+Alt+Del", 117, [.maskControl, .maskAlternate], false),
        ]
        for c in cases {
            XCTAssertEqual(ShortcutCapture.shouldCapture(keyCode: c.key, flags: c.flags), c.captured, c.name)
        }
    }

    func testBrowserDetection() {
        XCTAssertTrue(ShortcutCapture.isBrowser("com.google.Chrome"))
        XCTAssertTrue(ShortcutCapture.isBrowser("com.google.Chrome.app.abcdef"))
        XCTAssertTrue(ShortcutCapture.isBrowser("com.apple.Safari"))
        XCTAssertFalse(ShortcutCapture.isBrowser("com.apple.Terminal"))
        XCTAssertFalse(ShortcutCapture.isBrowser(nil))
    }

    func testOnlyViewerURLsMayReceiveShortcuts() {
        for url in ["https://mac.tail1234.ts.net:7443/display/1", "http://192.168.1.20:7444/", "http://100.64.0.9:7444/", "http://10.0.0.2:9000/display/x"] {
            XCTAssertTrue(ShortcutCapture.isViewerURL(url), url)
        }
        for url in ["https://evil.com/", "https://evil.com:7443/", "https://mac.ts.net.evil.com:7443/", "https://mac.tail1234.ts.net/",
                    "https://mac.ts.net:7443@evil.com/", "http://192.168.1.20.evil.com/", "http://8.8.8.8:7444/", "http://172.32.0.1/",
                    "file:///tmp/a.html", "", "TailRemote"] {
            XCTAssertFalse(ShortcutCapture.isViewerURL(url), url)
        }
    }
}
