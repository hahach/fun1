/// The lock cover that sits above every app window.
///
/// The root view's overlay lives inside the main window, so a
/// `fullScreenCover` or a sheet presented above it hides the lock. A separate
/// UIWindow at a higher level covers all of those presentations. `AppLock`
/// posts a notification whenever `isCovered` changes, and this coordinator
/// shows or hides the window synchronously so the cover is opaque before the
/// app switcher snapshots it.

import SwiftUI
import UIKit

@MainActor
final class LockCoverCoordinator {
    static let shared = LockCoverCoordinator()

    private var lock: AppLock?
    private var coverObserver: NSObjectProtocol?
    private var sceneObserver: NSObjectProtocol?
    private var overlayWindow: UIWindow?
    private weak var previousKeyWindow: UIWindow?

    private init() {}

    /// Install from the root view once. Reinstalling with the same lock only
    /// resynchronizes the cover.
    func install(lock: AppLock) {
        if self.lock === lock, coverObserver != nil {
            syncVisibility()
            return
        }
        if let coverObserver {
            NotificationCenter.default.removeObserver(coverObserver)
        }
        if let sceneObserver {
            NotificationCenter.default.removeObserver(sceneObserver)
        }
        coverObserver = nil
        sceneObserver = nil
        hideWindow()
        overlayWindow = nil
        self.lock = lock

        // Delivered synchronously on the main thread (`AppLock` is
        // `@MainActor`) before the scene-phase handler returns, so the cover
        // window is already up when the app switcher takes its picture.
        coverObserver = NotificationCenter.default.addObserver(
            forName: .appLockCoverDidChange,
            object: lock,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncVisibility()
            }
        }
        // A scene can activate after the first install (or after a relaunch);
        // resync so an initially covered lock still gets its window.
        sceneObserver = NotificationCenter.default.addObserver(
            forName: UIScene.didActivateNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.syncVisibility()
            }
        }
        syncVisibility()
    }

    private func syncVisibility() {
        guard let lock else {
            hideWindow()
            return
        }
        if lock.isCovered {
            showWindow(lock: lock)
        } else {
            hideWindow()
        }
    }

    private func showWindow(lock: AppLock) {
        guard let scene = coverScene() else {
            // No window scene: keep the root view's overlay as the fallback
            // instead of failing to cover the app.
            Diagnostics.shared.log(.warn, "认证", "遮罩：没有 windowScene，退回根视图遮罩")
            return
        }
        let window: UIWindow
        if let existing = overlayWindow, existing.windowScene === scene {
            window = existing
        } else {
            hideWindow()
            window = makeWindow(scene: scene, lock: lock)
            overlayWindow = window
        }

        if window.isHidden {
            if let key = scene.keyWindow, key !== window {
                previousKeyWindow = key
            }
            window.alpha = 1
            window.isHidden = false
            window.makeKeyAndVisible()
            Diagnostics.shared.log(.info, "认证", "遮罩：显示窗口遮罩")
        } else if !window.isKeyWindow {
            window.alpha = 1
            window.makeKeyAndVisible()
        }
    }

    private func hideWindow() {
        guard let window = overlayWindow else {
            previousKeyWindow = nil
            return
        }
        if !window.isHidden {
            let scene = window.windowScene
            window.isHidden = true
            if let previous = previousKeyWindow, previous.windowScene != nil {
                previous.makeKeyAndVisible()
            } else if let fallback = scene?.windows.first(where: { $0 !== window && !$0.isHidden }) {
                fallback.makeKeyAndVisible()
            }
            Diagnostics.shared.log(.info, "认证", "遮罩：隐藏窗口并恢复主窗口")
        }
        previousKeyWindow = nil
    }

    private func makeWindow(scene: UIWindowScene, lock: AppLock) -> UIWindow {
        let window = UIWindow(windowScene: scene)
        window.frame = scene.coordinateSpace.bounds
        // Above the main window and the alerts/sheets presented in it.
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 1)
        window.backgroundColor = UIColor(Palette.paper)
        window.isOpaque = true
        window.alpha = 1
        window.isHidden = true

        let root = AnyView(
            LockScreen()
                .environment(lock)
                .tint(Palette.accent)
        )
        let controller = UIHostingController(rootView: root)
        controller.view.backgroundColor = UIColor(Palette.paper)
        controller.view.isOpaque = true
        window.rootViewController = controller
        return window
    }

    private func coverScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }
            ?? scenes.first { $0.activationState == .foregroundInactive }
            ?? scenes.first
    }
}
