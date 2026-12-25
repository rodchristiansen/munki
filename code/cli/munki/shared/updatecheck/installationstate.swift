//
//  installationstate.swift
//  munki
//
//  Created by Greg Neagle on 8/19/24.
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

enum InstallationState: Int {
    case thisVersionNotInstalled = 0
    case thisVersionInstalled = 1
    case newerVersionInstalled = 2
}

/// Reason codes for the result of an installation status check
enum StatusReasonCode {
    static let notInstalled = "not_installed"
    static let versionOutdated = "version_outdated"
    static let versionMismatch = "version_mismatch"
    static let fileMissing = "file_missing"
    static let hashMismatch = "hash_mismatch"
    static let receiptMissing = "receipt_missing"
    static let installcheckNeeded = "installcheck_needed"
    static let onDemand = "on_demand"
    static let versionMatch = "version_match"
    static let newerInstalled = "newer_installed"
    static let checkFailed = "check_failed"
}

/// How an installation status check reached its answer
enum DetectionMethod {
    static let script = "script"
    static let versionScript = "version_script"
    static let installsArray = "installs_array"
    static let receipts = "receipts"
    static let osVersion = "os_version"
    static let none = "none"
}

/// The outcome of deciding whether an item needs to be installed, with the
/// reason for the decision so it can be recorded, shown and compared
/// across runs.
struct InstallStatusResult {
    var state: InstallationState
    var reasonCode: String
    var detectionMethod: String
    var detail: String
    var installedVersion: String?

    var needsAction: Bool {
        state == .thisVersionNotInstalled
    }

    var trigger: InstallTrigger? {
        InstallTrigger.from(
            reasonCode: reasonCode,
            detectionMethod: detectionMethod,
            detail: detail,
            installedVersion: installedVersion
        )
    }
}

/// Returns the version an installs item currently has on disk, or nil if
/// the item is absent or has no version info.
private func installedVersionOfInstallsItem(_ item: PlistDict) -> String? {
    guard let type = item["type"] as? String,
          let path = item["path"] as? String,
          pathExists(path)
    else {
        return nil
    }
    let key = item["version_comparison_key"] as? String ?? "CFBundleShortVersionString"
    switch type {
    case "application", "bundle":
        let version = getBundleVersion(path, key: key)
        return version.isEmpty ? nil : version
    case "plist":
        let plist = (try? readPlist(fromFile: path)) as? PlistDict
        return plist?[key] as? String
    default:
        return nil
    }
}

/// Turns a comparison result for an installs item into a reason code and
/// a detail of the form "installs[i] type path: what was found".
private func installsItemFinding(
    _ item: PlistDict,
    index: Int,
    result: MunkiComparisonResult,
    catalogVersion: String
) -> (code: String, detail: String, installedVersion: String?) {
    let type = item["type"] as? String ?? "untyped"
    let identity = item["path"] as? String ?? item["CFBundleIdentifier"] as? String ?? item["CFBundleName"] as? String ?? ""
    let description = "installs[\(index)] \(type) \(identity)".trimmingCharacters(in: .whitespaces)
    switch result {
    case .notPresent:
        return (StatusReasonCode.fileMissing, "\(description): not present", nil)
    case .older:
        if type == "file", let expected = item["md5checksum"] as? String {
            let found = (item["path"] as? String).flatMap { md5hash(file: $0) } ?? ""
            return (StatusReasonCode.hashMismatch, "\(description): hash mismatch; expected \(expected), found \(found)", nil)
        }
        let key = item["version_comparison_key"] as? String ?? "CFBundleShortVersionString"
        let wanted = item[key] as? String ?? catalogVersion
        if let found = installedVersionOfInstallsItem(item) {
            return (StatusReasonCode.versionOutdated, "\(description): \(key) \(found) is older than the catalog's \(wanted)", found)
        }
        return (StatusReasonCode.versionOutdated, "\(description): installed version is older than the catalog's \(wanted)", nil)
    default:
        return (StatusReasonCode.versionMismatch, "\(description): does not match the catalog", installedVersionOfInstallsItem(item))
    }
}

