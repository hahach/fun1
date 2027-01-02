/// First run, and the only screen most people will ever read.
///
/// Two ways in: a dsh host over SSH, or a myAILab service with an address and
/// password. Everything here exists to make that feel like one thing rather
/// than a setup procedure — no accounts, no relay, no helper to install on the
/// other end.

import SwiftUI

struct OnboardingView: View {
    /// 两个入口各走一条导航栈：dsh 主机（SSH）与 myAILab 服务。
    @State private var route: ConnectionRoute?

    /// 入口路由。用同一个 item 驱动，两个入口不会互相抢。
    private enum ConnectionRoute: String, Hashable {
        case ssh
        case myAILab
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                Spacer()
                VStack(spacing: Metrics.gap) {
                    Image(systemName: "laptopcomputer.and.iphone")
                        .font(.system(size: 46, weight: .thin))
                        .foregroundStyle(Palette.accent)
                    Text(ClientIdentity.name)
                        .font(.system(size: 26, weight: .bold, design: .rounded))
                        .minimumScaleFactor(0.7)
                        .lineLimit(1)
                        .padding(.horizontal, Metrics.gutter)
                    Text("Your coding agent, in your pocket.")
                        .font(.system(size: 17))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .leading, spacing: Metrics.gap) {
                    Promise(icon: "lock.shield", text: "SSH to your dsh host is encrypted end to end. myAILab uses its service address and login password.")
                    Promise(icon: "person.crop.circle.badge.xmark", text: "No account. Nothing to sign up for.")
                    Promise(icon: "network", text: "Straight to your dsh host or myAILab service. No relay, no helper to install.")
                }
                .padding(.horizontal, Metrics.gutter * 1.5)
                Spacer()
                VStack(spacing: Metrics.tight) {
                    Button("连接 dsh 主机（SSH）") { route = .ssh }
                        .buttonStyle(PrimaryButtonStyle())
                    Button("连接 myAILab 服务") { route = .myAILab }
                        .buttonStyle(SecondaryButtonStyle())
                    Text("Takes about a minute.")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                    Text(ClientIdentity.buildStamp)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, Metrics.gutter)
                .padding(.bottom, Metrics.gutter)
            }
            .toolbar(.hidden, for: .navigationBar)
            .navigationTitle("连接")
            .navigationDestination(item: $route) { route in
                switch route {
                case .ssh:
                    SSHConnectView()
                case .myAILab:
                    MyAILabConnectView()
                }
            }
        }
    }
}

private struct Promise: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(alignment: .top, spacing: Metrics.gap) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundStyle(Palette.accent)
                .frame(width: 24)
            Text(text)
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
