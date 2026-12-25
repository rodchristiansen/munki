//
//  scriptutils.swift
//  munki
//
//  Created by Greg Neagle on 8/5/24.
//  Copyright 2024-2026 The Munki Project. All rights reserved.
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

private let display = DisplayAndLog.main

/// Writes string data to path.
/// Returns success or failure as a boolean.
func createExecutableFile(
    atPath path: String,
    withStringContents stringContents: String,
    posixPermissions: Int = 0o700
) -> Bool {
    let data = stringContents.data(using: .utf8)
    return FileManager.default.createFile(
        atPath: path,
        contents: data,
        attributes: [FileAttributeKey.posixPermissions: posixPermissions]
    )
}

/// Runs a script, processes its output
class ScriptRunner: AsyncProcessRunner {
    private var remainingOutput = ""
    private var remainingError = ""

    func linesAndRemainderOf(_ str: String) -> ([String], String) {
        var lines = str.trailingNewlineTrimmed.split(
            omittingEmptySubsequences: false,
            whereSeparator: \.isNewline
        ).map(String.init)
        var remainder = ""
        if lines.count > 0, !str.hasSuffix("\n") {
            // last line of string did not end with a newline; might be a partial
            remainder = lines.last ?? ""
            lines.removeLast()
        }
        return (lines, remainder)
    }

    override func processOutput(_ str: String) {
        super.processOutput(str)
        let (lines, remainder) = linesAndRemainderOf(remainingOutput + str)
        remainingOutput = remainder
        for line in lines {
            display.info(line)
        }
    }

    override func processError(_ str: String) {
        super.processError(str)
        let (lines, remainder) = linesAndRemainderOf(remainingError + str)
        remainingError = remainder
        for line in lines {
            display.info(line)
        }
    }
}

/// The most specific line a failing script printed, kept so the caller can put
/// something better than a bare exit code on the item. Munki logs the whole
/// stderr block to the run log, but an item that only says "return code 1"
/// tells an admin nothing about which step failed.
var lastScriptFailureDetail: String?

/// Reduces a script's output to the one line worth showing on the item: the
/// last non-empty line, which for a script that logs its progress is the point
/// it gave up on.
func scriptFailureDetail(from results: CLIResults) -> String? {
    let text = results.error.isEmpty ? results.output : results.error
    let lines = text
        .components(separatedBy: .newlines)
        .map { $0.trimmingCharacters(in: .whitespaces) }
        .filter { !$0.isEmpty && !$0.hasPrefix("---") }
    guard let last = lines.last, last.count <= 300 else { return lines.last.map { String($0.prefix(300)) } }
    return last
}

/// Returns how long, in seconds, an installer or script run for this item may
/// take; 0 means no limit. The pkginfo key installer_timeout overrides the
/// InstallerTimeoutSeconds preference, and 0 there removes the limit.
func installerTimeout(for pkginfo: PlistDict,
                      defaultTimeout: Int? = intPref("InstallerTimeoutSeconds")) -> Int
{
    return max(pkginfo["installer_timeout"] as? Int ?? defaultTimeout ?? 0, 0)
}

/// Where a restart owed by a run that could not restart is remembered.
/// /var/run is emptied at boot, so any restart settles it.
let RESTART_OWED_PATH = "/var/run/com.googlecode.munki.restart_owed"

/// What has run over its time limit during this run
class TimeoutState {
    static let shared = TimeoutState()
    /// /usr/sbin/installer was stopped. That does not stop installd, which may
    /// still be working on the package, so nothing else should be installed or
    /// removed until the next run.
    var installerTimedOut = false
    /// an installer or an install/uninstall script was stopped
    var somethingTimedOut = false
}

/// Returns whether this run may restart the machine now. A run in which
/// something timed out never does, as installd or a stopped script's work may
/// still be going on; the restart is remembered for a later run.
func restartAllowed(needed: Bool,
                    onlyUnattended: Bool,
                    timedOut: Bool = TimeoutState.shared.somethingTimedOut,
                    owedPath: String = RESTART_OWED_PATH) -> Bool
{
    let owed = FileManager.default.fileExists(atPath: owedPath)
    if timedOut {
        if needed {
            FileManager.default.createFile(atPath: owedPath, contents: nil)
        }
        return false
    }
    // an unattended session does not restart, so leave the debt for one that can
    if owed, !onlyUnattended {
        try? FileManager.default.removeItem(atPath: owedPath)
        return true
    }
    return needed
}

