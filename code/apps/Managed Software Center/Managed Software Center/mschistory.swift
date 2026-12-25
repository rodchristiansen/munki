//
//  mschistory.swift
//  Managed Software Center
//
//  Copyright © 2026 The Munki Project. All rights reserved.
//

import Foundation

// Support for the History page, which lists past managedsoftwareupdate runs
// and what each of them did.
//
// The data comes from the session reports managedsoftwareupdate writes under
// <ManagedInstallDir>/reports (sessions.json and events.json) and, for runs
// no longer covered by events.json, the per-run events.jsonl under
// <ManagedInstallDir>/Logs. These files are written by root and read here as
// the logged-in user, and may be absent, unreadable or only partly written,
// so everything is decoded leniently and a missing file is simply an empty
// history.

// MARK: - Records

/// A warning or error recorded during a run
struct HistoryProblem: Decodable {
    var name: String?
    var version: String?
    var message: String

    enum CodingKeys: String, CodingKey {
        case name, version, message
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try? container.decodeIfPresent(String.self, forKey: .name)
        version = try? container.decodeIfPresent(String.self, forKey: .version)
        message = (try? container.decodeIfPresent(String.self, forKey: .message)) ?? ""
    }
}

/// The counts recorded when a run ends
struct HistorySummary: Decodable {
    var totalActions = 0
    var installs = 0
    var updates = 0
    var removals = 0
    var successes = 0
    var failures = 0
    var warnings = 0
    var errors = 0

    enum CodingKeys: String, CodingKey {
        case totalActions = "total_actions"
        case installs, updates, removals, successes, failures, warnings, errors
    }

    init() {}

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func count(_ key: CodingKeys) -> Int {
            return max(0, (try? container.decodeIfPresent(Int.self, forKey: key)) ?? 0)
        }
        totalActions = count(.totalActions)
        installs = count(.installs)
        updates = count(.updates)
        removals = count(.removals)
        successes = count(.successes)
        failures = count(.failures)
        warnings = count(.warnings)
        errors = count(.errors)
    }
}

/// One managedsoftwareupdate run, as recorded in sessions.json
struct HistorySession: Decodable {
    var sessionId: String
    var startTime: Date?
    var endTime: Date?
    var runType: String
    /// running, completed, partial_failure, failed or aborted
    var status: String
    var durationSeconds: Int?
    var summary: HistorySummary
    var munkiVersion: String?
    var abortedReason: String?
    var warningItems: [HistoryProblem]
    var errorItems: [HistoryProblem]

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case startTime = "start_time"
        case endTime = "end_time"
        case runType = "run_type"
        case status
        case durationSeconds = "duration_seconds"
        case summary
        case environment
        case warningItems = "warning_items"
        case errorItems = "error_items"
    }

    enum EnvironmentKeys: String, CodingKey {
        case munkiVersion = "munki_version"
        case abortedReason = "aborted_reason"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // a record without an identifier is of no use to us
        sessionId = try container.decode(String.self, forKey: .sessionId)
        func string(_ key: CodingKeys) -> String? {
            return try? container.decodeIfPresent(String.self, forKey: key)
        }
        startTime = string(.startTime).flatMap(historyDate)
        endTime = string(.endTime).flatMap(historyDate)
        runType = string(.runType) ?? ""
        status = string(.status) ?? ""
        durationSeconds = try? container.decodeIfPresent(Int.self, forKey: .durationSeconds)
        summary = (try? container.decodeIfPresent(HistorySummary.self, forKey: .summary)) ?? HistorySummary()
        warningItems = (try? container.decodeIfPresent(
            LossyArray<HistoryProblem>.self, forKey: .warningItems))?.elements ?? []
        errorItems = (try? container.decodeIfPresent(
            LossyArray<HistoryProblem>.self, forKey: .errorItems))?.elements ?? []
        if let environment = try? container.nestedContainer(
            keyedBy: EnvironmentKeys.self, forKey: .environment)
        {
            munkiVersion = try? environment.decodeIfPresent(String.self, forKey: .munkiVersion)
            abortedReason = try? environment.decodeIfPresent(String.self, forKey: .abortedReason)
        }
    }

    /// Number of warnings recorded. The summary is only filled in when a
    /// run ends, so for an unfinished run we count the recorded items
    var warningCount: Int {
        return max(summary.warnings, warningItems.count)
    }

    /// Number of errors recorded
    var errorCount: Int {
        return max(summary.errors, errorItems.count)
    }
}

