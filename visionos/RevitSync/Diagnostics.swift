import Foundation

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
    static var directory: URL { fatalError("not implemented") }

    /// Starts a new session log (keeping the newest 10) and returns the step the previous session
    /// died in, if its marker was left behind. The marker is removed. Call once at launch.
    static func start(appVersion: String) -> InterruptedStep? { fatalError("not implemented") }

    /// Appends a timestamped line with free memory to the session log and mirrors it to the system log.
    static func log(_ message: String) { fatalError("not implemented") }

    /// Records the risky step about to run; a session that dies before `end()` reports it next launch.
    static func begin(_ step: String, project: String, projectName: String) { fatalError("not implemented") }

    static func end() { fatalError("not implemented") }

    /// Bytes the app can still allocate before the system ends it; nil where the OS doesn't say.
    static var freeMemory: UInt64? { fatalError("not implemented") }

    /// Starts saving MetricKit diagnostic reports (crashes, hangs) into the logs folder as JSON.
    static func collectSystemReports() { fatalError("not implemented") }

    /// Session logs and reports, newest first.
    static func files() -> [URL] { fatalError("not implemented") }

    /// Files not yet sent to the server; the current session's log is always included.
    static func unsentFiles() -> [URL] { fatalError("not implemented") }

    static func markSent(_ file: URL) { fatalError("not implemented") }
}
