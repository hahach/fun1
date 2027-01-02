/// What sits over the app when it is covered or locked.
///
/// One opaque view for two jobs. As a cover it is what the app switcher
/// photographs instead of someone's transcript, so it has to be fully opaque and
/// has to appear the instant the app stops being frontmost — a blur or a fade
/// would be a picture of a transcript with an effect on it.
///
/// As a lock screen it says why, once, in a sentence. Nobody reads a lock screen
/// twice, and someone who has forgotten they turned this on deserves the reason
/// rather than a padlock.

import SwiftUI

struct LockScreen: View {
    @Environment(AppLock.self) private var lock

    var body: some View {
        ZStack {
            // Opaque, not a material. A material over the app switcher's
            // snapshot is still the snapshot.
            Palette.paper.ignoresSafeArea()

            VStack(spacing: Metrics.gap) {
                Image(systemName: "lock.fill")
                    .font(.system(size: 28, weight: .medium))
                    .foregroundStyle(.tertiary)

                if lock.isLocked {
                    Text("dafeiyu-dsh-client 已锁定")
                        .font(.system(size: 20, weight: .semibold))

                    Text("它可以连接主机并发送命令，所以离开一段时间后会自动锁定。")
                        .font(.system(size: 14))
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: 280)

                    Button {
                        Task { await lock.unlock() }
                    } label: {
                        Text(lock.lastAttemptRefused ? "重试" : "解锁")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 28)
                            .padding(.vertical, 12)
                            .background(Palette.accent, in: Capsule())
                    }
                    .disabled(lock.authenticating)
                    .padding(.top, Metrics.tight)
                }
            }
            .padding(Metrics.gap)
        }
        // The unlock prompt comes up on its own whenever the lock engages —
        // including when a background timeout locks a screen that was already
        // mounted. A refused prompt leaves the button to press; it must not
        // loop the system sheet.
        .task(id: lock.isLocked) {
            guard lock.isLocked, !lock.lastAttemptRefused else { return }
            await lock.unlock()
        }
    }
}