/// One recorded event of a run (a line of events.jsonl)
struct HistoryEvent: Decodable {
    var sessionId: String
    /// install, status_check, warning or error
    var eventType: String
    var packageName: String
    var packageVersion: String
    /// install or uninstall, for install events
    var action: String
    var status: String
    var message: String
    var error: String

    enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case eventType = "event_type"
        case packageName = "package_name"
        case packageVersion = "package_version"
        case action, status, message, error
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        func string(_ key: CodingKeys) -> String {
            return (try? container.decodeIfPresent(String.self, forKey: key)) ?? ""
        }
        sessionId = string(.sessionId)
        eventType = string(.eventType)
        packageName = string(.packageName)
        packageVersion = string(.packageVersion)
        action = string(.action)
        status = string(.status)
        message = string(.message)
        error = string(.error)
    }
}

/// Decodes a JSON array, dropping any elements that cannot be decoded
/// instead of failing as a whole
struct LossyArray<Element: Decodable>: Decodable {
    private struct Skipped: Decodable {
        init(from decoder: Decoder) throws {}
    }

    var elements = [Element]()

    init(from decoder: Decoder) throws {
        var container = try decoder.unkeyedContainer()
        while !container.isAtEnd {
            if let element = try? container.decode(Element.self) {
                elements.append(element)
            } else {
                // step over the element we could not make sense of
                _ = try? container.decode(Skipped.self)
            }
        }
    }
}

/// Parses the ISO 8601 timestamps used in the session reports
func historyDate(_ string: String) -> Date? {
    let formatter = ISO8601DateFormatter()
    formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    if let date = formatter.date(from: string) {
        return date
    }
    formatter.formatOptions = [.withInternetDateTime]
    return formatter.date(from: string)
}

// MARK: - Reading the reports

/// Decodes the contents of sessions.json. Returns an empty list if the data
/// is not a JSON array; records that cannot be decoded are skipped.
/// The result is ordered newest first.
func historySessions(fromJSON data: Data) -> [HistorySession] {
    guard let decoded = try? JSONDecoder().decode(LossyArray<HistorySession>.self, from: data) else {
        return []
    }
    var seen = Set<String>()
    let sessions = decoded.elements.filter { seen.insert($0.sessionId).inserted }
    // sessions.json is written newest first; a stable sort keeps that order
    // for any records without a usable start time
    return sessions.enumerated().sorted { lhs, rhs in
        let lhsDate = lhs.element.startTime ?? .distantPast
        let rhsDate = rhs.element.startTime ?? .distantPast
        if lhsDate != rhsDate {
            return lhsDate > rhsDate
        }
        return lhs.offset < rhs.offset
    }.map { $0.element }
}

/// Decodes the contents of events.json (a JSON array of events)
func historyEvents(fromJSON data: Data) -> [HistoryEvent] {
    return (try? JSONDecoder().decode(LossyArray<HistoryEvent>.self, from: data))?.elements ?? []
}

/// Decodes the contents of an events.jsonl file (one JSON object per line).
/// Lines that cannot be decoded, such as a partly-written last line, are skipped.
func historyEvents(fromJSONLines data: Data) -> [HistoryEvent] {
    let decoder = JSONDecoder()
    return data.split(separator: UInt8(ascii: "\n")).compactMap {
        try? decoder.decode(HistoryEvent.self, from: Data($0))
    }
}

