//
//  sessionlog.swift
//  munki
//
//  Copyright 2026 The Munki Project. All rights reserved.
//
//  Licensed under the Apache License, Version 2.0 (the "License");
//  you may not use this file except in compliance with the License.
//  You may obtain a copy of the License at
//
//       https://www.apache.org/licenses/LICENSE-2.0
//
//  Unless required by applicable law or agreed to in writing, software
//  distributed under the License is distributed on an "AS IS" BASIS,
//  WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
//  See the License for the specific language governing permissions and
//  limitations under the License.

//  Structured, per-run session logs and machine-readable reports.
//
//  Every managedsoftwareupdate run is a session with its own directory:
//
//      <ManagedInstallDir>/Logs/YYYY-MM-DD/HHMM/
//          session.json   the run: type, timing, environment, summary, and
//                         each warning and error with the item that raised it
//          events.jsonl   one JSON record per install, removal, status check,
//                         warning and error
//          run.log        this run's lines from ManagedSoftwareUpdate.log
//          install.log    this run's lines from Install.log
//
//  <ManagedInstallDir>/reports/ is rewritten at the end of every run and
//  always describes the latest state:
//
//      sessions.json      session.json of the most recent sessions
//      events.json        events of the most recent sessions
//      items.json         one record per managed item with its outcome
//      run.log            the current run only
//
//  This is additive: ManagedInstallReport.plist and the existing logs are
//  written exactly as before. Setting the WriteSessionLogs preference to
//  false turns all of it off.

import Foundation
import SystemConfiguration

// MARK: - Records

/// A warning or error raised during the run, attributed to a managed item
/// when one was being processed at the time.
struct SessionProblem: Codable {
    var name: String?
    var version: String?
    var message: String
}

/// Counts for the run, written into session.json when the session ends.
struct SessionSummary: Codable {
    var totalActions = 0
    var installs = 0
    var updates = 0
    var removals = 0
    var successes = 0
    var failures = 0
    var warnings = 0
    var errors = 0
    var packagesHandled = [String]()
}

/// The contents of session.json.
struct SessionRecord: Codable {
    var sessionId: String
    var startTime: Date
    var endTime: Date?
    var runType: String
    /// running, completed, partial_failure, failed or aborted
    var status: String
    var durationSeconds: Int?
    var summary: SessionSummary
    var environment: [String: SessionJSONValue]
    var warningItems: [SessionProblem]
    var errorItems: [SessionProblem]
}

/// One line of events.jsonl.
struct SessionEvent: Codable {
    var eventId: String = ""
    var sessionId: String = ""
    var timestamp: Date = .init()
    var level: String = "INFO"
    /// install, status_check, warning or error
    var eventType: String
    var packageName: String?
    var packageVersion: String?
    /// install or uninstall, for install events
    var action: String = ""
    var status: String
    var message: String
    var error: String?
    var context: [String: SessionJSONValue]?
    var statusReason: String?
    var statusReasonCode: String?
    var detectionMethod: String?
    var installedVersion: String?
    var targetVersion: String?
}

/// One entry of reports/items.json.
struct SessionItemRecord: Codable {
    var id: String
    var itemName: String
    var displayName: String?
    /// managed_installs or managed_uninstalls
    var itemType: String
    /// Installed, Pending, Removed, Warning or Error
    var currentStatus: String
    var latestVersion: String
    var installedVersion: String?
    var lastSeenInSession: String
    var lastAttemptTime: String
    var lastAttemptStatus: String
    var lastUpdate: String
    var failureCount: Int
    var warningCount: Int
    var type: String = "munki"
    var lastError: String
    var lastWarning: String?
    var actionPerformed: String?
    /// The warning split into its parts, so they can be shown as separate
    /// messages; lastWarning holds them joined. Set for an item the
    /// install-loop guard is holding.
    var warningMessages: [String]?
    var installLoopDetected: Bool?
    var statusReason: String?
    var statusReasonCode: String?
    var detectionMethod: String?
}

/// A JSON scalar, so the session environment can hold mixed values.
enum SessionJSONValue: Codable, Equatable {
    case string(String)
    case int(Int)
    case bool(Bool)
    case double(Double)
    case null

    init(_ value: Any) {
        switch value {
        case let value as Bool: self = .bool(value)
        case let value as Int: self = .int(value)
        case let value as Double: self = .double(value)
        case let value as String: self = .string(value)
        default: self = .string(String(describing: value))
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int.self) {
            self = .int(value)
        } else if let value = try? container.decode(Double.self) {
            self = .double(value)
        } else {
            self = try .string(container.decode(String.self))
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case let .string(value): try container.encode(value)
        case let .int(value): try container.encode(value)
        case let .bool(value): try container.encode(value)
        case let .double(value): try container.encode(value)
        case .null: try container.encodeNil()
        }
    }
}

