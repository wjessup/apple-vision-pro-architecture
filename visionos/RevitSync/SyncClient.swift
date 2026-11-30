import Foundation

struct SyncError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

final class SyncClient {
    let baseURL: URL
    private let session: URLSession

    init(baseURL: URL) {
        self.baseURL = baseURL
        let config = URLSessionConfiguration.default
        config.waitsForConnectivity = false
        config.timeoutIntervalForRequest = 15
        session = URLSession(configuration: config)
    }

    func projects() async throws -> [ProjectSummary] {
        try await get(ProjectList.self, path: "api/projects").projects
    }

    func manifest(project: String) async throws -> Manifest {
        try await get(Manifest.self, path: "api/projects/\(project)/manifest")
    }

    /// `onProgress` gets the bytes received so far, from a background queue. Cancelling the calling
    /// task cancels the transfer.
    func download(project: String, partition: Partition, to target: URL,
                  onProgress: @escaping @Sendable (Int64) -> Void) async throws {
        let url = baseURL.appending(path: "api/projects/\(project)/").appending(path: partition.file)
        let progress = DownloadProgress(onProgress)
        let (temp, response) = try await session.download(for: URLRequest(url: url), delegate: progress)
        try Self.check(response, url: url)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: target)
        try FileManager.default.moveItem(at: temp, to: target)
    }

    func uploadDiagnostic(device: String, filename: String, data: Data) async throws {
        var components = URLComponents(url: baseURL.appending(path: "api/diagnostics"), resolvingAgainstBaseURL: false)!
        components.queryItems = [URLQueryItem(name: "device", value: device), URLQueryItem(name: "filename", value: filename)]
        var request = URLRequest(url: components.url!)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        let (_, response) = try await session.upload(for: request, from: data)
        try Self.check(response, url: request.url!)
    }

    func events() -> AsyncThrowingStream<ServerEvent, Error> {
        var components = URLComponents(url: baseURL.appending(path: "api/ws"), resolvingAgainstBaseURL: false)!
        components.scheme = components.scheme == "https" ? "wss" : "ws"
        let task = session.webSocketTask(with: components.url!)
        return AsyncThrowingStream { continuation in
            task.resume()
            let pump = Task {
                do {
                    while !Task.isCancelled {
                        let message = try await task.receive()
                        guard case .string(let text) = message, let data = text.data(using: .utf8) else { continue }
                        continuation.yield(try JSONDecoder().decode(ServerEvent.self, from: data))
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in
                pump.cancel()
                task.cancel(with: .goingAway, reason: nil)
            }
        }
    }

    private func get<T: Decodable>(_ type: T.Type, path: String) async throws -> T {
        let url = baseURL.appending(path: path)
        let (data, response) = try await session.data(from: url)
        try Self.check(response, url: url)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private static func check(_ response: URLResponse, url: URL) throws {
        guard let http = response as? HTTPURLResponse else { return }
        guard (200..<300).contains(http.statusCode) else {
            throw SyncError(message: "HTTP \(http.statusCode) from \(url.lastPathComponent)")
        }
    }
}

/// Reports a download's received bytes by watching the task's `progress`, reporting at most every
/// 256 KB so the UI isn't flooded.
private final class DownloadProgress: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Int64) -> Void
    private var observation: NSKeyValueObservation?
    private var reported: Int64 = 0

    init(_ onProgress: @escaping @Sendable (Int64) -> Void) {
        self.onProgress = onProgress
    }

    func urlSession(_ session: URLSession, didCreateTask task: URLSessionTask) {
        observation = task.progress.observe(\.completedUnitCount) { [weak self] progress, _ in
            guard let self else { return }
            let received = progress.completedUnitCount
            guard received - self.reported >= 256 * 1024 || received == progress.totalUnitCount else { return }
            self.reported = received
            self.onProgress(received)
        }
    }
}
