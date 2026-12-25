//
//  itemselection.swift
//  munki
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

/// The pending installs and removals selected by a list of item names,
/// as given with the --item option of managedsoftwareupdate
struct ItemSelection: Equatable {
    /// names of the pending installs to process
    var installs = Set<String>()
    /// names of the pending removals to process
    var removals = Set<String>()
    /// pending updates for a selected install that were not selected, because
    /// they are also an update for a pending install that was not selected.
    /// Maps the name of each such update to the names of those installs.
    var updatesNotSelected = [String: [String]]()
    /// requested names that are in the manifests for this machine,
    /// but that have no pending install or removal
    var notPending = [String]()
    /// requested names that are not in the manifests for this machine
    var notInManifests = [String]()
}

/// Returns the names of an item's prerequisites (requires and update_for)
private func prerequisiteNames(_ item: PlistDict) -> [String] {
    var prerequisites = item["requires"] as? [String] ?? [String]()
    prerequisites += item["update_for"] as? [String] ?? [String]()
    return prerequisites.map { nameAndVersion($0, onlySplitOnHyphens: true).0 }
}

/// Selects pending installs and removals from installInfo by name.
///
/// This can only narrow what a run does: items are selected from the installs
/// and removals an updatecheck has already decided are needed, so a name that
/// is not pending selects nothing.
///
/// A requested name matches the name of an item, or its name and the version
/// to be installed joined with a hyphen ("name-version").
///
/// Since items can't correctly be installed or removed on their own:
///   - a selected install also selects the pending installs it requires or is
///     an update_for, and the pending installs that are an update_for it
///   - but an update is not selected just because it is an update_for a
///     selected install if it is also an update_for another pending install
///     that is not selected. Installing it would mean installing that other
///     item as well, which nobody asked for, so it is left pending and
///     reported in updatesNotSelected.
///   - a selected removal also selects the pending removals that require it or
///     are an update_for it, since those must be removed first
func selectItems(named requestedNames: [String], in installInfo: PlistDict) -> ItemSelection {
    func name(_ item: PlistDict) -> String {
        return item["name"] as? String ?? ""
    }
    func matches(_ item: PlistDict, _ requestedName: String) -> Bool {
        if requestedName == name(item) {
            return true
        }
        if let version = item["version_to_install"] as? String {
            return requestedName == "\(name(item))-\(version)"
        }
        return false
    }
    func updateForNames(_ item: PlistDict) -> [String] {
        return (item["update_for"] as? [String] ?? []).map {
            nameAndVersion($0, onlySplitOnHyphens: true).0
        }
    }
    func isRequested(_ item: PlistDict) -> Bool {
        return requestedNames.contains { matches(item, $0) }
    }

    // these are the same lists doInstallsAndRemovals() acts on
    let installList = (installInfo["managed_installs"] as? [PlistDict] ?? []).filter {
        !($0["installed"] as? Bool ?? false)
    }
    let removalList = (installInfo["removals"] as? [PlistDict] ?? []).filter {
        $0["installed"] as? Bool ?? false
    }

    var selection = ItemSelection()

    selection.installs = Set(installList.filter(isRequested).map(name))
    let pendingInstallNames = Set(installList.map(name))
    var selectedCount = -1
    while selectedCount != selection.installs.count {
        selectedCount = selection.installs.count
        for item in installList {
            if selection.installs.contains(name(item)) {
                // also select any pending prerequisites of this item
                selection.installs.formUnion(
                    prerequisiteNames(item).filter { pendingInstallNames.contains($0) }
                )
            } else {
                // select this item if it's an update for a selected item,
                // unless that would pull in some other pending item
                let updateFor = updateForNames(item)
                if updateFor.contains(where: { selection.installs.contains($0) }),
                   !updateFor.contains(where: {
                       pendingInstallNames.contains($0) && !selection.installs.contains($0)
                   })
                {
                    selection.installs.insert(name(item))
                }
            }
        }
    }
    for item in installList where !selection.installs.contains(name(item)) {
        let updateFor = updateForNames(item)
        if updateFor.contains(where: { selection.installs.contains($0) }) {
            selection.updatesNotSelected[name(item)] = updateFor.filter {
                pendingInstallNames.contains($0) && !selection.installs.contains($0)
            }
        }
    }

    selection.removals = Set(removalList.filter(isRequested).map(name))
    selectedCount = -1
    while selectedCount != selection.removals.count {
        selectedCount = selection.removals.count
        for item in removalList where !selection.removals.contains(name(item)) {
            // select this item if it requires (or is an update for) a selected item
            if prerequisiteNames(item).contains(where: { selection.removals.contains($0) }) {
                selection.removals.insert(name(item))
            }
        }
    }

    // sort out the requested names that didn't select anything
    var manifestNames = Set((installList + removalList).map(name))
    for key in ["processed_installs", "processed_uninstalls", "managed_updates"] {
        manifestNames.formUnion(installInfo[key] as? [String] ?? [])
    }
    for key in ["optional_installs", "problem_items"] {
        manifestNames.formUnion((installInfo[key] as? [PlistDict] ?? []).map(name))
    }
    for requestedName in requestedNames {
        if (installList + removalList).contains(where: { matches($0, requestedName) }) {
            continue
        }
        if manifestNames.contains(requestedName) ||
            manifestNames.contains(nameAndVersion(requestedName, onlySplitOnHyphens: true).0)
        {
            selection.notPending.append(requestedName)
        } else {
            selection.notInManifests.append(requestedName)
        }
    }
    return selection
}
