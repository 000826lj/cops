import AVFoundation
import CoreImage
import CoreVideo
import QuartzCore
import UIKit

final class CameraCaptureService: NSObject, ObservableObject {
    static let shared = CameraCaptureService()

    let session = AVCaptureSession()
    private let output = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "com.selfhosted.PhotoBackup.camera")
    private let videoQueue = DispatchQueue(label: "com.selfhosted.PhotoBackup.videoframe")
    private let frameLock = NSLock()
    private let ciContext = CIContext(options: nil)
    private var input: AVCaptureDeviceInput?
    private var continuation: CheckedContinuation<Data, Error>?
    private var cameraPosition: AVCaptureDevice.Position = .back

    // 实时帧缓存：视频输出持续更新，推帧直接读取，避免每次调用 capturePhoto。
    private var latestJPEG: Data?
    private var frameQuality: Double = 0.35
    private var lastFrameUpdate: CFTimeInterval = 0
    private let maxFrameWidth: CGFloat = 960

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
        // 视频流用 720p，显著降低每帧处理开销；拍照仍用高分辨率输出。
        if session.canSetSessionPreset(.hd1280x720) {
            session.sessionPreset = .hd1280x720
        }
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
            output.isHighResolutionCaptureEnabled = true
        }

        if videoOutput.connection(with: .video) == nil {
            guard session.canAddOutput(videoOutput) else { throw CameraError.configurationFailed }
            videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
            videoOutput.alwaysDiscardsLateVideoFrames = true
            videoOutput.setSampleBufferDelegate(self, queue: videoQueue)
            session.addOutput(videoOutput)
        }

        if let conn = output.connection(with: .video), conn.isVideoMirroringSupported {
            conn.isVideoMirrored = position == .front
        }
        if let conn = videoOutput.connection(with: .video), conn.isVideoMirroringSupported {
            conn.isVideoMirrored = position == .front
        }

        // 切换镜头后丢弃旧帧，避免网页看到上一个镜头的内容。
        frameLock.lock()
        latestJPEG = nil
        frameLock.unlock()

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
            self.frameLock.lock()
            self.latestJPEG = nil
            self.frameLock.unlock()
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

    /// 实时画面帧：优先从视频流缓存读取（约 10fps 更新），缓存未就绪时才回退到拍照。
    func captureFrame(quality: Double) async throws -> Data {
        frameLock.lock()
        frameQuality = quality
        let cached = latestJPEG
        frameLock.unlock()
        if let cached { return cached }
        let full = try await capturePhoto()
        return Self.compress(full, quality: quality, maxWidth: maxFrameWidth)
    }

    private static func compress(_ data: Data, quality: Double, maxWidth: CGFloat) -> Data {
        guard let image = UIImage(data: data), image.size.width > 0 else { return data }
        let scale = min(1, maxWidth / image.size.width)
        let size = CGSize(width: image.size.width * scale, height: image.size.height * scale)
        let renderer = UIGraphicsImageRenderer(size: size)
        let scaled = renderer.image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        return scaled.jpegData(compressionQuality: quality) ?? data
    }
}

// MARK: - 视频流实时帧

extension CameraCaptureService: AVCaptureVideoDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        // 最多每 100ms 处理一帧，足够支撑网页推帧，同时控制 CPU 占用。
        let now = CACurrentMediaTime()
        guard now - lastFrameUpdate >= 0.1 else { return }
        lastFrameUpdate = now

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard ciImage.extent.width > 0 else { return }
        let scale = min(1, maxFrameWidth / ciImage.extent.width)
        let scaled = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = ciContext.createCGImage(scaled, from: scaled.extent) else { return }
        let image = UIImage(cgImage: cgImage)

        frameLock.lock()
        let quality = frameQuality
        frameLock.unlock()
        guard let jpeg = image.jpegData(compressionQuality: quality) else { return }

        frameLock.lock()
        latestJPEG = jpeg
        frameLock.unlock()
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
