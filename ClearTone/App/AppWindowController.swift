import AppKit
import SwiftUI
import Combine

/// Dock 和菜单栏共用主场景的窗口入口。
@MainActor
enum AppWindowController {
    static let mainWindowID = "main"
    static var openWindow: OpenWindowAction?
    // NSWindow.delegate 是弱引用。主窗口隐藏期间也要保留拦截器。
    private static var closeInterceptor: WindowCloseInterceptor?

    static var mainWindow: NSWindow? {
        NSApp.windows.first { $0.identifier?.rawValue == mainWindowID }
    }

    @discardableResult
    static func openMainWindow() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        if let window = mainWindow {
            if window.isMiniaturized { window.deminiaturize(nil) }
            window.makeKeyAndOrderFront(nil)
            return true
        }
        guard let openWindow else { return false }
        openWindow(id: mainWindowID)
        return true
    }

    static func openMiniPlayer() {
        NSApp.activate(ignoringOtherApps: true)
        MiniPlayerWindowController.shared.show()
    }

    static func installCloseInterceptor(on window: NSWindow) {
        guard window.identifier?.rawValue == mainWindowID,
              !(window.delegate is WindowCloseInterceptor) else { return }
        let interceptor = WindowCloseInterceptor(upstream: window.delegate)
        closeInterceptor = interceptor
        window.delegate = interceptor
    }
}

extension Notification.Name {
    /// 主窗口被「藏起来」或重新显示。
    ///
    /// `orderOut` 不触发 `NSWindow.willCloseNotification`，所以菜单栏图标
    /// 只能靠这个通知重算显隐。
    static let cleartoneWindowVisibilityChanged = Notification.Name("com.cleartone.windowVisibilityChanged")
}

/// 后台播放时隐藏主窗口，保留当前页面和窗口位置。
final class WindowCloseInterceptor: NSObject, NSWindowDelegate {
    /// SwiftUI 自己挂在窗口上的 delegate。其它回调一律转给它 ——
    /// 整个替换掉会让窗口的移动/缩放/工具栏联动失效。
    private weak var upstream: (any NSWindowDelegate)?

    init(upstream: (any NSWindowDelegate)?) {
        self.upstream = upstream
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // 先问上游：SwiftUI 自己都不同意关的话不该硬来
        if upstream?.windowShouldClose?(sender) == false { return false }

        guard SettingsStore.shared.settings.closeBehavior != .quit else { return true }
        sender.orderOut(nil)
        NotificationCenter.default.post(
            name: .cleartoneWindowVisibilityChanged, object: sender
        )
        return false
    }

    // NSWindowDelegate 的其它方法全靠这两个转发给上游：
    // 声明成 @objc 的协议方法不实现就会走到 unrecognized selector。
    override func responds(to aSelector: Selector!) -> Bool {
        if aSelector == #selector(windowShouldClose(_:)) { return true }
        return upstream?.responds(to: aSelector) == true || super.responds(to: aSelector)
    }

    override func forwardingTarget(for aSelector: Selector!) -> Any? {
        aSelector == #selector(windowShouldClose(_:)) ? nil : upstream
    }
}

/// 迷你播放器窗口。自己持有 `NSWindow`，而不是 SwiftUI 的 `Window` 场景。
///
/// 换成自己管有两个原因：
/// 1. 菜单栏要能开迷你播放器（关窗后它和菜单栏图标是仅有的两个入口），
///    而 `Window(id:)` 场景只能靠 `openWindow(id:)`，场景外调不到。
/// 2. 置顶直接设 `NSWindow.level`。原先靠一个 `NSViewRepresentable`
///    在 `DispatchQueue.main.async` 里读 `view.window` —— 那个时机窗口通常
///    还没建好，读到 nil，置顶静默失效，且没有任何报错。
@MainActor
final class MiniPlayerWindowController: NSObject, NSWindowDelegate {
    static let shared = MiniPlayerWindowController()

    /// 迷你播放器的 Autosave 名字：记住上次的位置
    private static let frameAutosaveName = "cleartone-mini-player"

    private(set) var window: NSWindow?
    private var levelSubscription: AnyCancellable?

    private override init() { super.init() }

    var isVisible: Bool { window?.isVisible ?? false }

    func show() {
        if let window {
            window.makeKeyAndOrderFront(nil)
            return
        }

        let hosting = NSHostingView(rootView: makeContent())
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 160),
            styleMask: [.titled, .closable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosting
        window.title = "迷你播放器"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = true
        // 自己持有并复用窗口，必须关掉「关闭时由 AppKit 释放」的默认行为。
        // 否则这个 NSWindow 会同时被 AppKit 和 ARC 双方引用计数，
        // 关闭后再开/退出时可能「released too many times」。
        window.isReleasedWhenClosed = false
        window.delegate = self
        // 上次的位置优先；没有存档才居中
        if !window.setFrameUsingName(Self.frameAutosaveName) {
            window.center()
        }
        window.setFrameAutosaveName(Self.frameAutosaveName)
        applyLevel(to: window)
        self.window = window

        // 置顶是设置项，随时可能被改：订阅而不是只在建窗时读一次
        levelSubscription = SettingsStore.shared.$settings
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.applyLevel() }

        window.makeKeyAndOrderFront(nil)
        resizeToFitContent()
    }

    /// 关闭即释放：原先 `window` 属性永远持有这个窗口（关闭后 `isVisible` 为假，
    /// `show()` 又会把它原样拉回来），被关掉的迷你播放器一直活着 ——
    /// SwiftUI 视图照常收 `PlayerController` 的发布，每次切歌都继续请求封面。
    func windowWillClose(_ notification: Notification) {
        guard let closed = notification.object as? NSWindow, closed === window else { return }
        window = nil
        levelSubscription = nil
    }

    private func makeContent() -> some View {
        // 迷你播放器不依赖导航状态，但 View 需要一个 AppState 实例。
        // 主窗口起来后 `resolved` 就是那一个真正的实例。
        MiniPlayerView()
            .environmentObject(PlayerController.shared)
            .environmentObject(SettingsStore.shared)
            .environmentObject(AppStateLocator.shared.resolved)
    }

    /// 内容是固定宽度的 SwiftUI 视图，窗口跟着它量。
    /// 量不出来（首次显示还没布局）就保留 160 的初值，不做成 0 高的窗口。
    private func resizeToFitContent() {
        guard let hosting = window?.contentView else { return }
        hosting.layoutSubtreeIfNeeded()
        let size = hosting.fittingSize
        guard size.width > 1, size.height > 1 else { return }
        window?.setContentSize(NSSize(width: ceil(size.width), height: ceil(size.height)))
    }

    private func applyLevel() {
        guard let window else { return }
        applyLevel(to: window)
    }

    private func applyLevel(to window: NSWindow) {
        let level: NSWindow.Level = SettingsStore.shared.settings.miniPlayerAlwaysOnTop
            ? .floating
            : .normal
        // 反复写同值会让 AppKit 重新排序窗口列表
        guard window.level != level else { return }
        window.level = level
    }
}
