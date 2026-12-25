//
//  manifests.swift
//  munki
//
//  Created by Greg Neagle on 8/9/24.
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

private let PRIMARY_MANIFEST_TAG = "_primary_manifest_"
private let display = DisplayAndLog.main

enum ManifestError: Error {
    case invalid(_ description: String)
    case notRetrieved(_ description: String)
    case connection(errorCode: Int, description: String)
    case http(errorCode: Int, description: String)
}

extension ManifestError {
    /// True when the manifest could not be fetched because of a transient
    /// network condition (offline, timed out, connection lost). Nothing is wrong
    /// with the manifest or the machine; the next run simply tries again.
    var isTransientNetworkFailure: Bool {
        guard case let .connection(errorCode, _) = self else { return false }
        return FetchError.transientNetworkErrorCodes.contains(errorCode)
    }
}

extension ManifestError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case let .invalid(description):
            return "Manifest is invalid: \(description)"
        case let .notRetrieved(description):
            return "Manifest was not retrieved: \(description)"
        case let .connection(errorCode, description):
            return "There was a connection error: \(errorCode): \(description)"
        case let .http(errorCode, description):
            return "There was an HTTP error: \(errorCode): \(description)"
        }
    }
}

/// a Singleton class to track manifest name -> local path
class Manifests {
    static let shared = Manifests()

    var db: [String: String]

    private init() {
        db = [String: String]()
    }

    func list() -> [String] {
        return Array(db.keys)
    }

    func set(_ name: String, path: String) {
        db[name] = path
    }

    func get(_ name: String) -> String? {
        return db[name]
    }

    func getAll() -> [String: String] {
        return db
    }

    func delete(_ name: String) {
        db[name] = nil
    }
}

/// File extensions to try when fetching manifests.
/// Supports repositories with mixed extension conventions (.yaml, .plist, or extensionless).
private let manifestExtensions = ["", ".yaml", ".plist"]

/// Prepares a local destination for a manifest download. Cached manifests and
/// directories may conflict when repository manifest paths change shape.
func prepareManifestDestination(_ path: String, cacheRoot: String) -> Bool {
    let standardizedPath = (path as NSString).standardizingPath
    let standardizedRoot = (cacheRoot as NSString).standardizingPath
    if standardizedPath == standardizedRoot ||
        !standardizedPath.hasPrefix(standardizedRoot + "/")
    {
        display.error("Manifest directory is outside the manifest cache: \(path)")
        return false
    }

    let parentPath = (standardizedPath as NSString).deletingLastPathComponent
    let relativePath = String(parentPath.dropFirst(standardizedRoot.count + 1))
    var candidatePath = standardizedRoot
    for component in relativePath.split(separator: "/") {
        candidatePath = (candidatePath as NSString).appendingPathComponent(String(component))
        if pathIsSymlink(candidatePath) {
            do {
                try FileManager.default.removeItem(atPath: candidatePath)
            } catch {
                display.error("Could not remove symlink blocking manifest directory creation at \(candidatePath): \(error.localizedDescription)")
                return false
            }
            break
        }
        if !pathExists(candidatePath) {
            break
        }
        if pathIsDirectory(candidatePath) {
            continue
        }
        if !pathIsRegularFile(candidatePath) {
            display.error("Unsupported file type blocks manifest directory creation at \(candidatePath)")
            return false
        }
        do {
            try FileManager.default.removeItem(atPath: candidatePath)
        } catch {
            display.error("Could not remove manifest blocking directory creation at \(candidatePath): \(error.localizedDescription)")
            return false
        }
        break
    }
    if !createMissingDirs(parentPath) {
        return false
    }

    if pathIsSymlink(standardizedPath) {
        do {
            try FileManager.default.removeItem(atPath: standardizedPath)
        } catch {
            display.error("Could not remove symlink blocking manifest download at \(standardizedPath): \(error.localizedDescription)")
            return false
        }
    }
    if !pathExists(standardizedPath) || pathIsRegularFile(standardizedPath) {
        return true
    }
    if !pathIsDirectory(standardizedPath) {
        display.error("Unsupported file type blocks manifest download at \(standardizedPath)")
        return false
    }
    do {
        try FileManager.default.removeItem(atPath: standardizedPath)
    } catch {
        display.error("Could not remove directory blocking manifest download at \(standardizedPath): \(error.localizedDescription)")
        return false
    }
    return true
}

