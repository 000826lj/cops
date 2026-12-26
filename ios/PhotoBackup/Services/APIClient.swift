import Foundation
import UIKit

struct CreateUploadRequest: Codable {
    let assetId: String
    let fileName: String
    let capturedAt: Date
    let mediaType: String
    let mimeType: String
    let size: Int64
    let sha256: String
    let width: Int?
    let height: Int?
    let duration: Double?
    let totalChunks: Int
}

struct CompletionResponse: Codable { let completed: Bool }

struct DeviceConfig: Decodable {
    let uploadEnabled: Bool

    enum CodingKeys: String, CodingKey { case uploadEnabled }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        uploadEnabled = (try? c.decode(Bool.self, forKey: .uploadEnabled)) ?? true
    }
}

struct CameraCommand: Decodable {
    let viewRequested: Bool
    let intervalSeconds: Int
    let cameraSide: String
    let captureFront: Bool
    let captureBack: Bool
    let frameIntervalMs: Int
    let jpegQuality: Double
    let captureOnce: Bool

    enum CodingKeys: String, CodingKey {
        case viewRequested, intervalSeconds, cameraSide, captureFront, captureBack, frameIntervalMs, jpegQuality, captureOnce
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        viewRequested = (try? c.decode(Bool.self, forKey: .viewRequested)) ?? false
        intervalSeconds = (try? c.decode(Int.self, forKey: .intervalSeconds)) ?? 60
        cameraSide = (try? c.decode(String.self, forKey: .cameraSide)) ?? "back"
        captureFront = (try? c.decode(Bool.self, forKey: .captureFront)) ?? true
        captureBack = (try? c.decode(Bool.self, forKey: .captureBack)) ?? true
        frameIntervalMs = (try? c.decode(Int.self, forKey: .frameIntervalMs)) ?? 1000
        jpegQuality = (try? c.decode(Double.self, forKey: .jpegQuality)) ?? 0.5
        captureOnce = (try? c.decode(Bool.self, forKey: .captureOnce)) ?? false
    }
}

final class APIClient {
    static let shared = APIClient()
    private let decoder: JSONDecoder = { let value = JSONDecoder(); value.dateDecodingStrategy = .iso8601; return value }()
    private let encoder: JSONEncoder = { let value = JSONEncoder(); value.dateEncodingStrategy = .iso8601; return value }()
    private init() {}

    private func request(path: String, method: String = "GET", body: Data? = nil, contentType: String = "application/json", token: String? = nil) throws -> URLRequest {
        guard let base = AppSettings.shared.normalizedServerURL,
              let url = URL(string: path, relativeTo: base)?.absoluteURL else { throw BackupError.invalidServerURL }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.httpBody = body
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        if let deviceID = KeychainStore.shared.get("photoBackupDeviceID") {
            request.setValue(deviceID, forHTTPHeaderField: "X-Device-ID")
        }
        request.timeoutInterval = 120
        request.allowsCellularAccess = AppSettings.shared.allowCellular
        return request
    }

    private func perform<T: Decodable>(_ request: URLRequest, as type: T.Type) async throws -> T {
        var attempt = 0
        while true {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse else { throw BackupError.invalidResponse }
            if http.statusCode == 429 && attempt < 6 {
                attempt += 1
                let wait = min(Double(http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 5), 30)
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                continue
            }
            if http.statusCode == 401 { throw BackupError.unauthorized }
            if http.statusCode == 423 { throw BackupError.paused }
            guard (200..<300).contains(http.statusCode) else {
                let message = (try? decoder.decode(APIErrorEnvelope.self, from: data).error.message) ?? String(data: data, encoding: .utf8) ?? "未知错误"
                throw BackupError.server(status: http.statusCode, message: message)
            }
            return try decoder.decode(type, from: data)
        }
    }