/// Session identifiers look like 2026-01-31-0930 or 2026-01-31-0930_2. We use
/// them in page names and to locate the directory of a run, so anything
/// else is refused.
func isValidHistorySessionID(_ sessionID: String) -> Bool {
    // \A and \z, because $ would also match before a final line break
    return sessionID.range(
        of: "\\A[0-9]{4}-[0-9]{2}-[0-9]{2}-[0-9]{4}(_[0-9])?\\z",
        options: .regularExpression
    ) != nil
}

/// Returns the directory holding the logs of a run, given the directory
/// managedsoftwareupdate keeps its logs in
func historySessionDirectory(forSession sessionID: String, logsDir: String) -> String? {
    guard isValidHistorySessionID(sessionID) else { return nil }
    // yyyy-MM-dd is the directory of the day, the rest the directory of the run
    let day = String(sessionID.prefix(10))
    let time = String(sessionID.dropFirst(11))
    return NSString.path(withComponents: [logsDir, day, time])
}

/// True if there are session reports we can read. Without them (an earlier
/// version of the tools, or session logs turned off) there is no history
/// to show.
func historyIsAvailable(managedInstallDir: String) -> Bool {
    let path = NSString.path(withComponents: [managedInstallDir, "reports", "sessions.json"])
    return FileManager.default.isReadableFile(atPath: path)
}

/// Returns the recorded sessions, newest first. Empty if there are no
/// session reports or we cannot read them.
func getHistorySessions(managedInstallDir: String) -> [HistorySession] {
    let path = NSString.path(withComponents: [managedInstallDir, "reports", "sessions.json"])
    guard let data = FileManager.default.contents(atPath: path) else {
        return []
    }
    return historySessions(fromJSON: data)
}

/// Returns the events recorded for a session. events.json only covers the
/// most recent runs, so fall back to the events of the run itself.
func getHistoryEvents(forSession sessionID: String, managedInstallDir: String) -> [HistoryEvent] {
    let reportPath = NSString.path(withComponents: [managedInstallDir, "reports", "events.json"])
    if let data = FileManager.default.contents(atPath: reportPath) {
        let events = historyEvents(fromJSON: data).filter { $0.sessionId == sessionID }
        if !events.isEmpty {
            return events
        }
    }
    let logsDir = NSString.path(withComponents: [managedInstallDir, "Logs"])
    if let sessionDir = historySessionDirectory(forSession: sessionID, logsDir: logsDir),
       let data = FileManager.default.contents(
           atPath: NSString.path(withComponents: [sessionDir, "events.jsonl"]))
    {
        return historyEvents(fromJSONLines: data)
    }
    return []
}

// MARK: - What a run did

/// What became of one item during a run
struct HistoryItemResult: Equatable {
    enum Outcome: Equatable {
        case installed
        case removed
        case installFailed
        case removalFailed
        /// the install or removal was started, but no result was recorded
        case unfinished
        /// found to need installing, but not installed during this run
        case pending
    }

    var name: String
    var version: String
    var outcome: Outcome
    var detail: String
}

