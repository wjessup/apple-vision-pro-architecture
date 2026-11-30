import Foundation
#if canImport(Darwin)
import Darwin
#endif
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
    /// The session's crash error, or how long it had been frozen, read from its log at the next launch.
    var cause: String?
}

/// Session logs, the unfinished-step marker and saved OS crash reports, kept in Application Support/logs.
enum Diagnostics {
    static var directory: URL { root }

    /// Starts a new session log (keeping the newest 10) and returns the step the previous session
    /// died in, if its marker was left behind. The marker is removed. Call once at launch.
    static func start(appVersion: String) -> InterruptedStep? {
        let fileManager = FileManager.default
        var interrupted = (try? Data(contentsOf: markerURL)).flatMap { try? decoder.decode(InterruptedStep.self, from: $0) }
        try? fileManager.removeItem(at: markerURL)

        lock.lock()
        try? handle?.close()
        let previous = sessionNames().max { launchOrder($0) < launchOrder($1) }
        let cause = previous.flatMap { lastCause(inLog: root.appending(path: $0), since: interrupted?.startedAt) }
        let stamp = sessionFormatter.string(from: Date())
        let sameSecond = ((try? fileManager.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix("session-\(stamp)") }
            .map { launchOrder($0).1 }
        let url = root.appending(path: sameSecond.max().map { "session-\(stamp)-\($0 + 1).log" } ?? "session-\(stamp).log")
        _ = fileManager.createFile(atPath: url.path, contents: nil)
        sessionURL = url
        handle = try? FileHandle(forWritingTo: url)
        _ = try? handle?.seekToEnd()
        crashFD = handle?.fileDescriptor ?? -1
        currentStep = nil
        pruneSessions()
        lock.unlock()

        log("Launch Revit Sync \(appVersion)")
        if let interrupted {
            let memory = interrupted.freeMemory.map { ", \($0 / 1_048_576) MB free" } ?? ""
            log("Previous session ended during \(interrupted.step) (\(interrupted.projectName)), started \(timestampFormatter.string(from: interrupted.startedAt))\(memory)")
        }
        if let cause { log("Previous session's last record: \(cause)") }
        interrupted?.cause = cause
        startWatching()
        return interrupted
    }

    /// Appends a timestamped line with free memory and the app's own memory use to the session log
    /// and mirrors it to the system log.
    static func log(_ message: String) {
        let memory = memorySummary.map { " [\($0)]" } ?? ""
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
        if let step { log("✓ \(step.step) (\(String(format: "%.1f", Date().timeIntervalSince(step.startedAt))) s)") }
    }

    /// Bytes the app can still allocate before the system ends it; nil where the OS doesn't say.
    static var freeMemory: UInt64? {
        #if os(visionOS) || os(iOS)
        UInt64(os_proc_available_memory())
        #else
        nil
        #endif
    }

    /// Memory the app itself is using, as the system counts it against the app's limit.
    static var footprint: UInt64? {
        #if canImport(Darwin)
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? info.phys_footprint : nil
        #else
        nil
        #endif
    }

    private static var memorySummary: String? {
        let parts = [freeMemory.map { "free \($0 / 1_048_576) MB" }, footprint.map { "app \($0 / 1_048_576) MB" }].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    // MARK: Watching the running session

    private static let heartbeatInterval: TimeInterval = 2
    private static let heartbeatQueue = DispatchQueue(label: "RevitSync.diagnostics", qos: .utility)
    private static var heartbeat: DispatchSourceTimer?
    /// Read and written only on `heartbeatQueue`.
    private static var lastCPU: Double = 0
    /// Guarded by `lock`: when the heartbeat last queued a block on the main thread, and whether it has run.
    private static var pingSentAt: Date?
    private static var pingAnswered = true

    /// Starts the heartbeat, and on Apple platforms the crash, stderr and memory-pressure recorders. Once per process.
    private static func startWatching() {
        guard heartbeat == nil else { return }
        #if canImport(Darwin)
        installCrashRecorders()
        teeStandardError()
        let pressure = DispatchSource.makeMemoryPressureSource(eventMask: [.warning, .critical], queue: heartbeatQueue)
        pressure.setEventHandler {
            log("⚠ system memory pressure: \(pressure.data.contains(.critical) ? "critical" : "warning")")
        }
        pressure.resume()
        memoryPressure = pressure
        #endif
        lastCPU = cpuSeconds()
        let timer = DispatchSource.makeTimerSource(queue: heartbeatQueue)
        timer.schedule(deadline: .now() + heartbeatInterval, repeating: heartbeatInterval)
        timer.setEventHandler { beat() }
        timer.resume()
        heartbeat = timer
    }

    /// Every 2 s: while a step runs, logs its progress with CPU and memory; at any time, logs the
    /// main thread going 2 s or more without running a queued block, which is what a freeze is.
    private static func beat() {
        let now = Date()
        let cpu = cpuSeconds()
        let busy = Int((cpu - lastCPU) / heartbeatInterval * 100)
        lastCPU = cpu
        lock.lock()
        let step = currentStep
        var stalled: TimeInterval = 0
        if pingAnswered {
            pingSentAt = now
            pingAnswered = false
            DispatchQueue.main.async {
                lock.lock()
                pingAnswered = true
                lock.unlock()
            }
        } else if let sent = pingSentAt {
            stalled = now.timeIntervalSince(sent)
        }
        lock.unlock()
        let during = step.map { " during \($0.step), \(Int(now.timeIntervalSince($0.startedAt))) s in" } ?? ""
        if stalled >= heartbeatInterval {
            log("⚠ main thread not responding for \(Int(stalled)) s\(during) · CPU \(busy)%")
        } else if let step {
            log("… \(step.step), \(Int(now.timeIntervalSince(step.startedAt))) s in · CPU \(busy)%")
        }
    }

    /// CPU time used by every thread of the app, in seconds; 100% in a log line is one core busy.
    /// `clock()` counts in microseconds on Apple platforms and Linux alike (POSIX fixes CLOCKS_PER_SEC).
    private static func cpuSeconds() -> Double {
        Double(clock()) / 1_000_000
    }

    /// The last crash or freeze line in a session log, without its timestamp; a crash line gets the
    /// Swift error message printed just before it ("Fatal error: Index out of range") appended.
    /// With `start`, lines logged before it are ignored, so a stall that came and went earlier in the
    /// session isn't blamed for the step that died. The signal handler's `CRASH:` line has no timestamp
    /// and always counts.
    private static func lastCause(inLog url: URL, since start: Date?) -> String? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let lines = text.split(separator: "\n")
        for index in lines.indices.reversed() {
            let line = lines[index]
            if let start, let stamp = line.split(separator: " ", maxSplits: 1).first,
               let logged = timestampFormatter.date(from: String(stamp)), logged < start {
                break
            }
            guard let range = line.range(of: "CRASH: ") ?? line.range(of: "main thread not responding") else { continue }
            let cause = String(line[range.lowerBound...])
            let fatal = lines[..<index].suffix(5).last { $0.contains("Fatal error") }
            return fatal.map { "\(cause) — \($0.trimmingCharacters(in: .whitespaces))" } ?? cause
        }
        return nil
    }

    #if canImport(Darwin)
    private static var memoryPressure: DispatchSourceMemoryPressure?
    /// The session log's descriptor, for the signal handler, which may not take locks or allocate.
    private static var crashFD: Int32 = -1
    private static var stderrReadFD: Int32 = -1
    private static let crashFrames = UnsafeMutablePointer<UnsafeMutableRawPointer?>.allocate(capacity: 128)
    private static let crashBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: 4096)

