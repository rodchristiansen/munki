//
//  sessionlogTests.swift
//  munkiCLItesting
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

import Foundation
import Testing

/// A temporary directory standing in for the managed installs directory
private struct TestRoot {
    let path: String

    init() throws {
        path = (NSTemporaryDirectory() as NSString).appendingPathComponent("sessionlog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(atPath: path)
    }

    var logsDir: String {
        "\(path)/Logs"
    }

    func json(_ relativePath: String) throws -> Any {
        let data = try #require(FileManager.default.contents(atPath: "\(path)/\(relativePath)"))
        return try JSONSerialization.jsonObject(with: data)
    }

    func lines(_ relativePath: String) throws -> [String] {
        try String(contentsOfFile: "\(path)/\(relativePath)", encoding: .utf8)
            .split(separator: "\n").map(String.init)
    }
}

private func jsonObject(_ line: String) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any])
}

struct SessionLogTests {
    @Test func sessionDirectoryIsNestedByDayAndTime() throws {
        let root = try TestRoot()
        defer { root.remove() }
        let log = SessionLog(baseDir: root.path)
        let id = log.start(runType: "auto", metadata: ["check_only": true, "verbosity": 2])
        #expect(id.count == 15)
        #expect(log.sessionId == id)
        #expect(log.sessionDir == "\(root.logsDir)/\(id.prefix(10))/\(id.suffix(4))")
        for name in ["session.json", "events.jsonl", "install.log", "run.log"] {
            #expect(FileManager.default.fileExists(atPath: "\(log.sessionDir)/\(name)"), "\(name) missing")
        }
        #expect(FileManager.default.fileExists(atPath: "\(root.path)/reports/run.log"))

        let relativeDir = String(log.sessionDir.dropFirst(root.path.count + 1))
        let session = try #require(try root.json("\(relativeDir)/session.json") as? [String: Any])
        #expect(session["session_id"] as? String == id)
        #expect(session["run_type"] as? String == "auto")
        #expect(session["status"] as? String == "running")
        #expect(session["end_time"] == nil)
        let environment = try #require(session["environment"] as? [String: Any])
        #expect(environment["process_id"] as? Int == Int(ProcessInfo.processInfo.processIdentifier))
        #expect(environment["check_only"] as? Bool == true)
        #expect(environment["verbosity"] as? Int == 2)
        #expect(environment["log_version"] as? String == SessionLog.logVersion)
        log.end()
    }

    @Test func nothingIsWrittenBeforeTheSessionStarts() throws {
        let root = try TestRoot()
        defer { root.remove() }
        let log = SessionLog(baseDir: root.path)
        log.mirror("a line", logFile: "")
        log.recordProblem(isError: true, message: "an error")
        log.logInstallStarted(name: "Foo", version: "1.0", message: "Installing Foo")
        log.end()
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }

    @Test func logLinesAreMirroredByLogFile() throws {
        let root = try TestRoot()
        defer { root.remove() }
        let log = SessionLog(baseDir: root.path)
        log.start(runType: "auto")
        let relativeDir = String(log.sessionDir.dropFirst(root.path.count + 1))
        log.mirror("main log line", logFile: "")
        log.mirror("named main log line", logFile: MAIN_LOG_NAME)
        log.mirror("install log line", logFile: "Install.log")
        log.mirror("WARNING: duplicated elsewhere", logFile: "warnings.log")
        log.end()

        let runLog = try root.lines("\(relativeDir)/run.log")
        #expect(runLog.contains { $0.hasSuffix("] main log line") })
        #expect(runLog.contains { $0.hasSuffix("] named main log line") })
        #expect(!runLog.contains { $0.contains("install log line") || $0.contains("duplicated elsewhere") })
        #expect(runLog.first?.contains("Session started: \(log.sessionId)") == true)
        #expect(runLog.last?.contains("Session ended: completed") == true)
        #expect(try root.lines("reports/run.log") == runLog)
        let installLog = try root.lines("\(relativeDir)/install.log")
        #expect(installLog.count == 1)
        #expect(installLog[0].hasSuffix("] install log line"))
    }