/// Works out what was done to each item from the events of a run.
/// Items are returned in the order they were first acted upon; items that
/// were only found to need installing follow them.
func historyItemResults(from events: [HistoryEvent]) -> [HistoryItemResult] {
    var results = [HistoryItemResult]()
    var indexes = [String: Int]()

    for event in events where event.eventType == "install" && !event.packageName.isEmpty {
        let removing = event.action == "uninstall"
        let outcome: HistoryItemResult.Outcome = switch event.status {
        case "completed": removing ? .removed : .installed
        case "failed": removing ? .removalFailed : .installFailed
        default: .unfinished
        }
        var detail = ""
        if event.status == "failed" {
            detail = event.message
            // add the error unless the message already says as much
            // ("FAILED with return code: 1" and "return code 1")
            let said = detail.replacingOccurrences(of: ":", with: "")
            if !event.error.isEmpty, !said.contains(event.error.replacingOccurrences(of: ":", with: "")) {
                detail += detail.isEmpty ? event.error : " (\(event.error))"
            }
        }
        let result = HistoryItemResult(
            name: event.packageName, version: event.packageVersion,
            outcome: outcome, detail: detail
        )
        let key = (removing ? "uninstall:" : "install:") + event.packageName
        if let index = indexes[key] {
            // later events of the same item supersede earlier ones
            results[index] = result
        } else {
            indexes[key] = results.count
            results.append(result)
        }
    }

    let handled = Set(results.map(\.name))
    var pending = Set<String>()
    for event in events where event.eventType == "status_check" && event.status == "pending" {
        if event.packageName.isEmpty || handled.contains(event.packageName) ||
            !pending.insert(event.packageName).inserted
        {
            continue
        }
        results.append(HistoryItemResult(
            name: event.packageName, version: event.packageVersion,
            outcome: .pending, detail: ""
        ))
    }
    return results
}

// MARK: - Text

/// Returns "1 thing" or "N things" using the given localized strings
private func historyCount(_ count: Int, one: String, many: String) -> String {
    if count == 1 {
        return one
    }
    return many.replacingOccurrences(of: "%@", with: String(count))
}

/// A description of the kind of run
func historyRunTypeText(_ runType: String) -> String {
    switch runType {
    case "auto":
        return MSCLocalizedString("Automatic", comment: "History run type: periodic background run")
    case "manualcheck":
        return MSCLocalizedString("Manual check", comment: "History run type: user asked for a check")
    case "installwithnologout":
        return MSCLocalizedString("Install", comment: "History run type: user asked for an install")
    case "logoutinstall":
        return MSCLocalizedString("Install at logout", comment: "History run type")
    case "installatstartup":
        return MSCLocalizedString("Install at startup", comment: "History run type")
    case "checkandinstallatstartup":
        return MSCLocalizedString("Check and install at startup", comment: "History run type")
    case "custom":
        return MSCLocalizedString("Custom", comment: "History run type: run from the command line")
    default:
        return runType
    }
}

/// A description of how a run ended
func historyStatusText(_ status: String) -> String {
    switch status {
    case "completed":
        return MSCLocalizedString("Completed", comment: "History run result")
    case "partial_failure":
        return MSCLocalizedString("Completed with errors", comment: "History run result")
    case "failed":
        return MSCLocalizedString("Failed", comment: "History run result")
    case "aborted":
        return MSCLocalizedString("Did not finish", comment: "History run result")
    case "running":
        return MSCLocalizedString("In progress", comment: "History run result")
    default:
        return status
    }
}

/// The CSS class used to mark up a run status
func historyStatusClass(_ status: String) -> String {
    switch status {
    case "completed":
        return "succeeded"
    case "partial_failure":
        return "problems"
    case "failed", "aborted":
        return "failed"
    case "running":
        return "running"
    default:
        return "unknown"
    }
}

