import SwiftUI

/// 首次启动 · 权限引导窗口
struct OnboardingView: View {
    var onFinish: () -> Void

    @State private var micAuthorized = (MicCapture.authorizationStatus() == .authorized)
    @State private var imeEnabled = InputSourceManager.shared.isSuiShengEnabled()
    @State private var axGranted = AutoFocusManager.shared.isAccessibilityGranted()

    var body: some View {
        VStack(spacing: 20) {
            Image(nsImage: NSApp.applicationIconImage)
                .resizable()
                .frame(width: 72, height: 72)
                .padding(.top, 8)

            VStack(spacing: 4) {
                Text("随声")
                    .font(.title)
                    .bold()
                Text("开口即写，回车发送")
                    .font(.subheadline)
                    .foregroundColor(.secondary)
            }

            VStack(spacing: 10) {
                PermissionRowCard(
                    icon: "mic.fill",
                    title: "麦克风",
                    isGranted: micAuthorized,
                    actionTitle: "去授权"
                ) {
                    MicCapture.requestPermission { granted in
                        micAuthorized = granted
                        SessionCoordinator.shared.refreshListeningState()
                    }
                }

                PermissionRowCard(
                    icon: "keyboard",
                    title: "随声输入法",
                    isGranted: imeEnabled,
                    actionTitle: "去启用"
                ) {
                    if !InputSourceManager.shared.enableSuiSheng() {
                        InputSourceManager.shared.openKeyboardSettings()
                    }
                    imeEnabled = InputSourceManager.shared.isSuiShengEnabled()
                }

                PermissionRowCard(
                    icon: "cursorarrow.click.2",
                    title: "辅助功能",
                    subtitle: "自动进入输入框",
                    isGranted: axGranted,
                    actionTitle: "去授权"
                ) {
                    AutoFocusManager.shared.requestAccessibilityPermission()
                    axGranted = AutoFocusManager.shared.isAccessibilityGranted()
                }
            }

            Button {
                AppConfig.shared.onboardingCompleted = true
                SessionCoordinator.shared.refreshListeningState()
                onFinish()
            } label: {
                Text("开始使用")
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)

            Text("仅说话时上传语音")
                .font(.caption)
                .foregroundColor(.secondary)
        }
        .padding(28)
        .frame(width: 450)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            micAuthorized = (MicCapture.authorizationStatus() == .authorized)
            imeEnabled = InputSourceManager.shared.isSuiShengEnabled()
            axGranted = AutoFocusManager.shared.isAccessibilityGranted()
        }
    }
}