    @Test func problemsAreAttributedToTheCurrentItem() throws {
        let root = try TestRoot()
        defer { root.remove() }
        let log = SessionLog(baseDir: root.path)
        log.start(runType: "auto")
        let relativeDir = String(log.sessionDir.dropFirst(root.path.count + 1))
        log.beginItem(name: "Firefox")
        log.updateItem(version: "140.0", displayName: "Mozilla Firefox")
        #expect(log.currentItem?.displayName == "Mozilla Firefox")
        log.recordProblem(isError: false, message: "Postinstall script for Firefox returned 1")
        log.endItem()
        #expect(log.currentItem == nil)
        log.recordProblem(isError: true, message: "Could not download catalog production")

        // problems are on disk before the session ends
        var session = try #require(try root.json("\(relativeDir)/session.json") as? [String: Any])
        #expect(session["status"] as? String == "running")
        #expect((session["warning_items"] as? [Any])?.count == 1)

        log.end()
        session = try #require(try root.json("\(relativeDir)/session.json") as? [String: Any])
        let warnings = try #require(session["warning_items"] as? [[String: Any]])
        #expect(warnings.count == 1)
        #expect(warnings[0]["name"] as? String == "Firefox")
        #expect(warnings[0]["version"] as? String == "140.0")
        #expect(warnings[0]["message"] as? String == "Postinstall script for Firefox returned 1")
        let errors = try #require(session["error_items"] as? [[String: Any]])
        #expect(errors.count == 1)
        #expect(errors[0]["name"] == nil)
        let summary = try #require(session["summary"] as? [String: Any])
        #expect(summary["warnings"] as? Int == 1)
        #expect(summary["errors"] as? Int == 1)
        // an error makes the run a partial failure even if nothing failed to install
        #expect(session["status"] as? String == "partial_failure")
        #expect(session["end_time"] is String)
        #expect(session["duration_seconds"] is Int)

        let events = try root.lines("\(relativeDir)/events.jsonl").map(jsonObject)
        #expect(events.count == 2)
        #expect(events[0]["event_type"] as? String == "warning")
        #expect(events[0]["level"] as? String == "WARN")
        #expect(events[0]["package_name"] as? String == "Firefox")
        #expect(events[0]["package_version"] as? String == "140.0")
        #expect(events[0]["session_id"] as? String == log.sessionId)
        #expect(events[1]["event_type"] as? String == "error")
        #expect(events[1]["package_name"] == nil)
    }

    @Test func installAndStatusCheckEventsAreWritten() throws {
        let root = try TestRoot()
        defer { root.remove() }
        let log = SessionLog(baseDir: root.path)
        log.start(runType: "manualcheck")
        let relativeDir = String(log.sessionDir.dropFirst(root.path.count + 1))
        log.logStatusCheck(
            name: "Slack", version: "4.40", status: "pending", statusReason: "Slack-4.40 is not installed",
            statusReasonCode: "not_installed", detectionMethod: "installs_array", needsAction: true
        )
        log.logInstallStarted(name: "Slack", version: "4.40", message: "Installing Slack")
        log.logInstallResult(name: "Slack", version: "4.40", message: "Install of Slack-4.40: SUCCESSFUL", retcode: 0)
        log.logInstallStarted(name: "Zoom", version: "6.0", uninstall: true, message: "Removing Zoom")
        log.logInstallResult(
            name: "Zoom", version: "6.0", uninstall: true,
            message: "Removal of Zoom: FAILED with return code: 2", retcode: 2
        )
        log.end()

        let events = try root.lines("\(relativeDir)/events.jsonl").map(jsonObject)
        #expect(events.count == 5)
        #expect(Set(events.compactMap { $0["event_id"] as? String }).count == 5)
        #expect(events[0]["event_type"] as? String == "status_check")
        #expect(events[0]["status"] as? String == "pending")
        #expect(events[0]["status_reason_code"] as? String == "not_installed")
        #expect(events[0]["detection_method"] as? String == "installs_array")
        #expect((events[0]["context"] as? [String: Any])?["needs_action"] as? Bool == true)
        #expect(events[1]["event_type"] as? String == "install")
        #expect(events[1]["action"] as? String == "install")
        #expect(events[1]["status"] as? String == "started")
        #expect(events[1]["level"] as? String == "DEBUG")
        #expect(events[1]["target_version"] as? String == "4.40")
        #expect(events[2]["status"] as? String == "completed")
        #expect(events[2]["level"] as? String == "INFO")
        #expect(events[2]["status_reason_code"] as? String == "install_completed")
        #expect(events[2]["installed_version"] as? String == "4.40")
        #expect(events[3]["action"] as? String == "uninstall")
        #expect(events[4]["status"] as? String == "failed")
        #expect(events[4]["level"] as? String == "ERROR")
        #expect(events[4]["error"] as? String == "return code 2")
        #expect(events[4]["status_reason_code"] as? String == "check_failed")

        let sessions = try #require(try root.json("reports/sessions.json") as? [[String: Any]])
        #expect(sessions.count == 1)
        #expect(sessions[0]["session_id"] as? String == log.sessionId)
        #expect(sessions[0]["status"] as? String == "completed")
        let reportEvents = try #require(try root.json("reports/events.json") as? [[String: Any]])
        #expect(reportEvents.count == 5)
        // no items in the run report, so no items.json
        #expect(!FileManager.default.fileExists(atPath: "\(root.path)/reports/items.json"))
    }

