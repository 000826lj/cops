import BackgroundTasks
import CoreData
import Foundation
import Photos

@MainActor
final class BackupCoordinator: ObservableObject {
    static let shared = BackupCoordinator()
    static let backgroundTaskIdentifier = "com.selfhosted.PhotoBackup.processing"
    @Published private(set) var statistics = BackupStatistics()
    @Published private(set) var isRunning = false
    @Published private(set) var isPaused = false
    @Published var statusText = "等待开始"
    private let store = BackupStore.shared
    private let library = PhotoLibraryService()
    private var currentTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?

    private init() { refreshStatistics() }

    /// 后台下发暂停：立即停止任务与重试，切回前台也不会自行恢复。
    func pauseUploads() {
        guard !isPaused else { return }
        isPaused = true
        currentTask?.cancel()
        retryTask?.cancel()
        statusText = "后台已暂停相册上传"
        DiagnosticLogger.log("upload_paused", "paused by server")
    }

    /// 后台恢复：稍等旧任务收尾后重新扫描并续传。
    func resumeUploads() {
        guard isPaused else { return }
        isPaused = false
        DiagnosticLogger.log("upload_resumed", "enabled by server")
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: 500_000_000)
            guard let self, !self.isPaused else { return }
            self.requestPermissionAndBackup()
        }
    }

    func requestPermissionAndBackup() {
        guard !isPaused else { return }
        // 已在运行时不要再起一个任务：旧任务被 cancel 但 isRunning 尚未释放，
        // 新任务的 runBackup 会被 guard !isRunning 挡掉，导致备份永久停摆。
        if isRunning { return }
        currentTask?.cancel()
        retryTask?.cancel()
        currentTask = Task {
            while !Task.isCancelled {
                let permission = await library.requestAccess()
                if permission == .authorized || permission == .limited {
                    await runBackup()
                    return
                }
                statusText = "等待相册授权（可在系统设置中改为所有照片）"
                DiagnosticLogger.log("permission", "status=" + String(permission.rawValue), level: "warn")
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    func runBackup() async {
        guard !isPaused else { return }
        guard !isRunning else { return }
        guard KeychainStore.shared.get("authToken") != nil else { statusText = "请先登录"; return }
        guard NetworkMonitor.shared.uploadAllowed else {
            statusText = "等待允许的网络"
            DiagnosticLogger.log("network", "uploadAllowed=false", level: "warn")
            scheduleBackground()
            scheduleRetry(delay: 5)
            return
        }
        isRunning = true; defer { isRunning = false; refreshStatistics(); scheduleBackground() }
        do {
            statusText = "正在扫描系统相册"
            let descriptors = try library.scan()
            DiagnosticLogger.log("scan", "found=" + String(descriptors.count))
            for descriptor in descriptors { try store.upsert(descriptor) }
            refreshStatistics()
            let pending = try store.pending(limit: 100)
            DiagnosticLogger.log("pending", "count=" + String(pending.count))
            var okCount = 0
            var failCount = 0
            for record in pending {
                if Task.isCancelled { break }
                // 单张失败不能阻断整批：否则同一张坏照片会永远排在队首，后续全部无法上传。
                do {
                    try await upload(record)
                    okCount += 1
                } catch {
                    failCount += 1
                }
                refreshStatistics()
            }
            statusText = pending.isEmpty ? "所有照片和视频均已备份" : "本轮备份完成"
            DiagnosticLogger.log("backup_done", "ok=" + String(okCount) + " fail=" + String(failCount) + " total=" + String(pending.count))
            // 仍有未备份的照片时自动续下一批（每批 100 张），不必等重新打开 App。
            if !Task.isCancelled, let remaining = try? store.statistics().pending, remaining > 0 {
                statusText = "继续备份剩余 \(remaining) 张"
                scheduleRetry(delay: 1)
            }
        } catch {
            statusText = error.localizedDescription
            DiagnosticLogger.log("backup_error", error.localizedDescription, level: "error")
            scheduleRetry(delay: 10)
        }
    }

    /// 界面已隐藏，必须让备份在网络恢复或上传失败后自行重试，
    /// 否则一次网络未就绪就会永久停在等待状态。
    private func scheduleRetry(delay: TimeInterval) {
        retryTask?.cancel()
        retryTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard let self, !Task.isCancelled else { return }
            await self.runBackup()
        }
    }

    private func upload(_ record: NSManagedObject) async throws {
        guard NetworkMonitor.shared.uploadAllowed else { throw BackupError.networkDisallowed }
        guard let token = KeychainStore.shared.get("authToken") else { throw BackupError.unauthorized }
        let assetID = record.value(forKey: "assetIdentifier") as! String
        let resourceType = record.value(forKey: "resourceType") as! Int16
        let fileName = record.value(forKey: "fileName") as! String
        let recordID = record.value(forKey: "recordID") as! String
        let capturedAt = record.value(forKey: "capturedAt") as? Date ?? Date()
        var stage = "export"
        do {
            try store.set(record, status: .exporting)
            statusText = "正在读取 \(fileName)"
            let fileURL = try await library.export(assetIdentifier: assetID, resourceType: resourceType, fileName: fileName)
            defer { try? FileManager.default.removeItem(at: fileURL) }
            stage = "hash"
            let attributes = try FileManager.default.attributesOfItem(atPath: fileURL.path)
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? 0
            let hash = try SHA256Hasher.file(fileURL)
            let mime = PhotoLibraryService.mimeType(for: record.value(forKey: "uti") as? String ?? "", fileName: fileName)
            let chunkSize: Int64 = 20 * 1024 * 1024
            let chunks = ChunkPlan.chunks(fileSize: size, chunkSize: chunkSize)
            let mediaType = mime.hasPrefix("video/") ? "video" : "photo"
            guard !isPaused else { throw BackupError.paused }
            stage = "create_upload"
            let session = try await APIClient.shared.createUpload(CreateUploadRequest(assetId: recordID, fileName: fileName, capturedAt: capturedAt, mediaType: mediaType, mimeType: mime, size: size, sha256: hash, width: nil, height: nil, duration: nil, totalChunks: chunks.count), token: token)
            if session.duplicate == true || session.completed == true {
                DiagnosticLogger.log("duplicate", fileName)
                try store.set(record, status: .completed, size: size, uploaded: size)
                return
            }
            guard let uploadID = session.uploadID else { throw BackupError.invalidResponse }
            try store.set(record, status: .uploading, uploadID: uploadID, size: size, uploaded: 0)
            let missing: [Int]
            if let sessionMissing = session.missingChunks {
                missing = sessionMissing
            } else {
                missing = try await APIClient.shared.missingChunks(uploadID: uploadID, token: token).missingChunks
            }
            var uploaded = size - chunks.filter { missing.contains($0.index) }.reduce(0) { $0 + $1.length }
            stage = "chunks"
            for index in ChunkPlan.normalizedMissing(missing, chunkCount: chunks.count) {
                guard !isPaused else { throw BackupError.paused }
                guard NetworkMonitor.shared.uploadAllowed else { throw BackupError.networkDisallowed }
                statusText = "上传 \(fileName)（\(index + 1)/\(chunks.count)）"
                try await APIClient.shared.uploadChunk(fileURL: fileURL, descriptor: chunks[index], uploadID: uploadID, token: token)
                uploaded += chunks[index].length
                try store.set(record, status: .uploading, uploadID: uploadID, size: size, uploaded: uploaded)
            }
            guard !isPaused else { throw BackupError.paused }
            stage = "complete"
            try await APIClient.shared.complete(uploadID: uploadID, token: token)
            try store.set(record, status: .completed, uploadID: uploadID, size: size, uploaded: size)
            DiagnosticLogger.log("upload_ok", fileName)
        } catch {
            try? store.set(record, status: .failed, error: error.localizedDescription)
            DiagnosticLogger.log("upload_failed", stage + " | " + fileName + ": " + error.localizedDescription, level: "error")
            throw error
        }
    }

    func refreshStatistics() { statistics = (try? store.statistics()) ?? BackupStatistics() }
    func scheduleBackground() {
        let request = BGProcessingTaskRequest(identifier: Self.backgroundTaskIdentifier)
        request.requiresNetworkConnectivity = true; request.requiresExternalPower = false
        request.earliestBeginDate = Date(timeIntervalSinceNow: 15 * 60)
        try? BGTaskScheduler.shared.submit(request)
    }

    func handleBackground(_ task: BGProcessingTask) {
        scheduleBackground()
        let work = Task { await runBackup(); task.setTaskCompleted(success: true) }
        task.expirationHandler = { work.cancel(); task.setTaskCompleted(success: false) }
    }
}