/// Checks to see if the item described by pkginfo (or a newer version) is
/// currently installed, and says why it decided so.
///
/// All tests must pass to be considered installed.
/// Returns InstallStatusResult
func installStatus(_ pkginfo: PlistDict) async -> InstallStatusResult {
    let name = pkginfo["name"] as? String ?? "<unknown>"
    let version = pkginfo["version"] as? String ?? ""
    var foundNewer = false
    var newerVersion: String?

    /// helper function
    func result(
        _ state: InstallationState,
        _ reasonCode: String,
        _ detectionMethod: String,
        _ detail: String,
        installedVersion: String? = nil
    ) -> InstallStatusResult {
        return InstallStatusResult(
            state: state,
            reasonCode: reasonCode,
            detectionMethod: detectionMethod,
            detail: detail,
            installedVersion: installedVersion
        )
    }

    /// helper function
    func installed(_ detectionMethod: String, _ detail: String) -> InstallStatusResult {
        if foundNewer {
            return result(
                .newerVersionInstalled, StatusReasonCode.newerInstalled, detectionMethod,
                "A newer version of \(name) than \(version) is installed", installedVersion: newerVersion
            )
        }
        return result(.thisVersionInstalled, StatusReasonCode.versionMatch, detectionMethod, detail, installedVersion: version)
    }

    if pkginfo["OnDemand"] as? Bool ?? false {
        // we always need to install these items
        display.debug1("This is an OnDemand item. Must install.")
        return result(
            .thisVersionNotInstalled, StatusReasonCode.onDemand, DetectionMethod.none,
            "\(name) is an OnDemand item"
        )
    }
    if pkginfo["installcheck_script"] is String {
        let retcode = await runEmbeddedScript(
            name: "installcheck_script",
            pkginfo: pkginfo,
            suppressError: true
        )
        display.debug1("installcheck_script returned \(retcode)")
        // retcode 0 means install IS needed
        if retcode == 0 {
            return result(
                .thisVersionNotInstalled, StatusReasonCode.installcheckNeeded, DetectionMethod.script,
                "installcheck_script exited 0"
            )
        }
        // non-zero could be an error or successfully indicating
        // that an install is not needed. We hope it's the latter.
        // return .thisVersionInstalled so we're marked as not needing to be installed
        return result(
            .thisVersionInstalled, StatusReasonCode.versionMatch, DetectionMethod.script,
            "installcheck_script exited \(retcode)"
        )
    }
    if pkginfo["version_script"] is String {
        // if a version_script is defined, use that to determine installedState
        let compareResult = await compareUsingVersionScript(pkginfo)
        switch compareResult {
        case .notPresent:
            return result(
                .thisVersionNotInstalled, StatusReasonCode.notInstalled, DetectionMethod.versionScript,
                "version_script reported \(name) is not present"
            )
        case .older:
            return result(
                .thisVersionNotInstalled, StatusReasonCode.versionOutdated, DetectionMethod.versionScript,
                "version_script reported a version older than the catalog's \(version)"
            )
        case .newer:
            return result(
                .newerVersionInstalled, StatusReasonCode.newerInstalled, DetectionMethod.versionScript,
                "version_script reported a version newer than \(version)"
            )
        case .same:
            return result(
                .thisVersionInstalled, StatusReasonCode.versionMatch, DetectionMethod.versionScript,
                "version_script reported \(version)", installedVersion: version
            )
        }
    }
    let installerType = pkginfo["installer_type"] as? String ?? ""
    if installerType == "startosinstall",
       var installerItemVersion = pkginfo["version"] as? String
    {
        let currentOSVersion = getOSVersion() // just gets major.minor
        let installerVersionParts = installerItemVersion.components(separatedBy: ".")
        if (Int(installerVersionParts[0]) ?? 0) > 10 {
            // if we're running Big Sur+, we just want the major (11, 12, etc)
            installerItemVersion = installerVersionParts[0]
        } else {
            // need just major.minor part of the version -- 10.12 and not 10.12.4
            installerItemVersion = installerVersionParts[0] + "." + installerVersionParts[1]
        }
        let compareResult = compareVersions(currentOSVersion, installerItemVersion)
        if compareResult == .older {
            return result(
                .thisVersionNotInstalled, StatusReasonCode.versionOutdated, DetectionMethod.osVersion,
                "macOS \(currentOSVersion) is older than \(installerItemVersion)", installedVersion: currentOSVersion
            )
        }
        if compareResult == .newer {
            return result(
                .newerVersionInstalled, StatusReasonCode.newerInstalled, DetectionMethod.osVersion,
                "macOS \(currentOSVersion) is newer than \(installerItemVersion)", installedVersion: currentOSVersion
            )
        }
        return result(
            .thisVersionInstalled, StatusReasonCode.versionMatch, DetectionMethod.osVersion,
            "macOS \(currentOSVersion) is installed", installedVersion: currentOSVersion
        )
    }
    if installerType == "stage_os_installer",
       var installerItemVersion = pkginfo["version"] as? String
    {
        // we return .newerVersionInstalled if the installed macOS is the same version
        // or higher than the version of this item
        // we return .thisVersionInstalled if the OS installer has already been staged
        // otherwise return .thisVersionNotInstalled
        let currentOSVersion = getOSVersion() // just gets major.minor
        let installerVersionParts = installerItemVersion.components(separatedBy: ".")
        if (Int(installerVersionParts[0]) ?? 0) > 10 {
            // if we're running Big Sur+, we just want the major (11, 12, etc)
            installerItemVersion = installerVersionParts[0]
        } else {
            // need just major.minor part of the version -- 10.12 and not 10.12.4
            installerItemVersion = installerVersionParts[0] + "." + installerVersionParts[1]
        }
        let compareResult = compareVersions(currentOSVersion, installerItemVersion)
        if compareResult == .same || compareResult == .newer {
            return result(
                .newerVersionInstalled, StatusReasonCode.newerInstalled, DetectionMethod.osVersion,
                "macOS \(currentOSVersion) is at or above \(installerItemVersion)", installedVersion: currentOSVersion
            )
        }
        // installed OS version is lower; check to see if we've staged the os installer
        for (index, item) in (pkginfo["installs"] as? [PlistDict] ?? []).enumerated() {
            do {
                let compareResult = try compareItem(item)
                if compareResult != .same {
                    let finding = installsItemFinding(item, index: index, result: compareResult, catalogVersion: version)
                    return result(
                        .thisVersionNotInstalled, finding.code, DetectionMethod.installsArray,
                        finding.detail, installedVersion: finding.installedVersion
                    )
                }
            } catch {
                display.error(error.localizedDescription)
                // return .thisVersionInstalled so we don't attempt an install
                return result(
                    .thisVersionInstalled, StatusReasonCode.checkFailed, DetectionMethod.installsArray,
                    error.localizedDescription
                )
            }
        }
        // all items are present and same version
        return result(
            .thisVersionInstalled, StatusReasonCode.versionMatch, DetectionMethod.installsArray,
            "the staged OS installer is present", installedVersion: version
        )
    }
    // do we have installs items?
    if let installItems = pkginfo["installs"] as? [PlistDict],
       !installItems.isEmpty
    {
        for (index, item) in installItems.enumerated() {
            do {
                let compareResult = try compareItem(item)
                if compareResult == .older || compareResult == .notPresent {
                    let finding = installsItemFinding(item, index: index, result: compareResult, catalogVersion: version)
                    return result(
                        .thisVersionNotInstalled, finding.code, DetectionMethod.installsArray,
                        finding.detail, installedVersion: finding.installedVersion
                    )
                }
                if compareResult == .newer {
                    foundNewer = true
                    newerVersion = installedVersionOfInstallsItem(item)
                }
            } catch {
                display.error(error.localizedDescription)
                // return .thisVersionInstalled so we don't attempt an install
                return result(
                    .thisVersionInstalled, StatusReasonCode.checkFailed, DetectionMethod.installsArray,
                    error.localizedDescription
                )
            }
        }
        return installed(DetectionMethod.installsArray, "all installs items are present at \(version)")
    } else if let receipts = pkginfo["receipts"] as? [PlistDict] {
        // if there are no 'installs' items, then we'll use receipt info
        // to determine install status.
        for item in receipts {
            do {
                let compareResult = try await compareReceipt(item)
                let pkgid = item["packageid"] as? String ?? "<unknown>"
                if compareResult == .notPresent {
                    return result(
                        .thisVersionNotInstalled, StatusReasonCode.receiptMissing, DetectionMethod.receipts,
                        "receipt \(pkgid) is not present"
                    )
                }
                if compareResult == .older {
                    let wanted = item["version"] as? String ?? version
                    let found = await getInstalledPackages()[pkgid]
                    let detail = if let found {
                        "receipt \(pkgid) \(found) is older than the catalog's \(wanted)"
                    } else {
                        "receipt \(pkgid) is older than the catalog's \(wanted)"
                    }
                    return result(
                        .thisVersionNotInstalled, StatusReasonCode.versionOutdated, DetectionMethod.receipts,
                        detail, installedVersion: found
                    )
                }
                if compareResult == .newer {
                    foundNewer = true
                }
            } catch {
                display.error(error.localizedDescription)
                // return .thisVersionInstalled so we don't attempt an install
                return result(
                    .thisVersionInstalled, StatusReasonCode.checkFailed, DetectionMethod.receipts,
                    error.localizedDescription
                )
            }
        }
        return installed(DetectionMethod.receipts, "all receipts are present at \(version)")
    }
    // if we got this far, we passed all the tests, so the item
    // must be installed (or we don't have enough info...)
    return installed(DetectionMethod.none, "no installs, receipts or installcheck_script to test; assumed installed")
}