    @Test func endDerivesSummaryStatusAndItemsFromTheRunReport() throws {
        let root = try TestRoot()
        defer { root.remove() }
        let log = SessionLog(baseDir: root.path)
        log.start(runType: "auto")
        let relativeDir = String(log.sessionDir.dropFirst(root.path.count + 1))
        log.end(report: [
            "ManagedInstalls": [
                ["name": "Chrome", "installed": true, "installed_version": "150.0"],
                ["name": "Slack", "installed": false, "version_to_install": "4.40"],
                ["name": "Zoom", "installed": false, "version_to_install": "6.0", "installed_version": "5.0"],
            ],
            "ItemsToInstall": [
                ["name": "Slack", "version_to_install": "4.40"],
                ["name": "Zoom", "version_to_install": "6.0", "installed_version": "5.0"],
            ],
            "ItemsToRemove": [["name": "Skype", "installed_version": "8.0"]],
            "InstallResults": [
                ["name": "Slack", "version": "4.40", "status": 0],
                ["name": "Zoom", "version": "6.0", "status": 1],
            ],
            "RemovalResults": [["name": "Skype", "status": 0]],
        ])

        let session = try #require(try root.json("\(relativeDir)/session.json") as? [String: Any])
        #expect(session["status"] as? String == "partial_failure")
        let summary = try #require(session["summary"] as? [String: Any])
        #expect(summary["total_actions"] as? Int == 3)
        #expect(summary["installs"] as? Int == 1)
        #expect(summary["updates"] as? Int == 1)
        #expect(summary["removals"] as? Int == 1)
        #expect(summary["successes"] as? Int == 2)
        #expect(summary["failures"] as? Int == 1)
        #expect(summary["packages_handled"] as? [String] == ["Chrome", "Slack", "Zoom", "Skype"])

        let items = try #require(try root.json("reports/items.json") as? [[String: Any]])
        #expect(items.map { $0["item_name"] as? String } == ["Chrome", "Slack", "Zoom", "Skype"])
        #expect(items.map { $0["current_status"] as? String } == ["Installed", "Installed", "Error", "Removed"])
        #expect(items[2]["last_error"] as? String == "Install failed with return code 1")
        #expect(items[2]["last_seen_in_session"] as? String == log.sessionId)
        #expect(items[3]["item_type"] as? String == "managed_uninstalls")
        #expect(items[3]["action_performed"] as? String == "remove")
    }

    @Test func abandonClosesTheSessionAsFailed() throws {
        let root = try TestRoot()
        defer { root.remove() }
        let log = SessionLog(baseDir: root.path)
        log.start(runType: "auto")
        let relativeDir = String(log.sessionDir.dropFirst(root.path.count + 1))
        log.abandon(reason: "Run aborted by preflight script: 1")
        #expect(!log.isActive)
        let session = try #require(try root.json("\(relativeDir)/session.json") as? [String: Any])
        #expect(session["status"] as? String == "failed")
        #expect(try root.lines("\(relativeDir)/run.log").contains { $0.contains("ERROR Run aborted by preflight script: 1") })
        let sessions = try #require(try root.json("reports/sessions.json") as? [[String: Any]])
        #expect(sessions.first?["status"] as? String == "failed")
        // ending again changes nothing
        log.end()
        #expect((try root.json("\(relativeDir)/session.json") as? [String: Any])?["status"] as? String == "failed")
    }

    @Test func secondSessionInTheSameMinuteGetsASuffix() throws {
        let root = try TestRoot()
        defer { root.remove() }
        let first = SessionLog(baseDir: root.path)
        first.start(runType: "auto")
        first.end()
        let second = SessionLog(baseDir: root.path)
        let id = second.start(runType: "auto")
        #expect(id != first.sessionId)
        #expect(id.hasPrefix(first.sessionId) ? id == first.sessionId + "_2" : true)
        #expect(SessionLog.allSessionDirs(logsDir: root.logsDir) == [second.sessionDir, first.sessionDir])
        second.end()
        let sessions = try #require(try root.json("reports/sessions.json") as? [[String: Any]])
        #expect(sessions.map { $0["session_id"] as? String } == [second.sessionId, first.sessionId])
    }