/// Gets a manifest from the server.
/// Tries the exact name first, then falls back to common extensions (.yaml, .plist)
/// if the server does not have it. A server error stops at once.
///
/// Returns:
///    string local path to the downloaded manifest
/// Throws:
///    ManifestError
func getManifest(_ name: String, suppressErrors: Bool = false) throws -> String {
    // have we already retrieved it this session?
    if let manifestLocalPath = Manifests.shared.get(name) {
        return manifestLocalPath
    }

    let manifestCacheRoot = managedInstallsDir(subpath: "manifests")
    let manifestLocalPath = managedInstallsDir(subpath: "manifests/\(name)")
    // make sure the destination is available to store it
    if !prepareManifestDestination(manifestLocalPath, cacheRoot: manifestCacheRoot) {
        throw ManifestError.notRetrieved(
            "Could not prepare local storage for manifest"
        )
    }

    // Determine which extensions to try based on whether name already has one
    let nameHasExtension = [".yaml", ".plist", ".xml"].contains(where: { name.hasSuffix($0) })
    let extensionsToTry = nameHasExtension ? [""] : manifestExtensions

    // try to get the manifest from the server
    let message = "Retrieving list of software for this machine..."
    
    var lastError: Error?
    var notFound: (Int, String)?
    var forbidden: (Int, String)?
    var triedExtension = false
    
    for ext in extensionsToTry {
        let resourceName = name + ext
        
        // Only show "Getting manifest" on first attempt
        if ext.isEmpty {
            display.detail("Getting manifest \(name)...")
        } else {
            triedExtension = true
        }
        
        do {
            _ = try fetchMunkiResource(
                kind: .manifest,
                name: resourceName,
                destinationPath: manifestLocalPath,
                message: message
            )
            // Success - validate and return
            do {
                _ = try detectFileContent(fromFile: manifestLocalPath)
            } catch {
                display.error("Manifest returned for \(resourceName) is invalid.")
                try? FileManager.default.removeItem(atPath: manifestLocalPath)
                throw ManifestError.invalid(
                    "Manifest returned for \(resourceName) is invalid: \(error.localizedDescription)")
            }
            
            // got a valid manifest
            if triedExtension {
                display.detail("Trying with extension, retrieved manifest \(resourceName)")
            } else {
                display.detail("Retrieved manifest \(resourceName)")
            }
            Manifests.shared.set(name, path: manifestLocalPath)
            return manifestLocalPath
            
        } catch let error as ManifestError {
            // we have the manifest and it is bad; that is not a missing manifest
            throw error
        } catch let FetchError.connection(errorCode, description) {
            throw ManifestError.connection(errorCode: errorCode, description: description)
        } catch let error as FetchError where error.isNotFound {
            // silently try the next extension
            notFound = (404, error.localizedDescription)
            continue
        } catch let error as FetchError where error.httpStatusCode == 403 {
            // some web servers and object stores answer 403 for a file they do
            // not have, so try the other extensions, but never call it missing
            forbidden = (403, error.localizedDescription)
            continue
        } catch let error as FetchError where error.httpStatusCode != nil {
            // any other HTTP error - fail immediately
            let errorCode = error.httpStatusCode ?? 0
            if !suppressErrors {
                display.error("Could not retrieve manifest \(resourceName) from the server: \(error.localizedDescription)")
            }
            throw ManifestError.http(errorCode: errorCode, description: error.localizedDescription)
        } catch {
            lastError = error
            // For non-HTTP errors on first attempt, try extensions before failing
            if ext.isEmpty && extensionsToTry.count > 1 {
                continue
            }
            if !suppressErrors {
                display.error("Could not retrieve manifest \(resourceName) from the server: \(error.localizedDescription)")
            }
            throw ManifestError.notRetrieved(error.localizedDescription)
        }
    }

    // All extensions failed
    if let error = lastError {
        if !suppressErrors {
            display.error("Could not retrieve manifest \(name) from the server: \(error.localizedDescription)")
        }
        throw ManifestError.notRetrieved(error.localizedDescription)
    }

    if let (errorCode, description) = forbidden ?? notFound {
        if !suppressErrors {
            display.error("Could not retrieve manifest \(name) from the server: \(description)")
        }
        throw ManifestError.http(errorCode: errorCode, description: description)
    }

    throw ManifestError.notRetrieved("Failed to retrieve manifest \(name)")
}