/// Checks to see if the item described by pkginfo (or a newer version) is
/// currently installed
///
/// All tests must pass to be considered installed.
/// Returns InstallationState
func installedState(_ pkginfo: PlistDict) async -> InstallationState {
    return await installStatus(pkginfo).state
}

/// Checks to see if some version of a pkgitem is installed.
func someVersionInstalled(_ pkginfo: PlistDict) async -> Bool {
    if pkginfo["OnDemand"] as? Bool ?? false {
        // These should never be counted as installed
        display.debug1("This is an OnDemand item.")
        return false
    }
    if pkginfo["installcheck_script"] is String {
        // installcheck_script can really only tell us that an item needs
        // to be installed, or it doesn't.
        // it can't tell us that an older version of the item is installed
        let retcode = await runEmbeddedScript(
            name: "installcheck_script",
            pkginfo: pkginfo,
            suppressError: true
        )
        display.debug1("installcheck_script returned \(retcode)")
        // retcode 0 means install is needed
        // (ie, item is not installed)
        // non-zero could be an error or successfully indicating
        // that an install is not needed. We hope it's the latter.
        return retcode != 0
    }
    if pkginfo["version_script"] is String {
        // if there's a version_script, let's use that to determine
        // if some version installed
        let comparisonResult = await compareUsingVersionScript(pkginfo)
        if comparisonResult == .notPresent {
            return false
        }
        return true
    }
    if let installerType = pkginfo["installer_type"] as? String,
       installerType == "startosinstall" || installerType == "stage_os_installer"
    {
        // Some version of macOS is always installed!
        return true
    }
    // do we have installs items?
    if let installItems = pkginfo["installs"] as? [PlistDict],
       !installItems.isEmpty
    {
        for item in installItems {
            do {
                let compareResult = try compareItem(item)
                if compareResult == .notPresent {
                    return false
                }
            } catch {
                display.error(error.localizedDescription)
                return false
            }
        }
    } else if let receipts = pkginfo["receipts"] as? [PlistDict] {
        for item in receipts {
            do {
                let compareResult = try await compareReceipt(item)
                if compareResult == .notPresent {
                    return false
                }

            } catch {
                display.error(error.localizedDescription)
                // return .thisVersionInstalled so we don't attempt an install
                return false
            }
        }
    }
    // if we got this far, we passed all the tests, so the item
    // must be installed (or we don't have enough info...)
    return true
}

