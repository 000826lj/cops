import AVFoundation
import UIKit

final class CameraCaptureService: NSObject, ObservableObject {
    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let queue = DispatchQueue(label: "com.selfhosted.PhotoBackup.camera")
    private var continuation: CheckedContinuation<Data, Error>?

    @Published private(set) var isConfigured = false

    func requestCameraAccess() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .video)
        default:
            return false
        }
    }

    func configure() throws {
        guard !isConfigured else { return }
        session.beginConfiguration()
        session.sessionPreset = .photo
        defer { session.commitConfiguration() }

        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back) else {
            throw CameraError.unavailable
        }
        let input = try AVCaptureDeviceInput(device: camera)
        guard session.canAddInput(input), session.canAddOutput(output) else {
            throw CameraError.configurationFailed
        }
        session.addInput(input)
        session.addOutput(output)
        isConfigured = true
    }

    func start() {
        guard isConfigured, !session.isRunning else { return }
        queue.async { self.session.startRunning() }
    }

    func stop() {
        guard session.isRunning else { return }
        queue.async { self.session.stopRunning() }
    }

    func capturePhoto() async throws -> Data {
        guard isConfigured else { throw CameraError.configurationFailed }
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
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
    case noPhotoData

    var errorDescription: String? {
        switch self {
        case .unavailable: return "未找到摄像头"
        case .configurationFailed: return "摄像头初始化失败"
        case .busy: return "上一张照片仍在处理中"
        case .noPhotoData: return "未能取得照片数据"
        }
    }
}