/// The managed item currently being processed, so that warnings and errors
/// raised by code with no item in scope are still attributed to it.
struct SessionItemContext {
    var name: String
    var version: String
    var displayName: String
}

// MARK: - SessionLog

/// Writes the session logs and reports for a managedsoftwareupdate run.
/// Until start() is called every method does nothing, so tools that only
/// share the logging code are unaffected.
final class SessionLog {
    static let shared = SessionLog()

    /// Version of the session.json schema, recorded as environment.log_version
    static let logVersion = "2.0"
    static let defaultRetentionDays = 30
    static let sessionsInReport = 100
    static let sessionsInEventsReport = 10
    static let eventsReportWindow: TimeInterval = 48 * 3600

    private let baseDirOverride: String?

    private(set) var sessionId = ""
    private(set) var sessionDir = ""
    private(set) var isActive = false

    private var record: SessionRecord?
    private var installLog: FileHandle?
    private var runLog: FileHandle?
    private var reportRunLog: FileHandle?
    private var eventsFile: FileHandle?
    private let lock = NSLock()
    private var contextStack = [SessionItemContext]()
    private var lastEventStamp = 0
    private var lastRecordWrite = Date.distantPast
    /// How many times session.json has been written (for the tests)
    private(set) var recordWriteCount = 0

    /// While a run has no more than this many warnings and errors,
    /// session.json is rewritten as each one is recorded
    static let problemsWrittenImmediately = 50
    /// Beyond that it is rewritten no more often than this, in seconds
    static let recordWriteInterval: TimeInterval = 1

    /// baseDir is the directory holding Logs/ and reports/. It defaults to
    /// the managed installs directory; tests pass a temporary directory.
    init(baseDir: String? = nil) {
        baseDirOverride = baseDir
    }

    var baseDir: String {
        baseDirOverride ?? managedInstallsDir()
    }

    var logsDir: String {
        (baseDir as NSString).appendingPathComponent("Logs")
    }

    var reportsDir: String {
        (baseDir as NSString).appendingPathComponent("reports")
    }

    // MARK: Item context

    /// The managed item whose processing is in progress, if any.
    var currentItem: SessionItemContext? {
        lock.lock()
        defer { lock.unlock() }
        return contextStack.last
    }

    /// Marks the start of processing for an item. Calls nest (an item's
    /// dependencies are processed inside it); balance each with endItem().
    func beginItem(name: String, version: String = "", displayName: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        contextStack.append(SessionItemContext(name: name, version: version, displayName: displayName ?? name))
    }

    /// Updates the innermost item once more is known about it.
    func updateItem(version: String? = nil, displayName: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        guard var item = contextStack.popLast() else { return }
        if let version {
            item.version = version
        }
        if let displayName {
            item.displayName = displayName
        }
        contextStack.append(item)
    }

    func endItem() {
        lock.lock()
        defer { lock.unlock() }
        _ = contextStack.popLast()
    }

    // MARK: Lifecycle

    /// Opens the session: removes expired sessions, closes any earlier
    /// session that never finished, then creates this session's directory,
    /// log files and initial session.json. Returns the session id.
    ///
    /// Returns an empty string, and leaves the session inactive, if session
    /// logs are turned off (WriteSessionLogs preference) or the session
    /// directory cannot be created; nothing is written in either case.
    @discardableResult
    func start(runType: String, metadata: [String: Any] = [:], enabled: Bool = SessionLog.sessionLogsEnabled()) -> String {
        lock.lock()
        defer { lock.unlock() }
        if isActive {
            return sessionId
        }
        let filemanager = FileManager.default
        let now = Date()
        // expired sessions are removed even when session logs are turned
        // off, so that turning them off does not leave old ones behind
        Self.pruneOldSessions(in: logsDir, now: now)
        guard enabled else {
            return ""
        }
        let dayName = Self.dayFormatter.string(from: now)
        let timeName = Self.timeFormatter.string(from: now)
        let dayDir = (logsDir as NSString).appendingPathComponent(dayName)
        // a second run in the same minute gets a _2 ... _9 suffix
        let candidates = [timeName] + (2 ... 9).map { "\(timeName)_\($0)" }
        guard let dirName = candidates.first(where: {
            !filemanager.fileExists(atPath: (dayDir as NSString).appendingPathComponent($0))
        }) else {
            // never write into the directory of another session
            return ""
        }
        let id = "\(dayName)-\(dirName)"
        let newSessionDir = (dayDir as NSString).appendingPathComponent(dirName)
        do {
            try filemanager.createDirectory(atPath: newSessionDir, withIntermediateDirectories: true)
        } catch {
            // read-only or full disk: carry on without a session
            return ""
        }
        try? filemanager.createDirectory(atPath: reportsDir, withIntermediateDirectories: true)

        let abandoned = Self.closeAbandonedSessions(in: logsDir, detectedBy: id)

        sessionId = id
        sessionDir = newSessionDir
        lastRecordWrite = .distantPast

        installLog = Self.openForAppend((sessionDir as NSString).appendingPathComponent("install.log"))
        runLog = Self.openForAppend((sessionDir as NSString).appendingPathComponent("run.log"))
        eventsFile = Self.openForAppend((sessionDir as NSString).appendingPathComponent("events.jsonl"))
        let reportRunLogPath = (reportsDir as NSString).appendingPathComponent("run.log")
        try? filemanager.removeItem(atPath: reportRunLogPath)
        reportRunLog = Self.openForAppend(reportRunLogPath)

        var environment = Self.environmentInfo()
        for (key, value) in metadata {
            environment[key] = SessionJSONValue(value)
        }
        record = SessionRecord(
            sessionId: id,
            startTime: now,
            endTime: nil,
            runType: runType,
            status: "running",
            durationSeconds: nil,
            summary: SessionSummary(),
            environment: environment,
            warningItems: [],
            errorItems: []
        )
        isActive = true
        writeSessionRecord()
        writeLine("INFO", "Session started: \(id)")
        writeLine("INFO", "Run type: \(runType)")
        for session in abandoned {
            writeLine("WARN", "Session \(session) never finished; closed it as aborted")
        }
        return id
    }