/// Checks to see if there is any evidence that the item described
/// by pkginfo (any version) is currently installed.
/// If any tests pass, the item might be installed.
/// This is used when determining if we can remove the item, thus
/// the attention given to the uninstall method.
func evidenceThisIsInstalled(_ pkginfo: PlistDict) async -> Bool {
    if pkginfo["OnDemand"] as? Bool ?? false {
        // These should never be counted as installed
        display.debug1("This is an OnDemand item.")
        return false
    }
    if pkginfo["uninstallcheck_script"] is String {
        // installcheck_script can really only tell us that an item needs
        // to be installed, or it doesn't.
        // it can't tell us that an older version of the item is installed
        let retcode = await runEmbeddedScript(
            name: "uninstallcheck_script",
            pkginfo: pkginfo,
            suppressError: true
        )
        display.debug1("uninstallcheck_script returned \(retcode)")
        // retcode 0 means uninstall is needed
        // (ie, item is installed)
        // non-zero could be an error or successfully indicating
        // that an uninstall is not needed.
        return retcode == 0
    }
    if pkginfo["installcheck_script"] is String {
        // installcheck_script can really only tell us that an item needs
        // to be installed, or it doesn't.
        // it can't tell us that an older version of the item is installed
        let retcode = await runEmbeddedScript(
            name: "installcheck_script",
            pkginfo: pkginfo,
            suppressError: true
        )
        display.debug1("installcheck_script returned \(retcode)")
        // retcode 0 means install is needed
        // (ie, item is not installed)
        // non-zero could be an error or successfully indicating
        // that an install is not needed. We hope it's the latter.
        return retcode != 0
    }
    if pkginfo["version_script"] is String {
        // if a comparison using a version_script returns anything
        // other than .notPresent that's evidence the item is installed
        let comparisonResult = await compareUsingVersionScript(pkginfo)
        if comparisonResult != .notPresent {
            return true
        }
    }
    if let installerType = pkginfo["installer_type"] as? String,
       installerType == "startosinstall" || installerType == "stage_os_installer"
    {
        // Some version of macOS is always installed!
        return true
    }
    var foundAllInstallItems = false
    if let installItems = pkginfo["installs"] as? [PlistDict],
       !installItems.isEmpty,
       (pkginfo["uninstall_method"] as? String ?? "") != "removepackages"
    {
        display.debug2("Checking 'installs' items...")
        foundAllInstallItems = true
        for item in installItems {
            if let path = item["path"] as? String, !pathExists(path) {
                // this item isn't present
                display.debug2("\(path) not found on disk.")
                foundAllInstallItems = false
            }
        }
        if foundAllInstallItems {
            display.debug2("Found all installs items")
            return true
        }
    }
    if let itemName = pkginfo["name"] as? String,
       let receipts = pkginfo["receipts"] as? [PlistDict],
       !receipts.isEmpty
    {
        display.debug2("Checking receipts...")
        let pkgdata = await analyzeInstalledPkgs()

        if let installedNames = pkgdata["installed_names"] as? [String],
           installedNames.contains(itemName)
        {
            display.debug2("Found matching receipts")
            return true
        }
        display.debug2("Installed receipts don't match for \(itemName)")
    }
    // if we got this far, we failed all the tests, so the item
    // must not be installed (or we don't have the right info...)
    return false
}

