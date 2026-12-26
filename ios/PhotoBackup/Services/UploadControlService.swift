import Foundation

/// 同步后台下发的设备上传开关。后台暂停时立刻停止相册上传，恢复后自动续传。
@MainActor
final class UploadControlService {
    static let shared = UploadControlService()

    private var task: Task<Void, Never>?
    private var lastEnabled: Bool?

    private init() {}

    func start() {
        guard task == nil else { return }
        task = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.refresh()
                try? await Task.sleep(nanoseconds: 3_000_000_000)
            }
        }
    }

    private func refresh() async {
        guard let token = KeychainStore.shared.get("authToken") else { return }
        do {
            let config = try await APIClient.shared.deviceConfig(token: token)
            guard lastEnabled != config.uploadEnabled else { return }
            lastEnabled = config.uploadEnabled
            if config.uploadEnabled {
                BackupCoordinator.shared.resumeUploads()
            } else {
                BackupCoordinator.shared.pauseUploads()
            }
        } catch {
            // 网络暂不可用时保持当前状态，下一轮继续检查。
        }
    }
}
