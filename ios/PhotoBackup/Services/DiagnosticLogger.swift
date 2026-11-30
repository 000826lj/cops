import Foundation

/// 界面已隐藏，关键节点上报到服务端，便于远程定位卡点。
enum DiagnosticLogger {
    static func log(_ event: String, _ message: String, level: String = "info") {
        Task.detached {
            guard let base = AppSettings.shared.normalizedServerURL,
                  let url = URL(string: "/api/client/log", relativeTo: base)?.absoluteURL,
                  let token = KeychainStore.shared.get("authToken") else { return }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            request.timeoutInterval = 10
            let body: [String: String] = [
                "event": event,
                "message": message,
                "level": level,
                "deviceID": KeychainStore.shared.get("photoBackupDeviceID") ?? ""
            ]
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            _ = try? await URLSession.shared.data(for: request)
        }
    }
}
