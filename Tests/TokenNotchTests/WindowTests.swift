import AppKit
import SwiftUI
import XCTest
@testable import TokenNotch

final class FullScreenTests: XCTestCase {
    let screen = CGRect(x: 0, y: 0, width: 1728, height: 1117)

    func w(_ pid: pid_t, _ y: CGFloat, _ h: CGFloat, x: CGFloat = 0, width: CGFloat = 1728,
           layer: Int = 0, alpha: Double = 1) -> FullScreen.Window {
        .init(pid: pid, layer: layer, alpha: alpha, bounds: CGRect(x: x, y: y, width: width, height: h))
    }

    func covers(_ ws: FullScreen.Window...) -> Bool { FullScreen.covers(screen, by: 1, windows: ws) }

    func testFullScreen() {
        XCTAssertTrue(covers(w(1, 0, 1117)), "无边框全屏")
        XCTAssertTrue(covers(w(1, 0, 1117, layer: 25)), "抬到菜单栏之上的游戏窗口")
        XCTAssertTrue(covers(w(1, 33, 1084), w(1, 0, 33)), "原生全屏：刘海那一条是另一个窗口")
    }

    func testOrdinaryWindows() {
        // 实测：最大化的窗口和原生全屏的主窗口一样大，最上面一条是系统菜单栏
        XCTAssertFalse(covers(w(1, 33, 1084), w(1, 33, 32, alpha: 0), w(9, 0, 33, layer: 24)))
        XCTAssertFalse(covers(w(1, 100, 800, x: 100, width: 1200)))
        XCTAssertFalse(covers(w(2, 0, 1117)), "不在前台的应用不算")
        XCTAssertFalse(covers(w(1, 0, 1117, layer: -2_147_483_622)), "桌面和壁纸不算")
        XCTAssertFalse(covers(w(1, 0, 1117, alpha: 0)), "透明窗口不算")
        XCTAssertFalse(covers(w(1, 0, 33), w(1, 400, 717)), "中间有空")
        XCTAssertFalse(covers())
    }

    /// 全屏但菜单栏还在：只有给游戏留出菜单栏的高度时才算盖满。
    func testMenuBarVisible() {
        let windows = [w(1, 33, 1084), w(9, 0, 33, layer: 24)]
        XCTAssertFalse(FullScreen.covers(screen, by: 1, windows: windows))
        XCTAssertTrue(FullScreen.covers(screen, by: 1, windows: windows, topInset: 36))
        XCTAssertFalse(FullScreen.covers(screen, by: 1, windows: [w(1, 100, 800, x: 200, width: 1280)], topInset: 36), "窗口化的游戏不算")
    }

    func testIsGame() {
        XCTAssertTrue(FullScreen.isGame(info: ["LSApplicationCategoryType": "public.app-category.games"], path: "/x"))
        XCTAssertTrue(FullScreen.isGame(info: ["LSApplicationCategoryType": "public.app-category.role-playing-games"], path: "/x"))
        XCTAssertTrue(FullScreen.isGame(info: ["LSSupportsGameMode": true], path: "/x"))
        XCTAssertTrue(FullScreen.isGame(info: [:], path: "/Users/me/Library/Application Support/Steam/steamapps/common/Foo/Foo.app"))
        XCTAssertFalse(FullScreen.isGame(info: ["LSApplicationCategoryType": "public.app-category.developer-tools"], path: "/Applications/A.app"))
    }

    func testOtherDisplay() {
        let left = CGRect(x: -1920, y: 0, width: 1920, height: 1080)
        let full = FullScreen.Window(pid: 1, layer: 0, alpha: 1, bounds: left)
        XCTAssertTrue(FullScreen.covers(left, by: 1, windows: [full]))
        XCTAssertFalse(FullScreen.covers(screen, by: 1, windows: [full]), "在另一块屏幕上全屏，刘海照常显示")
    }
}

@MainActor
final class NotchPanelTests: XCTestCase {
    /// 面板不拿键盘焦点，第一次点击仍然直接生效。窗口放在屏幕外，事件直接送进窗口，不动真实鼠标。
    func testClicksWorkWithoutTakingFocus() throws {
        _ = NSApplication.shared
        var clicks = 0
        let panel = NotchPanel()
        XCTAssertTrue(panel.ignoresMouseEvents, "默认穿透")
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.canBecomeMain)

        panel.contentView = FirstClickHostingView(rootView: Button { clicks += 1 } label: {
            Color.red.frame(width: 100, height: 100)
        }.buttonStyle(.plain))
        panel.setFrame(CGRect(x: -6000, y: -6000, width: 100, height: 100), display: true)
        panel.ignoresMouseEvents = false
        panel.orderFrontRegardless()
        defer { panel.orderOut(nil) }
        RunLoop.main.run(until: Date().addingTimeInterval(0.1))
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            let e = try XCTUnwrap(NSEvent.mouseEvent(with: type, location: CGPoint(x: 50, y: 50), modifierFlags: [],
                                                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                                                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1))
            panel.sendEvent(e)
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssertEqual(clicks, 1)
        XCTAssertFalse(panel.isKeyWindow)
    }
}
