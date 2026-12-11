import Foundation

/// Minimal client for the shared demo HTTP contract (see
/// examples/servers-notification-apns/contract/README.md). Talks to whichever
/// backend (JS / Dart / Go / Rust) the user selects by URL.
struct BackendClient {
    var baseURL: String
    var secret: String

    enum BackendError: LocalizedError {
        case invalidURL
        case http(Int, String)
        var errorDescription: String? {
            switch self {
            case .invalidURL: return "Invalid backend URL"
            case .http(let code, let message): return "HTTP \(code): \(message)"
            }
        }
    }

    private func request(_ method: String, _ path: String, body: [String: Any]? = nil, auth: Bool = true) async throws -> [String: Any] {
        guard let url = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines) + path) else {
            throw BackendError.invalidURL
        }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if auth { req.setValue("Bearer \(secret)", forHTTPHeaderField: "Authorization") }
        if let body { req.httpBody = try JSONSerialization.data(withJSONObject: body) }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if code >= 400 {
            let message = (json["error"] as? [String: Any])?["message"] as? String ?? "request failed"
            throw BackendError.http(code, message)
        }
        return json
    }

    func health() async throws -> [String: Any] {
        try await request("GET", "/health", auth: false)
    }

    func register(kind: String, token: String) async throws -> [String: Any] {
        try await request("POST", "/v1/registrations", body: ["kind": kind, "token": token])
    }

    func deleteRegistration(id: String) async throws {
        _ = try await request("DELETE", "/v1/registrations/\(id)")
    }

    func sendAlert(registrationId: String, title: String, body: String) async throws -> [String: Any] {
        try await request("POST", "/v1/notifications", body: ["registrationId": registrationId, "title": title, "body": body, "sound": "default"])
    }

    func activityUpdate(registrationId: String, status: String, progress: Double) async throws -> [String: Any] {
        try await request("POST", "/v1/live-activities/\(registrationId)/updates", body: [
            "contentState": ["status": status, "progress": progress],
            "alert": ["title": "apns-kit", "body": status],
        ])
    }

    func activityEnd(registrationId: String, status: String) async throws -> [String: Any] {
        try await request("POST", "/v1/live-activities/\(registrationId)/end", body: [
            "contentState": ["status": status, "progress": 1.0],
            "alert": ["title": "apns-kit", "body": status],
        ])
    }
}