    /// Closes the session: finalizes session.json and rewrites reports/.
    /// report is the run report (the contents of ManagedInstallReport.plist);
    /// the summary and items.json are derived from it. Unless a status is
    /// given, the session is partial_failure if anything failed or any error
    /// was logged, and completed otherwise.
    func end(report: [String: Any] = [:], status: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        finish(report: report, status: status)
    }

    /// Closes the session for a run that stops early: as failed, or as
    /// aborted when the run was interrupted.
    func abandon(reason: String, interrupted: Bool = false) {
        lock.lock()
        defer { lock.unlock() }
        writeLine("ERROR", reason)
        if interrupted {
            record?.environment["aborted_reason"] = .string(reason)
        }
        finish(report: [:], status: interrupted ? "aborted" : "failed")
    }

    // MARK: Text logs

    /// Copies a line written to one of the standard logs into the session:
    /// ManagedSoftwareUpdate.log lines go to run.log and Install.log lines
    /// to install.log. Called from munkiLog().
    ///
    /// The text logs stay open once the session has ended, so that what is
    /// logged after the reports are written (the postflight script, the end
    /// of the run) still lands in run.log.
    func mirror(_ message: String, logFile: String) {
        lock.lock()
        defer { lock.unlock() }
        guard runLog != nil || installLog != nil else { return }
        let line = "[\(Self.lineFormatter.string(from: Date()))] \(message)\n"
        switch logFile {
        case "", MAIN_LOG_NAME:
            Self.append(line, to: runLog)
            Self.append(line, to: reportRunLog)
        case "Install.log":
            Self.append(line, to: installLog)
        default:
            break
        }
    }

    // MARK: Structured events

    func logEvent(_ event: SessionEvent) {
        lock.lock()
        defer { lock.unlock() }
        appendEvent(event)
    }

    /// Records a step of installing or removing an item.
    /// action: install | uninstall
    /// status: started | completed | failed
    func logInstall(
        name: String,
        version: String,
        action: String,
        status: String,
        message: String,
        error: String? = nil,
        statusReason: String? = nil,
        statusReasonCode: String? = nil,
        detectionMethod: String? = nil,
        installedVersion: String? = nil
    ) {
        var event = SessionEvent(eventType: "install", status: status, message: message)
        event.level = switch status {
        case "failed": "ERROR"
        case "completed": "INFO"
        default: "DEBUG"
        }
        event.packageName = name
        event.packageVersion = version
        event.action = action
        event.error = error
        event.statusReason = statusReason
        event.statusReasonCode = statusReasonCode
        event.detectionMethod = detectionMethod
        event.installedVersion = installedVersion
        event.targetVersion = version
        logEvent(event)
    }

    /// Records that the install (or removal) of an item is starting.
    func logInstallStarted(name: String, version: String, uninstall: Bool = false, message: String) {
        logInstall(
            name: name, version: version, action: uninstall ? "uninstall" : "install",
            status: "started", message: message
        )
    }

    /// Records the result of installing (or removing) an item, given the
    /// exit code of the attempt.
    func logInstallResult(name: String, version: String, uninstall: Bool = false, message: String, retcode: Int) {
        let succeeded = retcode == 0
        let successReasonCode = uninstall ? "uninstall_confirmed" : "install_completed"
        let reason = uninstall ? "Removal" : "Installation"
        logInstall(
            name: name, version: version, action: uninstall ? "uninstall" : "install",
            status: succeeded ? "completed" : "failed",
            message: message,
            error: succeeded ? nil : "return code \(retcode)",
            statusReason: succeeded ? "\(reason) completed successfully" : "\(reason) returned \(retcode)",
            statusReasonCode: succeeded ? successReasonCode : "check_failed",
            detectionMethod: "none",
            installedVersion: succeeded && !uninstall ? version : nil
        )
    }

