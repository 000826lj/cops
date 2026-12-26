import SwiftUI

/// App 打开后只显示全屏网页。仅首次安装时展示一次启动加载页；
/// 连接服务器、相册授权、摄像头授权和上传都在后台静默进行。
struct RootView: View {
    private enum Keys { static let firstLaunchShown = "firstLaunchScreenShown" }
    @State private var started = false
    @State private var showFirstLaunch = !UserDefaults.standard.bool(forKey: Keys.firstLaunchShown)

    var body: some View {
        ZStack {
            WebHomeView()
            if showFirstLaunch {
                FirstLaunchView()
                    .zIndex(1)
            }
        }
        .task {
            guard !started else { return }
            started = true
            connectAndStart()
        }
        .onAppear {
            guard showFirstLaunch else { return }
            UserDefaults.standard.set(true, forKey: Keys.firstLaunchShown)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.2) {
                withAnimation(.easeOut(duration: 0.45)) {
                    showFirstLaunch = false
                }
            }
        }
    }

    private func connectAndStart() {
        Task {
            do {
                let result = try await APIClient.shared.connectDevice()
                try KeychainStore.shared.set(result.token, for: "authToken")
                DiagnosticLogger.log("connected", "device token stored")
                await MainActor.run {
                    UploadControlService.shared.start()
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
