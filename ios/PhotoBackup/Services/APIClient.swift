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

    func uploadCapturedPhoto(_ data: Data, token: String) async throws {
        let fileName = "Camera-\(Int(Date().timeIntervalSince1970)).jpg"
        let temporaryURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".jpg")
        try data.write(to: temporaryURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: temporaryURL) }

        let chunkSize: Int64 = 20 * 1024 * 1024
        let chunks = ChunkPlan.chunks(fileSize: Int64(data.count), chunkSize: chunkSize)
        let payload = CreateUploadRequest(
            assetId: "camera-" + UUID().uuidString,
            fileName: fileName,
            capturedAt: Date(),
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
        if session.duplicate == true || session.completed == true { return }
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
    }
}

private struct APIErrorEnvelope: Codable { struct Detail: Codable { let message: String }; let error: Detail }
private struct ChunkAccepted: Codable { let accepted: Bool }

extension Data {
    var sha256Hex: String {
        SHA256Hasher.hex(self)
    }
}