/// Items whose postinstall or postuninstall script was stopped for running too
/// long. The package is already installed (or removed) by then, so the usual
/// checks would not try them again without this record.
struct ScriptRetries {
    enum Action: String {
        case install, removal
    }

    /// Set by tests, which cannot write to the Managed Installs directory
    static var sharedPath: String?

    static var shared: ScriptRetries {
        ScriptRetries(path: sharedPath ?? managedInstallsDir(subpath: "ScriptTimeouts.plist"))
    }

    let path: String

    private func read() -> PlistDict {
        guard pathExists(path) else { return PlistDict() }
        return (try? readPlist(fromFile: path)) as? PlistDict ?? PlistDict()
    }

    func isPending(_ action: Action, name: String, version: String) -> Bool {
        let items = read()[action.rawValue] as? [String: String]
        return items?[name] == version
    }

    /// Records or clears the retry of one item
    func set(_ pending: Bool, _ action: Action, name: String, version: String) {
        var record = read()
        var items = record[action.rawValue] as? [String: String] ?? [:]
        if pending {
            items[name] = version
        } else if items.removeValue(forKey: name) == nil {
            return
        }
        record[action.rawValue] = items
        do {
            try writePlist(record, toFile: path)
        } catch {
            DisplayAndLog.main.warning("Could not write to \(path)")
        }
    }
}

/// Runs a script, Returns return code.
func runScript(_ path: String, itemName: String, scriptName: String, suppressError: Bool = false, timeout: Int = 0) async -> Int {
    lastScriptFailureDetail = nil
    if suppressError {
        display.detail("Running \(scriptName) for \(itemName)")
    } else {
        display.minorStatus("Running \(scriptName) for \(itemName)")
    }
    if DisplayOptions.munkistatusoutput {
        // set indeterminate progress bar
        munkiStatusPercent(-1)
    }

    let proc = ScriptRunner(path)
    await proc.run(limit: timeout)
    let result = proc.results
    if result.timedOut {
        TimeoutState.shared.somethingTimedOut = true
        display.error("\(scriptName) for \(itemName) was stopped: it ran longer than \(timeout) seconds")
    }

    if result.exitcode != 0, !suppressError {
        lastScriptFailureDetail = scriptFailureDetail(from: result)
        display.error("Running \(scriptName) for \(itemName) failed with exitcode \(result.exitcode)")
        if proc.results.error.isEmpty {
            display.error("<no stderr output>")
        } else {
            display.error("stderr:")
            display.error(String(repeating: "-", count: 78))
            for line in proc.results.error.components(separatedBy: .newlines) {
                display.error("    " + line)
            }
            display.error(String(repeating: "-", count: 78))
        }
        if proc.results.output.isEmpty {
            display.error("<no stdout output>")
        } else {
            display.error("stdout:")
            display.error(String(repeating: "-", count: 78))
            for line in proc.results.output.components(separatedBy: .newlines) {
                display.error("    " + line)
            }
            display.error(String(repeating: "-", count: 78))
        }
    } else if !suppressError {
        munkiLog("Running \(scriptName) for \(itemName) was successful.")
    }

    if DisplayOptions.munkistatusoutput {
        // clear indeterminate progress bar
        munkiStatusPercent(0)
    }

    return result.exitcode
}

/// Runs a script, Returns CLIResults.
func runScriptAndReturnResults(_ path: String, itemName: String, scriptName: String, suppressError: Bool = false, timeout: Int = 60) async -> CLIResults {
    if suppressError {
        display.detail("Running \(scriptName) for \(itemName)")
    } else {
        display.minorStatus("Running \(scriptName) for \(itemName)")
    }
    if DisplayOptions.munkistatusoutput {
        // set indeterminate progress bar
        munkiStatusPercent(-1)
    }

    let results: CLIResults
    do {
        results = try await runCliAsync(path, timeout: timeout)
    } catch {
        // runCliAsync(timeout:) only ever throws ProcessError.timeout
        results = CLIResults(exitcode: -1, error: "\(scriptName) timed out after \(timeout) seconds", timedOut: true)
    }

    if DisplayOptions.munkistatusoutput {
        // clear indeterminate progress bar
        munkiStatusPercent(0)
    }

    return results
}

