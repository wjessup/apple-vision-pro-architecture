import Foundation
#if canImport(os)
import os
#endif
#if canImport(MetricKit)
import MetricKit
#endif

/// The step a session was in when it ended without finishing it.
struct InterruptedStep: Codable, Equatable {
    let project: String
    let projectName: String
    let step: String
    let startedAt: Date
    let freeMemory: UInt64?
}

/// Session logs, the unfinished-step marker and saved OS crash reports, kept in Application Support/logs.
enum Diagnostics {
    static var directory: URL { root }

    /// Starts a new session log (keeping the newest 10) and returns the step the previous session
    /// died in, if its marker was left behind. The marker is removed. Call once at launch.
    static func start(appVersion: String) -> InterruptedStep? {
        let fileManager = FileManager.default
        let interrupted = (try? Data(contentsOf: markerURL)).flatMap { try? decoder.decode(InterruptedStep.self, from: $0) }
        try? fileManager.removeItem(at: markerURL)

        lock.lock()
        try? handle?.close()
        let stamp = sessionFormatter.string(from: Date())
        let sameSecond = ((try? fileManager.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix("session-\(stamp)") }
            .map { launchOrder($0).1 }
        let url = root.appending(path: sameSecond.max().map { "session-\(stamp)-\($0 + 1).log" } ?? "session-\(stamp).log")
        _ = fileManager.createFile(atPath: url.path, contents: nil)
        sessionURL = url
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
        currentStep = nil
        pruneSessions()
        lock.unlock()

        log("Launch Revit Sync \(appVersion)")
        if let interrupted {
            let memory = interrupted.freeMemory.map { ", \($0 / 1_048_576) MB free" } ?? ""
            log("Previous session ended during \(interrupted.step) (\(interrupted.projectName)), started \(timestampFormatter.string(from: interrupted.startedAt))\(memory)")
        }
        return interrupted
    }

    /// Appends a timestamped line with free memory to the session log and mirrors it to the system log.
    static func log(_ message: String) {
        let memory = freeMemory.map { " [free \($0 / 1_048_576) MB]" } ?? ""
        lock.lock()
        let line = "\(timestampFormatter.string(from: Date()))\(memory) \(message)"
        if let handle {
            try? handle.write(contentsOf: Data((line + "\n").utf8))
        }
        lock.unlock()
        #if canImport(os)
        logger.log("\(line, privacy: .public)")
        #endif
    }

    /// Records the risky step about to run; a session that dies before `end()` reports it next launch.
    static func begin(_ step: String, project: String, projectName: String) {
        let marker = InterruptedStep(project: project, projectName: projectName, step: step, startedAt: Date(), freeMemory: freeMemory)
        lock.lock()
        currentStep = marker
        if let data = try? encoder.encode(marker) {
            try? data.write(to: markerURL, options: .atomic)
        }
        lock.unlock()
        log("▶ \(step) (\(projectName))")
    }

    static func end() {
        lock.lock()
        let step = currentStep
        currentStep = nil
        try? FileManager.default.removeItem(at: markerURL)
        lock.unlock()
        if let step { log("✓ \(step.step)") }
    }

    /// Bytes the app can still allocate before the system ends it; nil where the OS doesn't say.
    static var freeMemory: UInt64? {
        #if os(visionOS) || os(iOS)
        UInt64(os_proc_available_memory())
        #else
        nil
        #endif
    }

    /// Starts saving MetricKit diagnostic reports (crashes, hangs) into the logs folder as JSON.
    static func collectSystemReports() {
        #if canImport(MetricKit)
        if #available(visionOS 27, iOS 27, macOS 27, *) {
            lock.lock()
            defer { lock.unlock() }
            guard metricManager == nil else { return }
            let manager = MetricManager()
            metricManager = manager
            Task.detached {
                let reportEncoder = JSONEncoder()
                reportEncoder.outputFormatting = .prettyPrinted
                reportEncoder.dateEncodingStrategy = .iso8601
                for await report in manager.diagnosticReports {
                    let stamp = sessionFormatter.string(from: Date())
                    let shortID = UUID().uuidString.prefix(8)
                    let name = "report-\(stamp)-\(shortID).json"
                    guard let data = try? reportEncoder.encode(report) else { continue }
                    try? data.write(to: root.appending(path: name), options: .atomic)
                    log("System report saved: \(name)")
                }
            }
        }
        #endif
    }