/// A one-line description of what a run changed and what went wrong
func historyChangesText(_ session: HistorySession) -> String {
    let summary = session.summary
    var parts = [String]()
    let attempted = summary.successes + summary.failures
    if attempted > 0 {
        if summary.installs > 0 {
            parts.append(historyCount(
                summary.installs,
                one: MSCLocalizedString("1 install", comment: "History count"),
                many: MSCLocalizedString("%@ installs", comment: "History count")))
        }
        if summary.updates > 0 {
            parts.append(historyCount(
                summary.updates,
                one: MSCLocalizedString("1 update", comment: "History count"),
                many: MSCLocalizedString("%@ updates", comment: "History count")))
        }
        if summary.removals > 0 {
            parts.append(historyCount(
                summary.removals,
                one: MSCLocalizedString("1 removal", comment: "History count"),
                many: MSCLocalizedString("%@ removals", comment: "History count")))
        }
        if parts.isEmpty {
            // an install-only run does not record what kind of change each item was
            parts.append(historyCount(
                attempted,
                one: MSCLocalizedString("1 item processed", comment: "History count"),
                many: MSCLocalizedString("%@ items processed", comment: "History count")))
        }
    } else if summary.totalActions > 0 {
        parts.append(historyCount(
            summary.totalActions,
            one: MSCLocalizedString("1 item pending", comment: "History count"),
            many: MSCLocalizedString("%@ items pending", comment: "History count")))
    }
    if summary.failures > 0 {
        parts.append(historyCount(
            summary.failures,
            one: MSCLocalizedString("1 failure", comment: "History count"),
            many: MSCLocalizedString("%@ failures", comment: "History count")))
    } else if session.errorCount > 0 {
        parts.append(historyCount(
            session.errorCount,
            one: MSCLocalizedString("1 error", comment: "History count"),
            many: MSCLocalizedString("%@ errors", comment: "History count")))
    }
    if session.warningCount > 0 {
        parts.append(historyCount(
            session.warningCount,
            one: MSCLocalizedString("1 warning", comment: "History count"),
            many: MSCLocalizedString("%@ warnings", comment: "History count")))
    }
    if parts.isEmpty {
        if ["completed", "partial_failure"].contains(session.status) {
            return MSCLocalizedString("No changes", comment: "History: run changed nothing")
        }
        // nothing is known about a run that did not finish
        return ""
    }
    return parts.joined(separator: ", ")
}

/// A description of what became of an item
func historyOutcomeText(_ outcome: HistoryItemResult.Outcome) -> String {
    switch outcome {
    case .installed:
        return MSCLocalizedString("Installed", comment: "History item result")
    case .removed:
        return MSCLocalizedString("Removed", comment: "History item result")
    case .installFailed:
        return MSCLocalizedString("Install failed", comment: "History item result")
    case .removalFailed:
        return MSCLocalizedString("Removal failed", comment: "History item result")
    case .unfinished:
        return MSCLocalizedString("Did not finish", comment: "History run result")
    case .pending:
        return MSCLocalizedString("Pending", comment: "History item result")
    }
}

/// The CSS class used to mark up the result for an item
func historyOutcomeClass(_ outcome: HistoryItemResult.Outcome) -> String {
    switch outcome {
    case .installed, .removed:
        return "succeeded"
    case .installFailed, .removalFailed, .unfinished:
        return "failed"
    case .pending:
        return "unknown"
    }
}

/// The start of a run, for display. A nil timeZone and locale mean the
/// user's current ones.
func historyDateText(
    _ date: Date?,
    dateStyle: DateFormatter.Style = .medium,
    relative: Bool = true,
    locale: Locale? = nil,
    timeZone: TimeZone? = nil
) -> String {
    guard let date else {
        return MSCLocalizedString("Unknown date", comment: "History: run has no usable date")
    }
    let formatter = DateFormatter()
    formatter.dateStyle = dateStyle
    formatter.timeStyle = .short
    formatter.doesRelativeDateFormatting = relative
    if let locale {
        formatter.locale = locale
    }
    if let timeZone {
        formatter.timeZone = timeZone
    }
    return formatter.string(from: date)
}

/// How long a run took, for display. Empty if not known.
func historyDurationText(_ seconds: Int?) -> String {
    guard let seconds, seconds >= 0 else {
        return ""
    }
    let formatter = DateComponentsFormatter()
    formatter.unitsStyle = .abbreviated
    formatter.allowedUnits = [.hour, .minute, .second]
    formatter.maximumUnitCount = 2
    return formatter.string(from: TimeInterval(seconds)) ?? ""
}

// MARK: - HTML