/// Runs a script embedded in the pkginfo.
/// Returns the result code.
func runEmbeddedScript(name: String, pkginfo: PlistDict, suppressError: Bool = false, timeout: Int = 0) async -> Int {
    // get the script text
    let itemName = pkginfo["name"] as? String ?? "<unknown>"
    guard let scriptText = pkginfo[name] as? String else {
        display.error("Missing script \(name) for \(itemName)")
        return -1
    }

    // write the script to a temp file
    guard let tempdir = TempDir.shared.makeTempDir() else {
        display.error("Could not create a temporary directory for \(name)")
        return -1
    }
    let scriptPath = (tempdir as NSString).appendingPathComponent(name)
    if createExecutableFile(atPath: scriptPath, withStringContents: scriptText) {
        return await runScript(scriptPath, itemName: itemName, scriptName: name, suppressError: suppressError, timeout: timeout)
    } else {
        display.error("Failed to create executable file for \(name)")
        return -1
    }
}

/// Runs a script embedded in the pkginfo.
/// Returns CLIResults
func runEmbeddedScriptAndReturnResults(name: String, pkginfo: PlistDict, suppressError: Bool = false, timeout: Int = 60) async -> CLIResults {
    // get the script text
    let itemName = pkginfo["name"] as? String ?? "<unknown>"
    guard let scriptText = pkginfo[name] as? String else {
        return CLIResults(exitcode: -1, error: "Missing script \(name) for \(itemName)")
    }

    // write the script to a temp file
    guard let tempdir = TempDir.shared.makeTempDir() else {
        return CLIResults(exitcode: -1, error: "Could not create a temporary directory for \(name)")
    }
    let scriptPath = (tempdir as NSString).appendingPathComponent(name)
    if createExecutableFile(atPath: scriptPath, withStringContents: scriptText) {
        return await runScriptAndReturnResults(scriptPath, itemName: itemName, scriptName: name, suppressError: suppressError, timeout: timeout)
    } else {
        return CLIResults(exitcode: -1, error: "Failed to create executable file for \(name)")
    }
}

enum ExternalScriptError: Error {
    case general
    case notFound
    case statusError(detail: String)
    case insecurePermissions(detail: String)
}

/// Check the permissions on a given file path; fail if owner or group
/// does not match the munki process (default: root/admin) or the group is not
/// 'wheel', or if other users are able to write to the file. This prevents
/// escalated execution of arbitrary code.
func verifyFileOnlyWritableByMunkiAndRoot(_ path: String) throws {
    let filemanager = FileManager.default
    let thisProcessOwner = NSUserName()
    var attributes: NSDictionary
    do {
        attributes = try filemanager.attributesOfItem(atPath: path) as NSDictionary
    } catch {
        throw ExternalScriptError.statusError(
            detail: "\(path): could not get filesystem attributes"
        )
    }
    let owner = attributes.fileOwnerAccountName()
    let group = attributes.fileGroupOwnerAccountName()
    let mode = attributes.filePosixPermissions()
    if !["root", thisProcessOwner].contains(owner) {
        throw ExternalScriptError.insecurePermissions(
            detail: "\(path) owner is not root or owner of munki process!"
        )
    }
    if !["admin", "wheel"].contains(group) {
        throw ExternalScriptError.insecurePermissions(
            detail: "\(path) group is not in wheel or admin!"
        )
    }
    if UInt16(mode) & S_IWOTH != 0 {
        throw ExternalScriptError.insecurePermissions(
            detail: "\(path) is world writable!"
        )
    }
}

/// Verifies path is executable
func verifyExecutable(_ path: String) throws {
    if !FileManager.default.isExecutableFile(atPath: path) {
        throw ExternalScriptError.statusError(
            detail: "\(path) is not executable"
        )
    }
}

/// Run a script (e.g. preflight/postflight) and return a result.
func runExternalScript(_ scriptPath: String, arguments: [String] = [], allowInsecure: Bool = false, timeout: Int = 60) async throws -> CLIResults {
    if !pathExists(scriptPath) {
        throw ExternalScriptError.notFound
    }
    if !allowInsecure {
        do {
            try verifyFileOnlyWritableByMunkiAndRoot(scriptPath)
        } catch let ExternalScriptError.insecurePermissions(detail) {
            throw ProcessError.error(
                description: "Skipping execution: \(detail)"
            )
        } catch let ExternalScriptError.statusError(detail) {
            throw ProcessError.error(
                description: "Skipping execution: \(detail)"
            )
        }
    }
    do {
        try verifyExecutable(scriptPath)
    } catch let ExternalScriptError.statusError(detail) {
        throw ProcessError.error(
            description: "Skipping execution: \(detail)"
        )
    }

    return try await runCliAsync(scriptPath, arguments: arguments, timeout: timeout)
}