    /// Records the outcome of deciding whether an item needs action.
    /// status: installed | pending | deferred | suppressed
    func logStatusCheck(
        name: String,
        version: String,
        status: String,
        statusReason: String,
        statusReasonCode: String,
        detectionMethod: String,
        installedVersion: String? = nil,
        needsAction: Bool = false
    ) {
        var event = SessionEvent(eventType: "status_check", status: status, message: statusReason)
        event.level = "DEBUG"
        event.packageName = name
        event.packageVersion = version
        event.statusReason = statusReason
        event.statusReasonCode = statusReasonCode
        event.detectionMethod = detectionMethod
        event.installedVersion = installedVersion
        event.targetVersion = version
        event.context = ["needs_action": .bool(needsAction)]
        logEvent(event)
    }

    /// Records a warning or error, attributed to the item being processed
    /// if there is one. Called from DisplayAndLog, so every warning and
    /// error that reaches the run report is covered.
    func recordProblem(isError: Bool, message: String) {
        lock.lock()
        defer { lock.unlock() }
        guard isActive, record != nil else { return }
        let item = contextStack.last
        let problem = SessionProblem(
            name: item?.name,
            version: item.flatMap { $0.version.isEmpty ? nil : $0.version },
            message: message
        )
        if isError {
            record?.errorItems.append(problem)
        } else {
            record?.warningItems.append(problem)
        }
        // keep session.json current, so that a run that never finishes
        // still shows the problems it had. Each write encodes every problem
        // so far, so a run with a great many of them is written less often;
        // events.jsonl below always has them all.
        let problemCount = (record?.warningItems.count ?? 0) + (record?.errorItems.count ?? 0)
        if problemCount <= Self.problemsWrittenImmediately ||
            Date().timeIntervalSince(lastRecordWrite) >= Self.recordWriteInterval
        {
            writeSessionRecord()
        }
        var event = SessionEvent(
            eventType: isError ? "error" : "warning",
            status: isError ? "error" : "warning",
            message: message
        )
        event.level = isError ? "ERROR" : "WARN"
        event.packageName = problem.name
        event.packageVersion = problem.version
        appendEvent(event)
    }

    // MARK: Private

    private func finish(report: [String: Any], status: String?) {
        guard isActive, var record else { return }
        let now = Date()
        var summary = Self.summary(from: report)
        summary.warnings = record.warningItems.count
        summary.errors = record.errorItems.count
        record.summary = summary
        record.endTime = now
        record.durationSeconds = Int(now.timeIntervalSince(record.startTime))
        if let status {
            record.status = status
        } else if summary.failures > 0 || summary.errors > 0 {
            record.status = "partial_failure"
        } else {
            record.status = "completed"
        }
        self.record = record
        writeSessionRecord()
        writeLine("INFO", "Session ended: \(record.status) (\(record.durationSeconds ?? 0)s)")
        writeReports(report: report)
        // the text logs are left open for mirror(); see there
        try? eventsFile?.close()
        eventsFile = nil
        contextStack = []
        isActive = false
    }

    private func writeLine(_ level: String, _ message: String) {
        guard isActive else { return }
        let paddedLevel = level.padding(toLength: 5, withPad: " ", startingAt: 0)
        let line = "[\(Self.lineFormatter.string(from: Date()))] \(paddedLevel) \(message)\n"
        Self.append(line, to: runLog)
        Self.append(line, to: reportRunLog)
    }

    private func appendEvent(_ event: SessionEvent) {
        guard isActive else { return }
        var event = event
        if event.sessionId.isEmpty {
            event.sessionId = sessionId
        }
        if event.eventId.isEmpty {
            // microseconds since 1970, nudged if needed to keep the ids unique
            lastEventStamp = max(Int(event.timestamp.timeIntervalSince1970 * 1_000_000), lastEventStamp + 1)
            event.eventId = "\(sessionId)-\(lastEventStamp)"
        }
        guard let data = try? Self.compactEncoder.encode(event),
              var line = String(data: data, encoding: .utf8)
        else {
            return
        }
        line.append("\n")
        Self.append(line, to: eventsFile)
    }

    private func writeSessionRecord() {
        guard let record else { return }
        Self.write(record, to: (sessionDir as NSString).appendingPathComponent("session.json"))
        lastRecordWrite = Date()
        recordWriteCount += 1
    }

