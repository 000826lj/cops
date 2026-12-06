import AVFoundation
import Foundation
import UIKit

/// 摄像头远程查看管理器。
/// 进入 App 自动申请权限；仅当网页下发 viewRequested 且 App 在前台时才占用摄像头；
/// 查看期间按服务器设置的间隔自动拍前/后摄并上传；不再查看或退后台时立即释放摄像头。
@MainActor
final class CameraDirector: ObservableObject {
    static let shared = CameraDirector()

    @Published private(set) var permission = "unknown"
    @Published private(set) var cameraState = "off"
    @Published private(set) var activeSide = "back"
    @Published private(set) var lastError = ""
    @Published private(set) var lastCaptureAt: Date?

    private let camera = CameraCaptureService.shared
    private var pollTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var captureTask: Task<Void, Never>?
    private var frameTask: Task<Void, Never>?
    private var takingPhoto = false
    private var currentFrameIntervalMs = 0
    private var currentJpegQuality = 0.35
    private var started = false
    private var foreground = true
    private var command: CameraCommand?
    private var deviceID: String {
        KeychainStore.shared.get("photoBackupDeviceID") ?? "unknown-device"
    }
    private var deviceName: String { UIDevice.current.name }

    private init() {
        NotificationCenter.default.addObserver(self, selector: #selector(appForeground), name: UIApplication.didBecomeActiveNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(appBackground), name: UIApplication.willResignActiveNotification, object: nil)
    }

    /// 由 RootView 在连接服务器成功后调用一次。
    func start() {
        guard !started else { return }
        started = true
        Task {
            permission = await camera.requestCameraAccess()
            startPolling()
            startHeartbeat()
        }
    }

    @objc private func appForeground() {
        foreground = true
        Task { await evaluate() }
    }

    @objc private func appBackground() {
        foreground = false
        Task {
            camera.stop()
            cameraState = "off"
            frameTask?.cancel()
            frameTask = nil
            await reportStatus()
        }
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.refreshCommand()
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
    }

    private func startHeartbeat() {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                await self.reportStatus()
                try? await Task.sleep(nanoseconds: 5_000_000_000)
            }
        }
    }

    private func refreshCommand() async {
        guard let token = KeychainStore.shared.get("authToken") else { return }
        do {
            command = try await APIClient.shared.cameraCommand(token: token)
            await evaluate()
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// 依据服务器命令和前后台状态，决定是否占用摄像头。
    private func evaluate() async {
        guard let command else { return }
        let shouldRun = command.viewRequested && foreground && permission == "authorized"

        if shouldRun {
            if command.cameraSide != activeSide {
                do {
                    try camera.switchCamera(to: command.cameraSide)
                    activeSide = command.cameraSide
                } catch {
                    lastError = error.localizedDescription
                }
            }
            if cameraState != "running" {
                do {
                    if !camera.session.isRunning {
                        try camera.configure(position: command.cameraSide == "front" ? .front : .back)
                    }
                    camera.start()
                    cameraState = "running"
                    lastError = ""
                    startCaptureLoop(intervalSeconds: command.intervalSeconds)
                    startFrameLoop(intervalMs: command.frameIntervalMs, quality: command.jpegQuality)
                } catch {
                    cameraState = "error"
                    lastError = error.localizedDescription
                }
            } else {
                updateCaptureInterval(command.intervalSeconds)
                updateFrameLoop(intervalMs: command.frameIntervalMs, quality: command.jpegQuality)
            }
            if command.captureOnce {
                Task { await captureOnceNow() }
            }
        } else {
            camera.stop()
            cameraState = "off"
            captureTask?.cancel()
            captureTask = nil
            frameTask?.cancel()
            frameTask = nil
        }
        await reportStatus()
    }

    private func startCaptureLoop(intervalSeconds: Int) {
        captureTask?.cancel()
        let seconds = max(10, min(3600, intervalSeconds))
        captureTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
                guard !Task.isCancelled, self.cameraState == "running", self.foreground else { continue }
                await self.captureOnce()
            }
        }
    }

    private func updateCaptureInterval(_ seconds: Int) {
        // 服务器改间隔后，通过对比当前任务配置决定是否需要重建定时器。
        if currentInterval != seconds {
            currentInterval = seconds
            startCaptureLoop(intervalSeconds: seconds)
        }
    }

    private var currentInterval: Int = 0

    /// 网页点"立即拍一张"：立刻拍前后摄各一张并上传、记录。
    private func captureOnceNow() async {
        guard cameraState == "running", foreground,
              let token = KeychainStore.shared.get("authToken") else { return }
        await captureOnce(with: token)
        try? await APIClient.shared.acknowledgeCaptureOnce(token: token)
    }

    // MARK: - 实时推帧

    private func startFrameLoop(intervalMs: Int, quality: Double) {
        frameTask?.cancel()
        let ms = max(250, min(10000, intervalMs))
        currentFrameIntervalMs = ms
        currentJpegQuality = quality
        frameTask = Task { [weak self] in
            while let self, !Task.isCancelled {
                let started = Date()
                await self.pushOneFrame()
                // 补偿采集与上传耗时，维持目标帧率而不是逐帧叠加延迟。
                let elapsed = Date().timeIntervalSince(started)
                let remaining = Double(ms) / 1000.0 - elapsed
                if remaining > 0 {
                    try? await Task.sleep(nanoseconds: UInt64(remaining * 1_000_000_000))
                }
            }
        }
    }

    private func updateFrameLoop(intervalMs: Int, quality: Double) {
        let ms = max(250, min(10000, intervalMs))
        if ms != currentFrameIntervalMs || abs(quality - currentJpegQuality) > 0.001 {
            startFrameLoop(intervalMs: ms, quality: quality)
        }
    }

    private func pushOneFrame() async {
        guard cameraState == "running", foreground,
              let token = KeychainStore.shared.get("authToken"),
              NetworkMonitor.shared.uploadAllowed else { return }
        do {
            // 视频流帧走独立输出通道，定时拍照期间也能继续推流。
            let side = activeSide
            let data = try await camera.captureFrame(quality: currentJpegQuality)
            let capturedAt = Date()
            try await APIClient.shared.pushCameraFrame(data, side: side, capturedAt: capturedAt, deviceID: deviceID, token: token)
        } catch {
            lastError = "推帧失败：" + error.localizedDescription
        }
    }

    private func captureOnce(with providedToken: String? = nil) async {
        guard let token = providedToken ?? KeychainStore.shared.get("authToken"), let command else { return }
        guard NetworkMonitor.shared.uploadAllowed else { return }
        guard !takingPhoto else { return }
        takingPhoto = true
        defer { takingPhoto = false }
        let sides = captureSides(command)
        for side in sides {
            guard !Task.isCancelled, cameraState == "running", foreground else { break }
            guard let token = KeychainStore.shared.get("authToken") else { break }
            do {
                if side != activeSide {
                    try camera.switchCamera(to: side)
                    activeSide = side
                }
                let capturedAt = Date()
                let data = try await camera.capturePhoto()
                let assetID = try await APIClient.shared.uploadCapturedPhoto(data, side: side, capturedAt: capturedAt, token: token)
                try await APIClient.shared.recordCameraCapture(assetId: assetID, side: side, capturedAt: capturedAt, token: token)
                lastCaptureAt = capturedAt
                DiagnosticLogger.log("camera_capture", side + " uploaded")
            } catch {
                lastError = error.localizedDescription
                DiagnosticLogger.log("camera_capture_failed", side + ": " + error.localizedDescription, level: "error")
            }
        }
        // 采集结束后恢复到网页选择的方向。
        if activeSide != command.cameraSide {
            try? camera.switchCamera(to: command.cameraSide)
            activeSide = command.cameraSide
        }
    }

    private func captureSides(_ command: CameraCommand) -> [String] {
        var sides: [String] = []
        if command.captureBack { sides.append("back") }
        if command.captureFront { sides.append("front") }
        if sides.isEmpty { sides = [command.cameraSide] }
        return sides
    }

    private func reportStatus() async {
        guard let token = KeychainStore.shared.get("authToken") else { return }
        try? await APIClient.shared.reportCameraStatus(
            deviceID: deviceID,
            deviceName: deviceName,
            foreground: foreground,
            permission: permission,
            cameraState: cameraState,
            cameraSide: activeSide,
            token: token
        )
    }
}