/// Walks the fallback chain and returns the path and name of the first
/// manifest the server has. Only a manifest the server says it does not have
/// (HTTP 404) moves on to the next name; any other failure is thrown.
func firstAvailableManifest(
    _ identifiers: [String],
    configured clientIdentifier: String,
    fetch: (String) throws -> String
) throws -> (path: String, identifier: String) {
    var manifest = ""
    var resolvedIdentifier = ""
    for (index, identifier) in identifiers.enumerated() {
        let isLastAttempt = index + 1 >= identifiers.count
        display.detail("Requesting manifest \(identifier)...")
        do {
            manifest = try fetch(identifier)
        } catch let ManifestError.http(errorCode, description) where errorCode == 404 {
            // Manifest genuinely isn't on the server — fall through to the next
            // identifier (and ultimately Orphaned/site_default).
            if isLastAttempt {
                // Nothing left to try: surface the 404 with the identifier, since
                // getManifest suppressed its own error output.
                display.error(
                    "Could not retrieve manifest \(identifier) from the server. HTTP error \(errorCode): \(description)")
                throw ManifestError.http(errorCode: errorCode, description: description)
            }
            if identifier == clientIdentifier {
                // The explicitly-configured manifest is missing; degrading to a
                // catch-all fallback is noteworthy.
                display.warning(
                    "Configured manifest \(identifier) not found on server (HTTP 404); falling back...")
            } else {
                // Routine probing of hostname/serial/catch-all candidates — quiet.
                display.detail("Manifest \(identifier) not found...")
            }
            continue
        } catch {
            // Non-404 error (connection, auth, 5xx): log which identifier failed
            // (getManifest suppressed its own output under suppressErrors) and
            // surface it instead of masking a server problem behind the fallback
            // chain. Offline, timed out or connection lost is not a problem with
            // the manifest or the machine, so it is logged, not reported as an
            // error; the caller says the check is deferred.
            if let manifestError = error as? ManifestError,
               manifestError.isTransientNetworkFailure,
               boolPref("SuppressTransientDownloadWarnings") ?? true
            {
                display.info(
                    "Could not reach the Munki server for manifest \(identifier): \(error.localizedDescription)")
            } else {
                display.error(
                    "Could not retrieve manifest \(identifier) from the server: \(error.localizedDescription)")
            }
            throw error
        }
        if !manifest.isEmpty {
            resolvedIdentifier = identifier
            break
        }
    }
    return (manifest, resolvedIdentifier)
}

/// Gets the primary client manifest from the server.
/// Resolves the configured client identifier and tries it first. If that
/// manifest is missing (HTTP 404) it falls through hostname/serial resolution
/// (when no explicit identifier was set) and finally the catch-all "Orphaned"
/// and "site_default" manifests. This means a device whose specific manifest
/// doesn't exist on the server degrades to a known-good fallback instead of
/// failing the entire run with no managed software.
/// Returns its local path and the name it was retrieved as.
/// Can throw all the same errors as getManifest
func getPrimaryManifest(alternateIdentifier: String? = nil) throws -> (path: String, name: String) {
    var clientIdentifier = ""
    if let alternateIdentifier, !alternateIdentifier.isEmpty {
        clientIdentifier = alternateIdentifier
    } else if pref("UseClientCertificate") as? Bool ?? false,
              pref("UseClientCertificateCNAsClientIdentifier") as? Bool ?? false
    {
        clientIdentifier = getClientCertCommonName() ?? ""
    } else {
        clientIdentifier = pref("ClientIdentifier") as? String ?? ""
    }

    // Build the ordered list of identifiers to try.
    var identifiers = [String]()
    if !clientIdentifier.isEmpty {
        // An explicit identifier is configured (the common case) — try it first.
        identifiers.append(clientIdentifier)
    } else {
        // No clientIdentifier specified. Try a variety of possible identifiers.
        display.detail("No client identifier specified. Trying default manifest resolution...")

        let uname_hostname = hostname()
        identifiers.append(uname_hostname) // append hostname

        let shortHostname = uname_hostname.components(separatedBy: ".")[0]
        if !shortHostname.isEmpty, shortHostname != uname_hostname {
            identifiers.append(shortHostname)
        }
        let sn = serialNumber()
        if sn != "UNKNOWN" {
            identifiers.append(sn)
        }
    }
    // Catch-all fallbacks: a 404 on the primary identifier degrades to these
    // rather than failing the run with no manifest at all.
    identifiers.append("Orphaned")
    identifiers.append("site_default")

    let (manifest, resolvedIdentifier) = try firstAvailableManifest(
        identifiers, configured: clientIdentifier
    ) {
        try getManifest($0, suppressErrors: true)
    }

    // record info and return the path and name of the manifest
    Manifests.shared.set(PRIMARY_MANIFEST_TAG, path: manifest)
    Report.shared.record(resolvedIdentifier, to: "ManifestName")
    if !clientIdentifier.isEmpty, resolvedIdentifier != clientIdentifier {
        display.warning(
            "Primary manifest \(clientIdentifier) unavailable; using fallback manifest \(resolvedIdentifier)")
    } else {
        display.detail("Using primary manifest: \(resolvedIdentifier)")
    }
    return (manifest, resolvedIdentifier)
}

