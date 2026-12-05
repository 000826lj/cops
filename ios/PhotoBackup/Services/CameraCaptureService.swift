import AVFoundation
import UIKit

final class CameraCaptureService: NSObject, ObservableObject {
    static let shared = CameraCaptureService()

    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "com.selfhosted.PhotoBackup.camera")
    private var input: AVCaptureDeviceInput?
    private var continuation: CheckedContinuation<Data, Error>?
    private var cameraPosition: AVCaptureDevice.Position = .back

    @Published private(set) var isRunning = false
    @Published private(set) var activePosition: AVCaptureDevice.Position = .back

    private override init() { super.init() }

    func requestCameraAccess() async -> String {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: return "authorized"
        case .notDetermined:
            let ok = await AVCaptureDevice.requestAccess(for: .video)
            return ok ? "authorized" : "denied"
        case .denied: return "denied"
        case .restricted: return "restricted"
        @unknown default: return "unknown"
        }
    }

    func configure(position: AVCaptureDevice.Position = .back) throws {
        session.beginConfiguration()
        session.sessionPreset = .photo
        defer { session.commitConfiguration() }

        if let input { session.removeInput(input) }
        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: position)
                ?? AVCaptureDevice.default(for: .video) else {
            throw CameraError.unavailable
        }
        let newInput = try AVCaptureDeviceInput(device: camera)
        guard session.canAddInput(newInput) else { throw CameraError.configurationFailed }
        session.addInput(newInput)
        input = newInput
        cameraPosition = position
        if output.connection(with: .video) == nil {
            guard session.canAddOutput(output) else { throw CameraError.configurationFailed }
            session.addOutput(output)
        }
        if output.connection(with: .video)?.isVideoMirroringSupported == true {
            output.connection(with: .video)?.isVideoMirrored = position == .front
        }
        DispatchQueue.main.async { self.activePosition = position }
    }

    func switchCamera(to side: String) throws {
        let position: AVCaptureDevice.Position = side == "front" ? .front : .back
        guard position != cameraPosition else { return }
        try configure(position: position)
    }

    func start() {
        guard !session.isRunning else { return }
        queue.async {
            self.session.startRunning()
            DispatchQueue.main.async { self.isRunning = true }
        }
    }

    func stop() {
        guard session.isRunning else { return }
        queue.async {
            self.session.stopRunning()
            DispatchQueue.main.async { self.isRunning = false }
        }
    }

    func capturePhoto() async throws -> Data {
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                guard self.session.isRunning else {
                    continuation.resume(throwing: CameraError.notRunning)
                    return
                }
                guard self.continuation == nil else {
                    continuation.resume(throwing: CameraError.busy)
                    return
                }
                self.continuation = continuation
                let settings = AVCapturePhotoSettings()
                settings.flashMode = .off
                self.output.capturePhoto(with: settings, delegate: self)
            }
        }
    }

    /// 实时画面帧：拍一张并压成低质量 JPEG，减少流量、提高刷新速度。
    func captureFrame(quality: Double) async throws -> Data {
        let full = try await capturePhoto()
        guard quality < 0.99,
              let image = UIImage(data: full),
              let compressed = image.jpegData(compressionQuality: quality) else { return full }
        return compressed
    }
}

extension CameraCaptureService: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        queue.async {
            guard let continuation = self.continuation else { return }
            self.continuation = nil
            if let error {
                continuation.resume(throwing: error)
            } else if let data = photo.fileDataRepresentation() {
                continuation.resume(returning: data)
            } else {
                continuation.resume(throwing: CameraError.noPhotoData)
            }
        }
    }
}

enum CameraError: LocalizedError {
    case unavailable
    case configurationFailed
    case busy
    case notRunning
    case noPhotoData

    var errorDescription: String? {
        switch self {
        case .unavailable: return "未找到摄像头"
        case .configurationFailed: return "摄像头初始化失败"
        case .busy: return "上一张照片仍在处理中"
        case .notRunning: return "摄像头尚未启动"
        case .noPhotoData: return "未能取得照片数据"
        }
    }
}