/// Escapes text for use in a page. Everything in the session reports comes
/// from pkginfo, scripts and log lines, so none of it is trusted: besides
/// the characters that are special in HTML, "$" is escaped, so that a value
/// can never be taken for one of the ${placeholders} of our templates.
func historyEscape(_ text: String) -> String {
    return escapeHTML(text).replacingOccurrences(of: "$", with: "&#36;")
}

/// Returns HTML for the rows of the History page
func buildHistoryRowsHTML(_ sessions: [HistorySession]) -> String {
    if sessions.isEmpty {
        let template = getTemplate("no_results_template.html")
        let alert = BaseItem()
        alert["primary_results_text"] = historyEscape(MSCLocalizedString(
            "No history is available.",
            comment: "No History primary text"))
        alert["secondary_results_text"] = historyEscape(MSCLocalizedString(
            "Software update runs on this computer will be listed here.",
            comment: "No History secondary text"))
        return template.substitute(alert)
    }
    let headerTemplate = getTemplate("history_header_template.html")
    let header = BaseItem()
    header["date_label"] = historyEscape(MSCLocalizedString("Date", comment: "History column title"))
    header["run_type_label"] = historyEscape(MSCLocalizedString("Type", comment: "History column title"))
    header["result_label"] = historyEscape(MSCLocalizedString("Result", comment: "History column title"))
    header["changes_label"] = historyEscape(MSCLocalizedString("Changes", comment: "History column title"))
    header["duration_label"] = historyEscape(MSCLocalizedString("Duration", comment: "History column title"))
    var html = headerTemplate.substitute(header)

    let rowTemplate = getTemplate("history_item_template.html")
    for session in sessions {
        let row = BaseItem()
        // only sessions we can look up again get a link to their detail page
        row["detail_link"] = isValidHistorySessionID(session.sessionId)
            ? "historydetail-\(session.sessionId).html" : "#"
        row["status_class"] = historyStatusClass(session.status)
        row["date_text"] = historyEscape(historyDateText(session.startTime))
        row["run_type_text"] = historyEscape(historyRunTypeText(session.runType))
        row["status_text"] = historyEscape(historyStatusText(session.status))
        row["changes_text"] = historyEscape(historyChangesText(session))
        row["duration_text"] = historyEscape(historyDurationText(session.durationSeconds))
        html += rowTemplate.substitute(row)
    }
    return html
}

/// Returns HTML for the facts about a run shown at the top of its detail page
func buildHistoryFactsHTML(_ session: HistorySession) -> String {
    var facts = [(label: String, value: String)]()
    facts.append((MSCLocalizedString("Type", comment: "History column title"),
                  historyRunTypeText(session.runType)))
    if let startTime = session.startTime {
        facts.append((MSCLocalizedString("Started", comment: "History detail label"),
                      historyDateText(startTime, relative: false)))
    }
    // a run that did not finish only has the time its record was closed
    if let endTime = session.endTime, session.status != "aborted" {
        facts.append((MSCLocalizedString("Finished", comment: "History detail label"),
                      historyDateText(endTime, relative: false)))
    }
    let duration = historyDurationText(session.durationSeconds)
    if !duration.isEmpty {
        facts.append((MSCLocalizedString("Duration", comment: "History column title"), duration))
    }
    if let munkiVersion = session.munkiVersion, !munkiVersion.isEmpty {
        facts.append((MSCLocalizedString("Munki version", comment: "History detail label"),
                      munkiVersion))
    }
    return facts.map {
        "<dt>\(historyEscape($0.label))</dt><dd>\(historyEscape($0.value))</dd>"
    }.joined(separator: "\n")
}