/// Removes any manifest files that are no longer in use by this client
func cleanUpManifests() {
    let manifestDir = managedInstallsDir(subpath: "manifests")
    let exceptions = ["SelfServeManifest"]
    let keepList = Manifests.shared.list() + exceptions
    cleanUpDir(manifestDir, keeping: keepList)
}

/// Reads a manifest file, returns a dictionary.
func manifestData(_ path: String) -> PlistDict? {
    if pathExists(path) {
        do {
            if let plist = try detectFileContent(fromFile: path) as? PlistDict {
                return plist
            } else {
                // could not coerce to correct format
                display.error("\(path) is the wrong format")
            }
        } catch let PlistError.readError(description) {
            display.error("file error for \(path): \(description)")
        } catch {
            display.error("file error for \(path): \(error.localizedDescription)")
        }
        // if we get here there's something wrong with the file. Try to remove it
        try? FileManager.default.removeItem(atPath: path)
    } else {
        display.error("\(path) does not exist")
    }
    return nil
}

/// Returns the value for key for a manifest
func getManifestValue(_ path: String, forKey key: String) -> Any? {
    if let manifest = manifestData(path) {
        if let value = manifest[key] {
            return value
        } else {
            display.error("Failed to get manifest value for key: \(key) (\(path))")
        }
    }
    return nil
}

/// Remove the given itemname from the self-serve manifest's managed_uninstalls list
func removeItemFromSelfServeSection(itemname: String, section: String) {
    display.debug1("Removing \(itemname) from SelfServeManifest's \(section)...")
    let manifestPath = managedInstallsDir(subpath: "manifests/SelfServeManifest")
    if !pathExists(manifestPath) {
        display.debug1("\(manifestPath) doesn't exist.")
        return
    }
    guard var manifest = manifestData(manifestPath) else {
        // manifestData displays its own errors
        return
    }
    // section should be a list of strings
    guard var sectionContents = manifest[section] as? [String] else {
        display.debug1("\(manifestPath): missing or invalid \(section)")
        return
    }
    sectionContents = sectionContents.filter {
        $0 != itemname
    }
    manifest[section] = sectionContents
    do {
        try writePlist(manifest, toFile: manifestPath)
    } catch {
        display.debug1("Error writing \(manifestPath): \(error.localizedDescription)")
    }
}

/// Remove the given itemname from the self-serve manifest's managed_installs list
func removeFromSelfServeInstalls(_ itemName: String) {
    removeItemFromSelfServeSection(itemname: itemName, section: "managed_installs")
}

func removeFromSelfServeUninstalls(_ itemName: String) {
    // Remove the given itemname from the self-serve manifest's
    // managed_uninstalls list
    removeItemFromSelfServeSection(itemname: itemName, section: "managed_uninstalls")
}