    func connectDevice() async throws -> AuthResponse {
        struct Payload: Codable { let deviceId: String; let deviceName: String; let accessKey: String }
        let deviceIDKey = "photoBackupDeviceID"
        let deviceID: String
        if let existing = KeychainStore.shared.get(deviceIDKey) {
            deviceID = existing
        } else {
            deviceID = UUID().uuidString
            try KeychainStore.shared.set(deviceID, for: deviceIDKey)
        }
        let deviceName = await MainActor.run { UIDevice.current.name }
        let payload = Payload(deviceId: deviceID, deviceName: deviceName, accessKey: AppSettings.builtInDeviceAccessKey)
        var deviceRequest = try request(path: "/api/auth/device", method: "POST", body: try encoder.encode(payload))
        deviceRequest.timeoutInterval = 30
        return try await perform(deviceRequest, as: AuthResponse.self)
    }

    func createUpload(_ payload: CreateUploadRequest, token: String) async throws -> UploadSession {
        try await perform(request(path: "/api/uploads", method: "POST", body: try encoder.encode(payload), token: token), as: UploadSession.self)
    }

    func missingChunks(uploadID: String, token: String) async throws -> MissingChunksResponse {
        try await perform(request(path: "/api/uploads/\(uploadID)", token: token), as: MissingChunksResponse.self)
    }