    /// Rewrites reports/ from the sessions on disk and this run's report
    private func writeReports(report: [String: Any]) {
        let sessionDirs = Self.allSessionDirs(logsDir: logsDir)

        let sessions = sessionDirs.prefix(Self.sessionsInReport).compactMap { Self.readSessionRecord(in: $0) }
        Self.write(sessions, to: (reportsDir as NSString).appendingPathComponent("sessions.json"))

        let cutoff = Date().addingTimeInterval(-Self.eventsReportWindow)
        var events = [SessionEvent]()
        for dir in sessionDirs.prefix(Self.sessionsInEventsReport) {
            events += Self.readEvents(in: dir).filter { $0.timestamp >= cutoff }
        }
        Self.write(events, to: (reportsDir as NSString).appendingPathComponent("events.json"))

        var items = Self.buildItems(from: report, session: record)
        if !items.isEmpty {
            let itemsPath = (reportsDir as NSString).appendingPathComponent("items.json")
            if report["ManagedInstalls"] == nil,
               let data = FileManager.default.contents(atPath: itemsPath),
               let earlier = try? Self.decoder.decode([SessionItemRecord].self, from: data)
            {
                // a run that did not check for updates only knows about the
                // items it installed or removed; keep the rest as they were
                items = Self.mergeItems(items, into: earlier)
            }
            Self.write(items, to: itemsPath)
        }
    }
}

// MARK: - Reports

extension SessionLog {
    /// Derives the run summary from the run report (ItemsToInstall,
    /// ItemsToRemove, InstallResults, RemovalResults and ManagedInstalls).
    static func summary(from report: [String: Any]) -> SessionSummary {
        var summary = SessionSummary()
        let toInstall = report["ItemsToInstall"] as? [[String: Any]] ?? []
        let toRemove = report["ItemsToRemove"] as? [[String: Any]] ?? []
        summary.installs = toInstall.filter { ($0["installed_version"] as? String ?? "").isEmpty }.count
        summary.updates = toInstall.count - summary.installs
        summary.removals = toRemove.count
        summary.totalActions = toInstall.count + toRemove.count
        let results = (report["InstallResults"] as? [[String: Any]] ?? []) +
            (report["RemovalResults"] as? [[String: Any]] ?? [])
        summary.successes = results.filter { ($0["status"] as? Int ?? -1) == 0 }.count
        summary.failures = results.count - summary.successes
        var names = [String]()
        for entry in (report["ManagedInstalls"] as? [[String: Any]] ?? []) + toRemove {
            if let name = entry["name"] as? String, !name.isEmpty, !names.contains(name) {
                names.append(name)
            }
        }
        summary.packagesHandled = names
        return summary
    }