/// Returns HTML for a list of item rows on the detail page of a run
private func buildHistoryDetailRowsHTML(
    _ rows: [(name: String, version: String, statusClass: String, statusText: String, message: String)]
) -> String {
    let template = getTemplate("historydetail_item_template.html")
    var html = ""
    for entry in rows {
        let row = BaseItem()
        row["name_text"] = historyEscape(entry.name)
        row["version_text"] = historyEscape(entry.version)
        row["status_class"] = entry.statusClass
        row["status_text"] = historyEscape(entry.statusText)
        row["message_text"] = historyEscape(entry.message)
        row["hide_message"] = entry.message.isEmpty ? "hidden" : ""
        // a warning or error need not be about an item
        row["hide_line"] = entry.name.isEmpty && entry.statusText.isEmpty ? "hidden" : ""
        html += template.substitute(row)
    }
    return html
}

/// Returns HTML for the items a run installed, removed or found pending
func buildHistoryItemRowsHTML(_ results: [HistoryItemResult]) -> String {
    return buildHistoryDetailRowsHTML(results.map {
        (name: $0.name, version: $0.version,
         statusClass: historyOutcomeClass($0.outcome),
         statusText: historyOutcomeText($0.outcome),
         message: $0.detail)
    })
}

/// Returns HTML for the warnings or errors of a run
func buildHistoryProblemRowsHTML(_ problems: [HistoryProblem]) -> String {
    return buildHistoryDetailRowsHTML(problems.map {
        (name: $0.name ?? "", version: $0.version ?? "",
         statusClass: "", statusText: "", message: $0.message)
    })
}

/// Fills in the values for the detail page of a run
func historyDetailPageValues(session: HistorySession, events: [HistoryEvent]) -> [String: String] {
    var page = [String: String]()
    page["history_label"] = historyEscape(MSCLocalizedString("History", comment: "History label"))
    page["date_text"] = historyEscape(historyDateText(session.startTime, dateStyle: .long, relative: false))
    page["status_class"] = historyStatusClass(session.status)
    page["status_text"] = historyEscape(historyStatusText(session.status))
    page["changes_text"] = historyEscape(historyChangesText(session))
    page["facts"] = buildHistoryFactsHTML(session)

    // a note for runs that are not (yet) complete
    var note = ""
    if session.status == "running" {
        note = MSCLocalizedString(
            "This run is still in progress.", comment: "History detail note")
    } else if session.status == "aborted" {
        note = MSCLocalizedString(
            "This run stopped before it could finish.", comment: "History detail note")
        if let reason = session.abortedReason, !reason.isEmpty {
            note += " (\(reason))"
        }
    }
    page["note_text"] = historyEscape(note)
    page["hide_note"] = note.isEmpty ? "hidden" : ""

    let results = historyItemResults(from: events)
    page["items_label"] = historyEscape(MSCLocalizedString("Items", comment: "History detail section title"))
    page["item_rows"] = buildHistoryItemRowsHTML(results)
    var noItemsText = ""
    if results.isEmpty {
        if events.isEmpty, session.summary.totalActions > 0 {
            noItemsText = MSCLocalizedString(
                "The details of this run are no longer available.",
                comment: "History detail: no events for this run")
        } else if ["running", "aborted"].contains(session.status) {
            noItemsText = MSCLocalizedString(
                "No installs or removals were recorded.",
                comment: "History detail: unfinished run changed nothing we know of")
        } else {
            noItemsText = MSCLocalizedString(
                "Nothing was installed or removed.",
                comment: "History detail: run changed nothing")
        }
    }
    page["no_items_text"] = historyEscape(noItemsText)
    page["hide_no_items"] = results.isEmpty ? "" : "hidden"

    page["errors_label"] = historyEscape(MSCLocalizedString("Errors", comment: "History detail section title"))
    page["error_rows"] = buildHistoryProblemRowsHTML(session.errorItems)
    page["hide_errors"] = session.errorItems.isEmpty ? "hidden" : ""

    page["warnings_label"] = historyEscape(MSCLocalizedString("Warnings", comment: "History detail section title"))
    page["warning_rows"] = buildHistoryProblemRowsHTML(session.warningItems)
    page["hide_warnings"] = session.warningItems.isEmpty ? "hidden" : ""
    return page
}
