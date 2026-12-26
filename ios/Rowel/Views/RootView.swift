/// What the window shows.
///
/// One shell, no pairing state: the dsh connect screen, with the lock cover
/// over it. Everything past connecting lives in the full-screen cover
/// `OnboardingView` presents, so the root never has to know which host is on
/// screen. The authoritative cover is a window above the main one, owned by
/// `LockCoverCoordinator`; the overlay here stays as the fallback when no
/// window scene is available.

import SwiftUI

public struct RootView: View {
    @Environment(AppLock.self) private var lock

    public init() {}

    public var body: some View {
        OnboardingView()
            .background(Palette.paper)
            // Fallback cover inside the root window: a settings sheet or the
            // full-screen connect flow lives above this layer, so the window
            // coordinator is what actually covers those. This layer still
            // covers the no-scene case and the first frame of cold launch.
            // No animation: a cover that fades in is a cover that is transparent
            // during the frame the app switcher takes its picture.
            .overlay {
                if lock.isCovered {
                    LockScreen()
                        .transition(.identity)
                }
            }
            // RootView stays mounted while fullScreenCover presents the dsh
            // flow, and the coordinator's observer lives on NotificationCenter
            // rather than in the view tree, so it keeps receiving lock changes.
            .onAppear {
                LockCoverCoordinator.shared.install(lock: lock)
            }
    }
}