    /// Session logs and reports, newest first.
    static func files() -> [URL] {
        let key = URLResourceKey.contentModificationDateKey
        let urls = (try? FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [key])) ?? []
        let dated = urls.filter { url in
            let name = url.lastPathComponent
            return (name.hasPrefix("session-") && name.hasSuffix(".log")) || (name.hasPrefix("report-") && name.hasSuffix(".json"))
        }.map { url in
            (url, (try? url.resourceValues(forKeys: [key]).contentModificationDate) ?? .distantPast)
        }
        return dated.sorted { a, b in
            a.1 != b.1 ? a.1 > b.1 : a.0.lastPathComponent.compare(b.0.lastPathComponent, options: .numeric) == .orderedDescending
        }.map(\.0)
    }

    /// Files not yet sent to the server; the current session's log is always included.
    static func unsentFiles() -> [URL] {
        lock.lock()
        let sent = readSent()
        let current = sessionURL
        lock.unlock()
        var result = files().filter { !sent.contains($0.lastPathComponent) }
        if let current, !result.contains(where: { $0.lastPathComponent == current.lastPathComponent }) {
            result.insert(current, at: 0)
        }
        return result
    }

    static func markSent(_ file: URL) {
        lock.lock()
        defer { lock.unlock() }
        let name = file.lastPathComponent
        guard name != sessionURL?.lastPathComponent, !readSent().contains(name) else { return }
        let data = Data((name + "\n").utf8)
        if let file = try? FileHandle(forWritingTo: sentURL) {
            _ = try? file.seekToEnd()
            try? file.write(contentsOf: data)
            try? file.close()
        } else {
            try? data.write(to: sentURL, options: .atomic)
        }
    }

    private static let root: URL = {
        var url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "logs", directoryHint: .isDirectory)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
        return url
    }()

    private static var markerURL: URL { root.appending(path: "current-step.json") }
    private static var sentURL: URL { root.appending(path: ".sent") }

    /// Guards `handle`, `sessionURL`, `currentStep`, `metricManager` and `.sent`.
    private static let lock = NSLock()
    private static var handle: FileHandle?
    private static var sessionURL: URL?
    private static var currentStep: InterruptedStep?
    private static var metricManager: Any?

    #if canImport(os)
    private static let logger = Logger(subsystem: "RevitSync", category: "app")
    #endif

    private static let timestampFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    /// UTC, no colons: the server only accepts `[A-Za-z0-9._-]` in file names.
    private static let sessionFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy-MM-dd'T'HH-mm-ss'Z'"
        return formatter
    }()

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// Deletes session logs beyond the newest 10 and forgets them in `.sent`. Call with `lock` held.
    private static func pruneSessions() {
        let names = ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix("session-") && $0.hasSuffix(".log") }
            .sorted { launchOrder($0) > launchOrder($1) }
        let removed = Set(names.dropFirst(10))
        guard !removed.isEmpty else { return }
        for name in removed { try? FileManager.default.removeItem(at: root.appending(path: name)) }
        let kept = readSent().filter { !removed.contains($0) }
        try? Data(kept.map { $0 + "\n" }.joined().utf8).write(to: sentURL, options: .atomic)
    }

    /// `session-<stamp>[-<n>].log` → (stamp, n), where a name without a counter is launch 1 of that second.
    private static func launchOrder(_ name: String) -> (String, Int) {
        let base = name.dropFirst("session-".count).dropLast(".log".count)
        guard let z = base.firstIndex(of: "Z") else { return (String(base), 1) }
        return (String(base[...z]), Int(base[base.index(after: z)...].dropFirst()) ?? 1)
    }

    /// Call with `lock` held.
    private static func readSent() -> [String] {
        guard let text = try? String(contentsOf: sentURL, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").map(String.init)
    }
}