    /// Builds items.json from the run report: one record per managed item,
    /// carrying what happened to it this run and any warning or error the
    /// session attributed to it. Items the install-loop guard is holding
    /// (the report's LoopSuppressed array) are included for as long as the
    /// hold lasts, whether or not this run touched them.
    static func buildItems(from report: [String: Any], session: SessionRecord?) -> [SessionItemRecord] {
        let sessionId = session?.sessionId ?? ""
        let now = isoTimestamp(Date())
        var records = [String: SessionItemRecord]()
        var order = [String]()

        func record(for name: String, version: String, displayName: String?, itemType: String) -> SessionItemRecord {
            if let existing = records[name] {
                return existing
            }
            order.append(name)
            return SessionItemRecord(
                id: name.lowercased().replacingOccurrences(of: " ", with: ""),
                itemName: name,
                displayName: displayName,
                itemType: itemType,
                currentStatus: "Installed",
                latestVersion: version,
                installedVersion: nil,
                lastSeenInSession: "",
                lastAttemptTime: now,
                lastAttemptStatus: "Installed",
                lastUpdate: now,
                failureCount: 0,
                warningCount: 0,
                lastError: "",
                lastWarning: nil,
                actionPerformed: nil
            )
        }

        func entries(_ key: String) -> [(name: String, entry: [String: Any])] {
            (report[key] as? [[String: Any]] ?? []).compactMap { entry in
                guard let name = entry["name"] as? String, !name.isEmpty else { return nil }
                return (name, entry)
            }
        }

        for (name, entry) in entries("ManagedInstalls") {
            var item = record(
                for: name,
                version: entry["version_to_install"] as? String ?? entry["installed_version"] as? String ?? "",
                displayName: entry["display_name"] as? String,
                itemType: "managed_installs"
            )
            if !(entry["installed"] as? Bool ?? true) {
                item.currentStatus = "Pending"
                item.lastAttemptStatus = "Pending"
            }
            if let installedVersion = entry["installed_version"] as? String, !installedVersion.isEmpty {
                item.installedVersion = installedVersion
            }
            records[name] = item
        }
        for (name, entry) in entries("ItemsToRemove") {
            var item = record(
                for: name,
                version: entry["installed_version"] as? String ?? "",
                displayName: entry["display_name"] as? String,
                itemType: "managed_uninstalls"
            )
            item.currentStatus = "Pending"
            item.lastAttemptStatus = "Pending"
            records[name] = item
        }
        for (name, entry) in entries("InstallResults") {
            var item = record(
                for: name,
                version: entry["version"] as? String ?? "",
                displayName: entry["display_name"] as? String,
                itemType: "managed_installs"
            )
            let status = entry["status"] as? Int ?? -1
            item.actionPerformed = "install"
            item.lastSeenInSession = sessionId
            if let time = entry["time"] as? Date {
                item.lastAttemptTime = isoTimestamp(time)
            }
            if status == 0 {
                item.currentStatus = "Installed"
                item.installedVersion = entry["version"] as? String
            } else {
                item.currentStatus = "Error"
                item.failureCount += 1
                item.lastError = "Install failed with return code \(status)"
            }
            item.lastAttemptStatus = item.currentStatus
            records[name] = item
        }
        for (name, entry) in entries("RemovalResults") {
            var item = record(
                for: name,
                version: entry["version"] as? String ?? "",
                displayName: entry["display_name"] as? String,
                itemType: "managed_uninstalls"
            )
            let status = entry["status"] as? Int ?? -1
            item.actionPerformed = "remove"
            item.lastSeenInSession = sessionId
            if let time = entry["time"] as? Date {
                item.lastAttemptTime = isoTimestamp(time)
            }
            if status == 0 {
                item.currentStatus = "Removed"
            } else {
                item.currentStatus = "Error"
                item.failureCount += 1
                item.lastError = "Removal failed with return code \(status)"
            }
            item.lastAttemptStatus = item.currentStatus
            records[name] = item
        }
        for problem in session?.errorItems ?? [] {
            guard let name = problem.name, var item = records[name] else { continue }
            if item.lastError.isEmpty {
                item.lastError = problem.message
            }
            if item.actionPerformed == nil {
                item.currentStatus = "Error"
                item.lastAttemptStatus = "Error"
                item.failureCount += 1
                item.lastSeenInSession = sessionId
            }
            records[name] = item
        }
        for problem in session?.warningItems ?? [] {
            guard let name = problem.name, var item = records[name] else { continue }
            item.warningCount += 1
            if item.lastWarning == nil {
                item.lastWarning = problem.message
            }
            if item.currentStatus == "Installed" || item.currentStatus == "Pending" {
                item.currentStatus = "Warning"
                item.lastAttemptStatus = "Warning"
                item.lastSeenInSession = sessionId
            }
            records[name] = item
        }
        for entry in report["LoopSuppressed"] as? [[String: Any]] ?? [] {
            guard let name = entry["package_name"] as? String, !name.isEmpty else { continue }
            let reason = entry["reason"] as? String ?? ""
            var item = records[name] ?? record(
                for: name,
                version: entry["version"] as? String ?? "",
                displayName: nil,
                itemType: "managed_installs"
            )
            item.detectionMethod = "none"
            if entry["pending_restart"] as? Bool ?? false {
                item.currentStatus = "Pending"
                item.lastAttemptStatus = "Pending"
                item.actionPerformed = "restart_deferred"
                item.statusReasonCode = "pending_reboot"
                item.statusReason = reason
                item.installLoopDetected = false
            } else {
                let parts = [reason] + ((entry["cause"] as? String).map { [$0] } ?? [])
                item.currentStatus = "Warning"
                item.lastAttemptStatus = "Warning"
                item.actionPerformed = "loop_suppressed"
                item.statusReasonCode = "loop_suppressed"
                item.warningMessages = parts
                item.lastWarning = parts.joined(separator: "\n")
                item.statusReason = item.lastWarning
                item.installLoopDetected = true
                if item.warningCount == 0 {
                    item.warningCount = 1
                }
            }
            if item.lastSeenInSession.isEmpty {
                item.lastSeenInSession = sessionId
            }
            records[name] = item
        }
        return order.compactMap { records[$0] }
    }

    /// Returns the earlier records with each one replaced by its newer
    /// record, if there is one, followed by the records of any new items.
    static func mergeItems(_ items: [SessionItemRecord], into earlier: [SessionItemRecord]) -> [SessionItemRecord] {
        var newer = [String: SessionItemRecord]()
        for item in items {
            newer[item.itemName] = item
        }
        let earlierNames = Set(earlier.map(\.itemName))
        return earlier.map { newer[$0.itemName] ?? $0 } + items.filter { !earlierNames.contains($0.itemName) }
    }
}

// MARK: - Sessions on disk