/// Processes keys in manifests to build the lists of items to install and
/// remove.
///
/// Can be recursive if manifests include other manifests.
/// includeChain holds the names of the manifests that included this one,
/// outermost first. manifestName should be the name other manifests use to
/// include this one; nil means an embedded conditional_items manifest, which
/// has no includable name. An included manifest whose name is already in the
/// chain, or is this manifest's own name, is a circular reference, so it is
/// skipped with a warning.
///
/// manifest can be a path to a manifest file or a dictionary object.
func processManifest(
    _ manifestdata: PlistDict,
    forKey key: String,
    installInfo: inout PlistDict,
    parentCatalogs: [String] = [],
    manifestName: String? = nil,
    includeChain: [String] = []
) async throws {
    let displayName = manifestName ?? "embedded manifest"
    let manifestCatalogs = manifestdata["catalogs"] as? [String] ?? []
    var catalogList = [String]()
    if !manifestCatalogs.isEmpty {
        catalogList = manifestCatalogs
        getCatalogs(catalogList)
    } else if !parentCatalogs.isEmpty {
        catalogList = parentCatalogs
    }

    if catalogList.isEmpty {
        display.warning("Manifest \(displayName) has no catalogs")
        return
    }

    // A catalog that failed to download leaves nothing to look items up in.
    // Without this check, every item in the manifest is reported as missing
    // from the catalog and the one line that matters -- the failed catalog
    // download, already logged as an error -- is buried under one warning per
    // item. A Mac that loses its connection mid-download produced 40 of them.
    // default_installs and featured_items are lists of names that are not
    // looked up in the catalogs, so those are processed regardless.
    if !["default_installs", "featured_items"].contains(key),
       !catalogList.contains(where: { Catalogs.shared.list().contains($0) })
    {
        display.warning("Skipping \(displayName): none of its catalogs (\(catalogList.joined(separator: ", "))) are available this run.")
        return
    }

    // the chain for anything we include contains this manifest, unless it's
    // an embedded (conditional_items) one, which has no includable name
    var chain = includeChain
    if let manifestName {
        chain.append(manifestName)
    }

    // process all included manifests first
    for includedManifestName in manifestdata["included_manifests"] as? [String] ?? [] {
        if includedManifestName.isEmpty {
            continue
        }
        if chain.contains(includedManifestName) {
            display.warning("Circular manifest reference: \((chain + [includedManifestName]).joined(separator: " -> ")). Skipping.")
            continue
        }
        let nestedManifestPath = try getManifest(includedManifestName)
        if stopRequested() {
            return // maybe should throw a StopRequestedException?
        }
        try await processManifest(
            atPath: nestedManifestPath,
            forKey: key,
            installInfo: &installInfo,
            parentCatalogs: catalogList,
            manifestName: includedManifestName,
            includeChain: chain
        )
    }

    // process conditional items
    if let conditionalItems = manifestdata["conditional_items"] as? [PlistDict] {
        display.debug1("** Processing conditional_items in \(displayName)")
        // conditionalitems should be an array of dicts
        // each dict has a predicate; the rest consists of the
        // same keys as a manifest
        for item in conditionalItems {
            guard let predicate = item["condition"] as? String else {
                display.warning("Missing predicate for conditional_item \(item)")
                continue
            }
            if await predicateEvaluatesAsTrue(
                predicate,
                infoObject: predicateInfoObject(),
                additionalInfo: ["catalogs": catalogList]
            ) {
                // use item as the embedded manifest
                try await processManifest(
                    item,
                    forKey: key,
                    installInfo: &installInfo,
                    parentCatalogs: catalogList,
                    includeChain: chain
                )
            }
        }
    }

    if key == "default_installs",
       let itemList = manifestdata[key] as? [String]
    {
        processDefaultInstalls(itemList)
    } else if key == "featured_items",
              let itemList = manifestdata[key] as? [String]
    {
        var featuredItems = installInfo["featured_items"] as? [String] ?? []
        featuredItems += itemList
        featuredItems = Array(Set(featuredItems))
        installInfo["featured_items"] = featuredItems
    } else if let itemList = manifestdata[key] as? [String] {
        for item in itemList {
            if stopRequested() {
                return // or throw?
            }
            if key == "managed_installs" {
                _ = await processInstall(
                    item,
                    catalogList: catalogList,
                    installInfo: &installInfo
                )
            }
            if key == "managed_updates" {
                _ = await processManagedUpdate(
                    item,
                    catalogList: catalogList,
                    installInfo: &installInfo
                )
            }
            if key == "optional_installs" {
                _ = await processOptionalInstall(
                    item,
                    catalogList: catalogList,
                    installInfo: &installInfo
                )
            }
            if key == "optional_uninstalls" {
                await processOptionalUninstall(
                    item,
                    catalogList: catalogList,
                    installInfo: &installInfo
                )
            }
            if key == "managed_uninstalls" {
                _ = await processRemoval(
                    item,
                    catalogList: catalogList,
                    installInfo: &installInfo
                )
            }
        }
    }
}

/// Process a manifest _file_
/// manifestName is the name other manifests use to include this one; it
/// defaults to the file's name. includeChain is as for processManifest above.
func processManifest(
    atPath manifestPath: String,
    forKey key: String,
    installInfo: inout PlistDict,
    parentCatalogs: [String] = [],
    manifestName: String? = nil,
    includeChain: [String] = []
) async throws {
    let name = manifestName ?? pathBaseName(manifestPath)
    display.debug1("** Processing manifest \(name) for \(key)")
    if let manifestdata = manifestData(manifestPath) {
        try await processManifest(
            manifestdata,
            forKey: key,
            installInfo: &installInfo,
            parentCatalogs: parentCatalogs,
            manifestName: name,
            includeChain: includeChain
        )
    }
}