    func uploadChunk(fileURL: URL, descriptor: ChunkDescriptor, uploadID: String, token: String) async throws {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(descriptor.offset))
        let data = try handle.read(upToCount: Int(descriptor.length)) ?? Data()
        var chunkRequest = try request(path: "/api/uploads/\(uploadID)/chunks/\(descriptor.index)", method: "PUT", contentType: "application/octet-stream", token: token)
        chunkRequest.setValue(data.sha256Hex, forHTTPHeaderField: "X-Chunk-Sha256")
        // 前台会话带 120 秒超时；后台会话的 continuation 在回调丢失时会永久挂起，导致整个备份卡死。
        var attempt = 0
        while true {
            let (responseData, response) = try await URLSession.shared.upload(for: chunkRequest, from: data)
            guard let http = response as? HTTPURLResponse else { throw BackupError.invalidResponse }
            if http.statusCode == 429 && attempt < 6 {
                attempt += 1
                let wait = min(Double(http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 5), 30)
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
                continue
            }
            if http.statusCode == 401 { throw BackupError.unauthorized }
            if http.statusCode == 423 { throw BackupError.paused }
            guard (200..<300).contains(http.statusCode) else {
                let message = (try? decoder.decode(APIErrorEnvelope.self, from: responseData).error.message) ?? "分块上传失败"
                throw BackupError.server(status: http.statusCode, message: message)
            }
            break
        }
    }

    func complete(uploadID: String, token: String) async throws {
        let _: CompletionResponse = try await perform(request(path: "/api/uploads/\(uploadID)/complete", method: "POST", body: Data("{}".utf8), token: token), as: CompletionResponse.self)
    }

    @discardableResult
    func uploadCapturedPhoto(_ data: Data, side: String, capturedAt: Date, token: String) async throws -> String {
        let assetID = "camera-" + side + "-" + UUID().uuidString
        let timeText = Self.cameraTimeFormatter.string(from: capturedAt)
        let fileName = "Camera-\(side.uppercased())-\(timeText).jpg"
        let temporaryURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        try data.write(to: temporaryURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: temporaryURL) }

        let chunkSize: Int64 = 20 * 1024 * 1024
        let chunks = ChunkPlan.chunks(fileSize: Int64(data.count), chunkSize: chunkSize)
        let payload = CreateUploadRequest(
            assetId: assetID,
            fileName: fileName,
            capturedAt: capturedAt,
            mediaType: "photo",
            mimeType: "image/jpeg",
            size: Int64(data.count),
            sha256: data.sha256Hex,
            width: nil,
            height: nil,
            duration: nil,
            totalChunks: chunks.count
        )
        let session = try await createUpload(payload, token: token)
        if session.duplicate == true || session.completed == true { return assetID }
        guard let uploadID = session.uploadID else { throw BackupError.invalidResponse }
        let missing: [Int]
        if let sessionMissing = session.missingChunks {
            missing = sessionMissing
        } else {
            missing = try await missingChunks(uploadID: uploadID, token: token).missingChunks
        }
        for index in ChunkPlan.normalizedMissing(missing, chunkCount: chunks.count) {
            try await uploadChunk(fileURL: temporaryURL, descriptor: chunks[index], uploadID: uploadID, token: token)
        }
        try await complete(uploadID: uploadID, token: token)
        return assetID
    }

    private static let cameraTimeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        return f
    }()

    // MARK: - Camera control

    func deviceConfig(token: String) async throws -> DeviceConfig {
        try await perform(request(path: "/api/device/config", token: token), as: DeviceConfig.self)
    }

    func cameraCommand(token: String) async throws -> CameraCommand {
        try await perform(request(path: "/api/camera/command", token: token), as: CameraCommand.self)
    }

    func reportCameraStatus(deviceID: String, deviceName: String, foreground: Bool, permission: String, cameraState: String, cameraSide: String, token: String) async throws {
        struct Payload: Codable {
            let deviceID: String; let deviceName: String; let appForeground: Bool
            let permissionState: String; let cameraState: String; let cameraSide: String
        }
        let payload = Payload(deviceID: deviceID, deviceName: deviceName, appForeground: foreground, permissionState: permission, cameraState: cameraState, cameraSide: cameraSide)
        let _: OkResponse = try await perform(request(path: "/api/camera/status", method: "POST", body: try encoder.encode(payload), token: token), as: OkResponse.self)
    }

    func recordCameraCapture(assetId: String, side: String, capturedAt: Date, token: String) async throws {
        struct Payload: Codable { let assetId: String; let cameraSide: String; let capturedAt: Date }
        let payload = Payload(assetId: assetId, cameraSide: side, capturedAt: capturedAt)
        let _: OkResponse = try await perform(request(path: "/api/camera/capture", method: "POST", body: try encoder.encode(payload), token: token), as: OkResponse.self)
    }

    /// 推送一帧实时画面（不写库，服务端只存内存）。后台会话在切后台时回调会丢，实时帧用前台会话即可。
    func pushCameraFrame(_ data: Data, side: String, capturedAt: Date, deviceID: String, token: String) async throws {
        var frameRequest = try request(path: "/api/camera/frame", method: "POST", contentType: "image/jpeg", token: token)
        frameRequest.httpBody = data
        frameRequest.setValue(side, forHTTPHeaderField: "X-Camera-Side")
        frameRequest.setValue(Self.cameraISOFormatter.string(from: capturedAt), forHTTPHeaderField: "X-Captured-At")
        frameRequest.setValue(deviceID, forHTTPHeaderField: "X-Device-ID")
        frameRequest.timeoutInterval = 15
        let (_, response) = try await URLSession.shared.data(for: frameRequest)
        guard let http = response as? HTTPURLResponse else { throw BackupError.invalidResponse }
        if http.statusCode == 401 { throw BackupError.unauthorized }
        guard (200..<300).contains(http.statusCode) else { throw BackupError.server(status: http.statusCode, message: "推帧失败") }
    }

    func acknowledgeCaptureOnce(token: String) async throws {
        let _: OkResponse = try await perform(request(path: "/api/camera/capture-once-done", method: "POST", body: Data("{}".utf8), token: token), as: OkResponse.self)
    }

    private static let cameraISOFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

private struct OkResponse: Decodable { let ok: Bool }

private struct APIErrorEnvelope: Codable { struct Detail: Codable { let message: String }; let error: Detail }
private struct ChunkAccepted: Codable { let accepted: Bool }

extension Data {
    var sha256Hex: String {
        SHA256Hasher.hex(self)
    }
}