extension SessionLog {
    /// Every session directory under logsDir, newest first.
    static func allSessionDirs(logsDir: String) -> [String] {
        let filemanager = FileManager.default
        guard let days = try? filemanager.contentsOfDirectory(atPath: logsDir) else { return [] }
        var sessionDirs = [String]()
        for day in days.filter(isDayDirectory).sorted(by: >) {
            let dayPath = (logsDir as NSString).appendingPathComponent(day)
            guard isRealDirectory(dayPath),
                  let times = try? filemanager.contentsOfDirectory(atPath: dayPath)
            else {
                continue
            }
            for time in times.filter(isTimeDirectory).sorted(by: >) {
                let sessionDir = (dayPath as NSString).appendingPathComponent(time)
                if isRealDirectory(sessionDir) {
                    sessionDirs.append(sessionDir)
                }
            }
        }
        return sessionDirs
    }

    /// True for a name of the exact form YYYY-MM-DD that is a real date
    static func isDayDirectory(_ name: String) -> Bool {
        let characters = Array(name.utf8)
        guard characters.count == 10 else { return false }
        for (index, character) in characters.enumerated() {
            let isDigit = character >= UInt8(ascii: "0") && character <= UInt8(ascii: "9")
            if [4, 7].contains(index) ? character != UInt8(ascii: "-") : !isDigit {
                return false
            }
        }
        guard let date = dayFormatter.date(from: name) else { return false }
        return dayFormatter.string(from: date) == name
    }