    @Test func itemsReportReflectsResultsAndProblems() {
        let report: [String: Any] = [
            "ManagedInstalls": [
                ["name": "Chrome", "display_name": "Google Chrome", "installed": true,
                 "installed_version": "150.0", "version_to_install": "150.0"],
                ["name": "Slack", "installed": false, "version_to_install": "4.40"],
                ["name": "Zoom", "installed": false, "version_to_install": "6.0"],
            ],
            "InstallResults": [
                ["name": "Slack", "display_name": "Slack", "version": "4.40", "status": 1, "time": Date()],
            ],
        ]
        let session = SessionRecord(
            sessionId: "2026-08-29-1500", startTime: Date(), endTime: nil, runType: "auto",
            status: "partial_failure", durationSeconds: nil, summary: SessionSummary(), environment: [:],
            warningItems: [SessionProblem(name: "Chrome", version: "150.0", message: "Postinstall returned 1")],
            errorItems: [
                SessionProblem(name: "Zoom", version: "6.0", message: "Could not download Zoom"),
                SessionProblem(name: nil, version: nil, message: "Not about any item"),
            ]
        )
        let items = SessionLog.buildItems(from: report, session: session)
        #expect(items.map(\.itemName) == ["Chrome", "Slack", "Zoom"])
        let chrome = items[0]
        #expect(chrome.id == "chrome")
        #expect(chrome.displayName == "Google Chrome")
        #expect(chrome.currentStatus == "Warning")
        #expect(chrome.warningCount == 1)
        #expect(chrome.lastWarning == "Postinstall returned 1")
        #expect(chrome.installedVersion == "150.0")
        let slack = items[1]
        #expect(slack.currentStatus == "Error")
        #expect(slack.failureCount == 1)
        #expect(slack.actionPerformed == "install")
        #expect(slack.lastSeenInSession == "2026-08-29-1500")
        let zoom = items[2]
        #expect(zoom.currentStatus == "Error")
        #expect(zoom.lastError == "Could not download Zoom")
        #expect(zoom.actionPerformed == nil)
    }

    @Test func pruneRemovesOnlyExpiredDayDirectories() throws {
        let root = try TestRoot()
        defer { root.remove() }
        let filemanager = FileManager.default
        for name in ["2026-01-01/0900", "2026-01-30/0900", "2026-02-01/0900", "ManagedSoftwareUpdate.log", "Other"] {
            try filemanager.createDirectory(atPath: "\(root.logsDir)/\(name)", withIntermediateDirectories: true)
        }
        let now = try #require(SessionLog.dayFormatter.date(from: "2026-02-01"))
        SessionLog.pruneOldSessions(in: root.logsDir, olderThanDays: 30, now: now.addingTimeInterval(12 * 3600))
        #expect(!filemanager.fileExists(atPath: "\(root.logsDir)/2026-01-01"))
        #expect(filemanager.fileExists(atPath: "\(root.logsDir)/2026-01-30/0900"))
        #expect(filemanager.fileExists(atPath: "\(root.logsDir)/2026-02-01/0900"))
        #expect(filemanager.fileExists(atPath: "\(root.logsDir)/ManagedSoftwareUpdate.log"))
        #expect(filemanager.fileExists(atPath: "\(root.logsDir)/Other"))
    }

    @Test func startPrunesExpiredSessions() throws {
        let root = try TestRoot()
        defer { root.remove() }
        try FileManager.default.createDirectory(atPath: "\(root.logsDir)/2001-01-01/0900", withIntermediateDirectories: true)
        let log = SessionLog(baseDir: root.path)
        log.start(runType: "auto")
        log.end()
        #expect(!FileManager.default.fileExists(atPath: "\(root.logsDir)/2001-01-01"))
        #expect(SessionLog.allSessionDirs(logsDir: root.logsDir) == [log.sessionDir])
    }

    @Test func directoryNameValidation() {
        #expect(SessionLog.isDayDirectory("2026-08-29"))
        #expect(!SessionLog.isDayDirectory("2026-8-29"))
        #expect(!SessionLog.isDayDirectory("Install.log"))
        #expect(SessionLog.isTimeDirectory("1403"))
        #expect(SessionLog.isTimeDirectory("0000"))
        #expect(SessionLog.isTimeDirectory("1403_2"))
        #expect(!SessionLog.isTimeDirectory("2460"))
        #expect(!SessionLog.isTimeDirectory("2400"))
        #expect(!SessionLog.isTimeDirectory("14:03"))
        #expect(!SessionLog.isTimeDirectory("1403_"))
        #expect(!SessionLog.isTimeDirectory("1403_10"))
        #expect(!SessionLog.isTimeDirectory(""))
    }
}