// MARK: - Install-loop guard: the check that follows an install

extension LoopGuard {
    static let restartActionsThatFinalize = ["RequireRestart", "RecommendRestart", "RequireLogout", "RequireShutdown"]

    /// Records an install attempt and, after a success, checks that the item
    /// now reads as installed. One that still wants to install is looping: an
    /// item that needs a restart, shutdown or logout (by its RestartAction, or
    /// because its installer asked for a restart) is remembered until the
    /// machine restarts, any other is paused for the re-probe window with the
    /// reason on record.
    func noteInstall(item: PlistDict, name: String, version: String, success: Bool, restartNeeded: Bool = false) async {
        // OnDemand items are meant to install every time they are requested
        if disabled || isBootstrap || item["OnDemand"] as? Bool ?? false {
            return
        }
        let fingerprint = item["loop_catalog_fingerprint"] as? String
        let trigger = InstallTrigger(plist: item["loop_trigger"] as? PlistDict)
        recordAttempt(name: name, version: version, success: success, catalogFingerprint: fingerprint, trigger: trigger)
        guard success, let check = item["loop_check"] as? PlistDict else {
            return
        }
        // The receipts cache was filled before this install ran; evaluating
        // against it would report the old receipt version and flag every
        // receipts-based item as looping the moment it installs.
        Receipts.shared.invalidate()
        // Likewise the application inventory, which an installs item with no
        // path is looked up in.
        let installsItems = check["installs"] as? [PlistDict] ?? []
        if installsItems.contains(where: { $0["type"] as? String == "application" && $0["path"] == nil }) {
            ApplicationInventory.shared.rescan()
        }
        let status = await installStatus(check)
        guard status.needsAction else {
            return
        }
        let restartAction = item["RestartAction"] as? String ?? "None"
        if restartNeeded || LoopGuard.restartActionsThatFinalize.contains(restartAction) {
            recordPendingRestart(name: name, version: version, catalogFingerprint: fingerprint)
            return
        }
        let reprobeHours = intPref("LoopReprobeHours") ?? LoopGuard.defaultReprobeHours
        let hours = min(reprobeHours > 0 ? reprobeHours : LoopGuard.defaultReprobeHours, maxSuppressionDays * 24)
        display.warning("Looping install detected: \(name) v\(version): \(LoopGuard.nonConvergenceReason); paused for \(LoopGuard.formatDuration(TimeInterval(hours * 3600)))")
        display.warning("Needs install because \(status.trigger?.describe() ?? "an unnamed check")")
        markNonConverged(name: name, version: version, catalogFingerprint: fingerprint, reprobeHours: reprobeHours, trigger: status.trigger)
    }
}
