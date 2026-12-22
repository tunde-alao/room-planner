import Foundation

/// Minimal fal.ai client over its HTTP queue API.
/// - Upload: POST rest.fal.ai/storage/upload/initiate → PUT bytes to upload_url → use file_url.
/// - Run: POST queue.fal.run/<endpoint> → poll the returned status_url → GET response_url.
struct FalClient {
    let key: String
    private let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 60
        config.waitsForConnectivity = true
        return URLSession(configuration: config)
    }()

    /// Reads FAL_KEY from Info.plist (filled from .env at build time).
    static func fromBundle() -> FalClient? {
        guard var key = Bundle.main.object(forInfoDictionaryKey: "FAL_KEY") as? String else { return nil }
        key = key.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        guard !key.isEmpty, !key.hasPrefix("$("), key != "paste-your-fal-key-here" else { return nil }
        return FalClient(key: key)
    }

    // MARK: - Storage

    func upload(_ data: Data, contentType: String = "image/jpeg", fileName: String) async throws -> String {
        var initiate = URLRequest(url: URL(string: "https://rest.fal.ai/storage/upload/initiate?storage_type=fal-cdn-v3")!)
        initiate.httpMethod = "POST"
        authorize(&initiate)
        initiate.setValue("application/json", forHTTPHeaderField: "Content-Type")
        initiate.httpBody = try JSONSerialization.data(withJSONObject: [
            "content_type": contentType, "file_name": fileName,
        ])
        let info = try await jsonObject(for: initiate)
        guard let uploadURL = (info["upload_url"] as? String).flatMap(URL.init(string:)),
              let fileURL = info["file_url"] as? String else {
            throw FalError.badResponse("Upload initiate returned no URLs")
        }

        var put = URLRequest(url: uploadURL)
        put.httpMethod = "PUT"
        put.setValue(contentType, forHTTPHeaderField: "Content-Type")
        let (body, response) = try await withRetry { try await session.upload(for: put, from: data) }
        try check(response, body)
        return fileURL
    }

    // MARK: - Queue

    /// Submits a job and waits for its result. `onStatus` receives IN_QUEUE / IN_PROGRESS updates.
    func run(_ endpoint: String,
             input: [String: Any],
             pollEvery seconds: Double = 2,
             onStatus: (@Sendable (String) -> Void)? = nil) async throws -> [String: Any] {
        var submit = URLRequest(url: URL(string: "https://queue.fal.run/\(endpoint)")!)
        submit.httpMethod = "POST"
        authorize(&submit)
        submit.setValue("application/json", forHTTPHeaderField: "Content-Type")
        submit.httpBody = try JSONSerialization.data(withJSONObject: input)
        let queued = try await jsonObject(for: submit)

        // Always use the URLs fal returns: the status path uses the app id, not the full endpoint path.
        guard let statusURL = (queued["status_url"] as? String).flatMap(URL.init(string:)),
              let responseURL = (queued["response_url"] as? String).flatMap(URL.init(string:)) else {
            throw FalError.badResponse("Queue submit returned no status URL: \(queued)")
        }

        var lastStatus = ""
        while true {
            try Task.checkCancellation()
            var statusRequest = URLRequest(url: statusURL)
            authorize(&statusRequest)
            let status = try await jsonObject(for: statusRequest)
            let state = status["status"] as? String ?? "UNKNOWN"
            if state != lastStatus {
                lastStatus = state
                onStatus?(state)
            }
            if state == "COMPLETED" {
                if let error = status["error"] as? String, !error.isEmpty {
                    throw FalError.jobFailed(error)
                }
                break
            }
            try await Task.sleep(for: .seconds(seconds))
        }

        var resultRequest = URLRequest(url: responseURL)
        authorize(&resultRequest)
        return try await jsonObject(for: resultRequest)
    }

    // MARK: - Plumbing

    private func authorize(_ request: inout URLRequest) {
        request.setValue("Key \(key)", forHTTPHeaderField: "Authorization")
    }

    private func jsonObject(for request: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await withRetry { try await session.data(for: request) }
        try check(response, data)
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw FalError.badResponse(String(decoding: data.prefix(500), as: UTF8.self))
        }
        return object
    }

    private func check(_ response: URLResponse, _ data: Data) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            throw FalError.http(http.statusCode, Self.errorMessage(from: data))
        }
    }

    /// Retries network failures (e.g. the app was backgrounded mid-poll). The fal job
    /// keeps running server-side, so picking the poll back up is safe.
    private func withRetry<T>(_ attempt: () async throws -> T) async throws -> T {
        var delay: Double = 1
        for _ in 0..<6 {
            do {
                return try await attempt()
            } catch let error as URLError where error.code != .cancelled {
                try await Task.sleep(for: .seconds(delay))
                delay = min(delay * 2, 15)
            }
        }
        return try await attempt()
    }

    private static func errorMessage(from data: Data) -> String {
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            if let detail = obj["detail"] as? String { return detail }
            if let detail = obj["detail"] as? [[String: Any]] {
                return detail.compactMap { $0["msg"] as? String }.joined(separator: "; ")
            }
            if let message = obj["error"] as? String { return message }
        }
        return String(decoding: data.prefix(300), as: UTF8.self)
    }
}

enum FalError: LocalizedError {
    case http(Int, String)
    case jobFailed(String)
    case badResponse(String)

    var errorDescription: String? {
        switch self {
        case .http(let code, let message):
            if code == 401 || code == 403 { return "fal rejected the API key (\(code)). Check FAL_KEY in .env." }
            return "fal error \(code): \(message)"
        case .jobFailed(let message): return "fal job failed: \(message)"
        case .badResponse(let message): return "Unexpected fal response: \(message)"
        }
    }
}
