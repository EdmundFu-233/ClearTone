import AppKit
import SwiftUI
import XCTest

/// 迷你播放器装在裸 `NSHostingView` 里，那里的 `scenePhase` 恒为 `.background`。
/// 进度观察者若直接拿它当「在后台」，进度条会永远停在 0，且没有任何报错。
@MainActor
final class PlaybackTimeObserverTests: XCTestCase {
    private final class Recorder { var latest: TimeInterval = -1 }
    private final class Scene: ObservableObject {
        @Published var phase: ScenePhase?
        init(_ phase: ScenePhase? = nil) { self.phase = phase }
    }

    private struct Host: View {
        let player: PlayerController
        let recorder: Recorder
        @ObservedObject var scene: Scene

        var body: some View {
            let observer = PlaybackTimeObserver(player: player) { time in
                let _ = recorder.latest = time
                Text("\(time)")
            }
            if let phase = scene.phase { observer.environment(\.scenePhase, phase) } else { observer }
        }
    }

    private func makeWindow(_ view: some View) -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 120, height: 40),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view)
        window.orderFrontRegardless()
        return window
    }

    private func settle(_ window: NSWindow) async throws {
        for _ in 0..<5 {
            window.contentView?.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    func testUpdatesInsideBareHostingView() async throws {
        let player = PlayerController(connectToSystem: false)
        let recorder = Recorder()
        let window = makeWindow(Host(player: player, recorder: recorder, scene: Scene()))
        defer { window.close() }
        try await settle(window)
        player.timePublisher.send(42)
        try await settle(window)
        XCTAssertEqual(recorder.latest, 42)
    }

    func testStopsAfterSceneEntersBackground() async throws {
        let player = PlayerController(connectToSystem: false)
        let recorder = Recorder()
        let scene = Scene(.active)
        let window = makeWindow(Host(player: player, recorder: recorder, scene: scene))
        defer { window.close() }
        try await settle(window)
        player.timePublisher.send(10)
        try await settle(window)
        XCTAssertEqual(recorder.latest, 10)

        scene.phase = .background
        try await settle(window)
        player.timePublisher.send(20)
        try await settle(window)
        XCTAssertEqual(recorder.latest, 10, "退到后台后不应继续重绘")

        scene.phase = .active
        try await settle(window)
        XCTAssertEqual(recorder.latest, player.currentTime, "回到前台要立即补一次同步")
    }
}
