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

/// A script can flag a warning without failing by printing a line to stdout
/// that starts with this marker, followed by the text of the warning:
///     MUNKI-WARNING: Could not migrate the old settings
let SCRIPT_WARNING_MARKER = "MUNKI-WARNING:"

/// The most warnings a single run of a script can flag. Any further marker
/// lines are shown and logged as ordinary output, and counted in one final
/// warning, so a script that prints the marker in a loop can't flood the
/// warnings log and the report.
let MAX_SCRIPT_WARNINGS = 20

/// If the line (ignoring leading and trailing whitespace) starts with
/// SCRIPT_WARNING_MARKER, returns the text that follows the marker.
/// Returns nil for any other line, and for a marker with no text.
func scriptWarningText(fromLine line: String) -> String? {
    let trimmedLine = line.trimmingCharacters(in: .whitespaces)
    guard trimmedLine.hasPrefix(SCRIPT_WARNING_MARKER) else {
        return nil
    }
    let text = trimmedLine.dropFirst(SCRIPT_WARNING_MARKER.count)
        .trimmingCharacters(in: .whitespaces)
    return text.isEmpty ? nil : text
}

/// Runs a script, processes its output
class ScriptRunner: AsyncProcessRunner {
    private var remainingOutput = ""
    private var remainingError = ""
    /// If set, stdout lines that start with SCRIPT_WARNING_MARKER are
    /// displayed and logged as warnings, prefixed with this label, instead
    /// of as info lines
    var warningLabel: String?
    /// The text of each warning the script has flagged so far
    private(set) var warnings = [String]()
    /// The number of warning lines seen after MAX_SCRIPT_WARNINGS warnings
    /// had been raised
    private(set) var unraisedWarningCount = 0

    /// If the line is a warning line, and we are handling those, raises
    /// the warning and returns true
    private func raisedWarning(fromLine line: String) -> Bool {
        guard let warningLabel, let text = scriptWarningText(fromLine: line) else {
            return false
        }
        if warnings.count >= MAX_SCRIPT_WARNINGS {
            unraisedWarningCount += 1
            return false
        }
        warnings.append(text)
        display.warning("\(warningLabel): \(text)")
        return true
    }

    /// Call after the script has exited. Output that did not end with a
    /// newline is still held as a partial line; if it is a warning line,
    /// raise the warning. Also reports any warning lines that were over
    /// the limit.
    func processRemainingOutput() {
        _ = raisedWarning(fromLine: remainingOutput)
        remainingOutput = ""
        if let warningLabel, unraisedWarningCount > 0 {
            display.warning(
                "\(warningLabel): \(unraisedWarningCount) more \(SCRIPT_WARNING_MARKER) lines were not raised as warnings")
            unraisedWarningCount = 0
        }
    }

    func linesAndRemainderOf(_ str: String) -> ([String], String) {
        var lines = str.trailingNewlineTrimmed.split(
            omittingEmptySubsequences: false,
            whereSeparator: \.isNewline
        ).map(String.init)
        var remainder = ""
        if lines.count > 0, !str.hasSuffix("\n"), !str.hasSuffix("\r\n") {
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
        for line in lines where !raisedWarning(fromLine: line) {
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

/// Runs a script, Returns return code.
/// If flagsWarnings is true, stdout lines that start with
/// SCRIPT_WARNING_MARKER are raised as warnings. Leave it false for scripts
/// that run on every update check (installcheck_script and
/// uninstallcheck_script), since a warning from one of those would be
/// repeated at every check.
func runScript(_ path: String, itemName: String, scriptName: String, suppressError: Bool = false, flagsWarnings: Bool = false) async -> Int {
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
    if flagsWarnings {
        proc.warningLabel = "\(scriptName) for \(itemName)"
    }
    await proc.run()
    proc.processRemainingOutput()
    let result = proc.results

    if result.exitcode != 0, !suppressError {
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
func runEmbeddedScript(name: String, pkginfo: PlistDict, suppressError: Bool = false, flagsWarnings: Bool = false) async -> Int {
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
        return await runScript(scriptPath, itemName: itemName, scriptName: name, suppressError: suppressError, flagsWarnings: flagsWarnings)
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