    /// True if path is a directory itself, and not a link to one
    static func isRealDirectory(_ path: String) -> Bool {
        var info = stat()
        return lstat(path, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR
    }

    static func isTimeDirectory(_ name: String) -> Bool {
        let parts = name.split(separator: "_", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts[0].utf8.count == 4,
              parts[0].utf8.allSatisfy({ $0 >= UInt8(ascii: "0") && $0 <= UInt8(ascii: "9") }),
              let time = Int(parts[0]),
              time / 100 < 24,
              time % 100 < 60
        else {
            return false
        }
        if parts.count == 2 {
            return parts[1].utf8.count == 1 && Int(parts[1]) != nil
        }
        return true
    }

    /// How many days of sessions to keep (SessionLogRetentionDays preference)
    static func retentionDays() -> Int {
        return max(intPref("SessionLogRetentionDays") ?? defaultRetentionDays, 1)
    }

    /// Whether session logs are written at all (WriteSessionLogs preference)
    static func sessionLogsEnabled() -> Bool {
        return boolPref("WriteSessionLogs") ?? true
    }

    /// Removes the session directories of days older than the retention
    /// period. Only session directories (YYYY-MM-DD/HHMM, as created by
    /// start()) are removed, and a day directory only once it is empty, so
    /// nothing else in logsDir is ever touched. Links are not followed.
    static func pruneOldSessions(in logsDir: String, olderThanDays days: Int = retentionDays(), now: Date = Date()) {
        let filemanager = FileManager.default
        guard let entries = try? filemanager.contentsOfDirectory(atPath: logsDir),
              let cutoff = Calendar.current.date(byAdding: .day, value: -days, to: now)
        else {
            return
        }
        for entry in entries where isDayDirectory(entry) {
            let dayPath = (logsDir as NSString).appendingPathComponent(entry)
            guard let day = dayFormatter.date(from: entry), day < cutoff,
                  isRealDirectory(dayPath),
                  let times = try? filemanager.contentsOfDirectory(atPath: dayPath)
            else {
                continue
            }
            for time in times where isTimeDirectory(time) {
                let sessionDir = (dayPath as NSString).appendingPathComponent(time)
                if isRealDirectory(sessionDir) {
                    try? filemanager.removeItem(atPath: sessionDir)
                }
            }
            // fails, as it should, if anything else is left in there
            _ = rmdir(dayPath)
        }
    }

    /// A run that is killed, or cut short when the machine sleeps or shuts
    /// down, never closes its session, which would otherwise read as
    /// "running" forever. This closes each such session whose process is
    /// gone as "aborted", ending when it last logged anything, and returns
    /// the ids of the sessions it closed.
    @discardableResult
    static func closeAbandonedSessions(
        in logsDir: String,
        detectedBy sessionId: String,
        isRunning: (_ pid: Int32, _ startedBy: Date) -> Bool = processIsRunning
    ) -> [String] {
        var closed = [String]()
        for dir in allSessionDirs(logsDir: logsDir).prefix(sessionsInReport) {
            guard var session = readSessionRecord(in: dir), session.status == "running" else { continue }
            if case let .int(pid)? = session.environment["process_id"],
               let pid = Int32(exactly: pid),
               isRunning(pid, session.startTime)
            {
                continue
            }
            let runLog = (dir as NSString).appendingPathComponent("run.log")
            let lastLogged = (try? FileManager.default.attributesOfItem(atPath: runLog))?[.modificationDate] as? Date
            let endTime = max(lastLogged ?? session.startTime, session.startTime)
            var reason = "Session did not finish"
            if let item = readEvents(in: dir).last?.packageName {
                reason += "; last event was for \(item)"
            }
            session.status = "aborted"
            session.endTime = endTime
            session.durationSeconds = Int(endTime.timeIntervalSince(session.startTime))
            session.summary.warnings = session.warningItems.count
            session.summary.errors = session.errorItems.count
            session.environment["aborted_reason"] = .string(reason)
            session.environment["aborted_detected_by"] = .string(sessionId)
            write(session, to: (dir as NSString).appendingPathComponent("session.json"))
            closed.append(session.sessionId)
        }
        return closed
    }

    /// True if pid is a running process that started no later than date.
    /// (A process that started later is another one reusing the pid.)
    static func processIsRunning(pid: Int32, startedBy date: Date) -> Bool {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else {
            return false
        }
        let started = info.kp_proc.p_starttime
        let startTime = Date(timeIntervalSince1970: Double(started.tv_sec) + Double(started.tv_usec) / 1_000_000)
        return startTime <= date
    }

    static func readSessionRecord(in sessionDir: String) -> SessionRecord? {
        let path = (sessionDir as NSString).appendingPathComponent("session.json")
        guard let data = FileManager.default.contents(atPath: path) else { return nil }
        return try? decoder.decode(SessionRecord.self, from: data)
    }

    static func readEvents(in sessionDir: String) -> [SessionEvent] {
        let path = (sessionDir as NSString).appendingPathComponent("events.jsonl")
        guard let data = FileManager.default.contents(atPath: path),
              let text = String(data: data, encoding: .utf8)
        else {
            return []
        }
        return text.split(separator: "\n").compactMap {
            try? decoder.decode(SessionEvent.self, from: Data($0.utf8))
        }
    }
}

// MARK: - Helpers

extension SessionLog {
    static func environmentInfo() -> [String: SessionJSONValue] {
        var systemInfo = utsname()
        uname(&systemInfo)
        let architecture = withUnsafePointer(to: &systemInfo.machine) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) { String(cString: $0) }
        }
        let hostname = withUnsafePointer(to: &systemInfo.nodename) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(_SYS_NAMELEN)) { String(cString: $0) }
        }
        let osVersion = ProcessInfo.processInfo.operatingSystemVersion
        var info: [String: SessionJSONValue] = [
            "hostname": .string(hostname),
            "user": .string(SCDynamicStoreCopyConsoleUser(nil, nil, nil) as String? ?? ""),
            "os_version": .string("\(osVersion.majorVersion).\(osVersion.minorVersion).\(osVersion.patchVersion)"),
            "architecture": .string(architecture),
            "process_id": .int(Int(ProcessInfo.processInfo.processIdentifier)),
            "log_version": .string(logVersion),
        ]
        if let clientIdentifier = stringPref("ClientIdentifier"), !clientIdentifier.isEmpty {
            info["client_identifier"] = .string(clientIdentifier)
        }
        return info
    }

    static func isoTimestamp(_ date: Date) -> String {
        return recordDateFormatter.string(from: date)
    }

    private static func openForAppend(_ path: String) -> FileHandle? {
        if !FileManager.default.fileExists(atPath: path) {
            FileManager.default.createFile(atPath: path, contents: nil)
        }
        guard let handle = FileHandle(forWritingAtPath: path) else { return nil }
        _ = try? handle.seekToEnd()
        return handle
    }

    private static func append(_ line: String, to handle: FileHandle?) {
        try? handle?.write(contentsOf: Data(line.utf8))
    }

    private static func write(_ value: some Encodable, to path: String) {
        guard let data = try? prettyEncoder.encode(value) else { return }
        try? data.write(to: URL(fileURLWithPath: path), options: .atomic)
    }

    static let dayFormatter = fixedFormatter("yyyy-MM-dd")
    static let timeFormatter = fixedFormatter("HHmm")
    static let lineFormatter = fixedFormatter("yyyy-MM-dd HH:mm:ss")

    private static func fixedFormatter(_ format: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = format
        return formatter
    }

    /// Dates in the JSON files are ISO 8601 with the local UTC offset
    static let recordDateFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone.current
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()

    private static func makeEncoder(_ formatting: JSONEncoder.OutputFormatting) -> JSONEncoder {
        let jsonEncoder = JSONEncoder()
        jsonEncoder.keyEncodingStrategy = .convertToSnakeCase
        jsonEncoder.outputFormatting = formatting
        jsonEncoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(recordDateFormatter.string(from: date))
        }
        return jsonEncoder
    }

    static let prettyEncoder = makeEncoder([.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    static let compactEncoder = makeEncoder([.sortedKeys, .withoutEscapingSlashes])

    static let decoder: JSONDecoder = {
        let jsonDecoder = JSONDecoder()
        jsonDecoder.keyDecodingStrategy = .convertFromSnakeCase
        jsonDecoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            if let date = recordDateFormatter.date(from: string) ?? ISO8601DateFormatter().date(from: string) {
                return date
            }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unrecognized date \(string)")
        }
        return jsonDecoder
    }()
}
