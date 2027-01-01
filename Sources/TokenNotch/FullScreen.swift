import AppKit

/// 判断要不要给前台的全屏应用让开。
///
/// - 应用盖满整块屏幕，连菜单栏那一条也盖住：让开（无边框全屏，或全屏时菜单栏自动隐藏）。
/// - 全屏但菜单栏还在：只给游戏让开。很多人整天全屏用编辑器、终端，那正是要看用量的时候；
///   刘海和两翼只占菜单栏那一条，不挡内容。
///
/// 系统没有现成的接口能问「别的应用是不是全屏」，只能看窗口列表。不需要屏幕录制权限：只用位置、层级和进程号。
enum FullScreen {
    struct Window {
        var pid: pid_t
        var layer: Int
        var alpha: Double
        /// Quartz 坐标：原点在主屏左上角，y 向下
        var bounds: CGRect
    }

    /// 前台应用的窗口从屏幕最上沿到最下沿、整宽地盖满了屏幕。
    ///
    /// 要把几个窗口拼起来看：带刘海的屏幕上，原生全屏的主窗口只到刘海下沿，刘海那一条由同一应用的另一个窗口盖着。
    /// 只是最大化的窗口大小和它一模一样，区别在于最上面那一条属于系统菜单栏，不属于这个应用。
    ///
    /// `topInset`：最上面允许空出多少（菜单栏的高度）。
    static func covers(_ screen: CGRect, by pid: pid_t, windows: [Window], topInset: CGFloat = 0) -> Bool {
        let slack: CGFloat = 1
        let wide = windows
            .filter { $0.pid == pid && $0.layer >= 0 && $0.alpha > 0.01 }
            .map(\.bounds)
            .filter { $0.minX <= screen.minX + slack && $0.maxX >= screen.maxX - slack }
            .sorted { $0.minY < $1.minY }
        var covered = screen.minY + topInset
        for b in wide where b.minY <= covered + slack { covered = max(covered, b.maxY) }
        return covered >= screen.maxY - slack
    }

    /// 当前屏幕上的窗口（负层级的桌面、壁纸在 `covers` 里排除）。约 0.2 毫秒。
    static func onScreenWindows() -> [Window] {
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[CFString: Any]] ?? []
        return list.compactMap { w in
            guard let pid = w[kCGWindowOwnerPID] as? pid_t, let dict = w[kCGWindowBounds] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: dict) else { return nil }
            return Window(pid: pid, layer: w[kCGWindowLayer] as? Int ?? 0,
                          alpha: w[kCGWindowAlpha] as? Double ?? 1, bounds: bounds)
        }
    }

    /// 是不是游戏：应用类别是游戏，或声明支持 Game Mode，或是 Steam 装的。
    static func isGame(info: [String: Any], path: String) -> Bool {
        (info["LSApplicationCategoryType"] as? String ?? "").contains("games")
            || info["LSSupportsGameMode"] as? Bool == true || info["GCSupportsGameMode"] as? Bool == true
            || path.contains("/steamapps/common/")
    }

    /// 上一次判断过的前台应用，免得每秒都去读它的 Info.plist
    @MainActor private static var lastGameCheck: (pid: pid_t, isGame: Bool)?

    @MainActor
    private static func isGame(_ app: NSRunningApplication) -> Bool {
        if let last = lastGameCheck, last.pid == app.processIdentifier { return last.isGame }
        let result = isGame(info: app.bundleURL.flatMap { Bundle(url: $0)?.infoDictionary } ?? [:],
                            path: (app.bundleURL ?? app.executableURL)?.path ?? "")
        lastGameCheck = (app.processIdentifier, result)
        return result
    }

    /// 前台应用是不是需要让开的全屏应用。`screenFrame` 是 AppKit 坐标（原点在主屏左下角）。
    @MainActor
    static func shouldYield(on screenFrame: CGRect, menuBarHeight: CGFloat) -> Bool {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.processIdentifier != getpid(),
              let primary = NSScreen.screens.first?.frame else { return false }
        let quartz = CGRect(x: screenFrame.minX, y: primary.maxY - screenFrame.maxY,
                            width: screenFrame.width, height: screenFrame.height)
        // 菜单栏比刘海略高一点
        return covers(quartz, by: app.processIdentifier, windows: onScreenWindows(),
                      topInset: isGame(app) ? menuBarHeight + 4 : 0)
    }
}