    /// Writes the crash into the session log, then lets the system crash the app as it would have,
    /// so visionOS still makes its own crash report.
    private static func installCrashRecorders() {
        // Statics are created on first use, which may not happen inside a signal handler.
        _ = (crashFrames, crashBuffer, crashFD, stderrReadFD)
        NSSetUncaughtExceptionHandler { exception in
            Diagnostics.log("CRASH: uncaught exception \(exception.name.rawValue): \(exception.reason ?? "no reason given")\n"
                + exception.callStackSymbols.joined(separator: "\n"))
        }
        for sig in [SIGABRT, SIGSEGV, SIGBUS, SIGILL, SIGTRAP, SIGFPE] {
            signal(sig) { Diagnostics.recordCrash(signal: $0) }
        }
    }

    /// Runs inside a signal handler: only `write`, `read`, `fcntl`, `backtrace` and static strings.
    private static func recordCrash(signal sig: Int32) {
        let fd = crashFD
        if fd >= 0 {
            // A Swift fatal error prints its message to stderr just before it traps; take it now,
            // before the stderr copier thread gets a chance.
            if stderrReadFD >= 0 {
                _ = fcntl(stderrReadFD, F_SETFL, O_NONBLOCK)
                while case let count = read(stderrReadFD, crashBuffer, 4096), count > 0 {
                    _ = write(fd, crashBuffer, count)
                }
            }
            writeRaw(fd, "\nCRASH: ")
            writeRaw(fd, describe(signal: sig))
            writeRaw(fd, "\nCrashed thread's stack:\n")
            backtrace_symbols_fd(crashFrames, backtrace(crashFrames, 128), fd)
        }
        signal(sig, SIG_DFL)
        raise(sig)
    }

    private static func writeRaw(_ fd: Int32, _ text: StaticString) {
        _ = write(fd, text.utf8Start, text.utf8CodeUnitCount)
    }

    private static func describe(signal sig: Int32) -> StaticString {
        switch sig {
        case SIGABRT: "SIGABRT, the app aborted itself (a failed check in Swift or a system framework)"
        case SIGSEGV: "SIGSEGV, bad memory access"
        case SIGBUS: "SIGBUS, bad memory access"
        case SIGILL: "SIGILL, illegal instruction"
        case SIGTRAP: "SIGTRAP, a Swift runtime error (force unwrap of nil, index out of range, fatalError)"
        case SIGFPE: "SIGFPE, arithmetic error"
        default: "unknown signal"
        }
    }

    /// Copies everything the app prints to stderr (Swift fatal error messages, framework warnings)
    /// into the session log, and still on to Xcode's console.
    private static func teeStandardError() {
        var fds: [Int32] = [0, 0]
        guard pipe(&fds) == 0 else { return }
        let original = dup(STDERR_FILENO)
        guard original >= 0, dup2(fds[1], STDERR_FILENO) >= 0 else { return }
        close(fds[1])
        stderrReadFD = fds[0]
        let reader = fds[0]
        Thread.detachNewThread {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let count = read(reader, &buffer, buffer.count)
                if count <= 0 { break }
                _ = write(original, buffer, count)
                lock.lock()
                try? handle?.write(contentsOf: Data(buffer[0..<count]))
                lock.unlock()
            }
        }
    }
    #else
    private static var crashFD: Int32 = -1
    #endif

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
        let names = sessionNames().sorted { launchOrder($0) > launchOrder($1) }
        let removed = Set(names.dropFirst(10))
        guard !removed.isEmpty else { return }
        for name in removed { try? FileManager.default.removeItem(at: root.appending(path: name)) }
        let kept = readSent().filter { !removed.contains($0) }
        try? Data(kept.map { $0 + "\n" }.joined().utf8).write(to: sentURL, options: .atomic)
    }

    private static func sessionNames() -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? [])
            .filter { $0.hasPrefix("session-") && $0.hasSuffix(".log") }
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
