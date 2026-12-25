//
//  itemselectionTests.swift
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

struct selectItemsTests {
    /// Returns a pending install as it appears in InstallInfo.plist
    func install(
        _ name: String,
        version: String = "1.0",
        requires: [String] = [],
        updateFor: [String] = []
    ) -> PlistDict {
        var item: PlistDict = [
            "name": name,
            "version_to_install": version,
            "installed": false,
            "installer_item": "\(name)-\(version).pkg",
        ]
        if !requires.isEmpty {
            item["requires"] = requires
        }
        if !updateFor.isEmpty {
            item["update_for"] = updateFor
        }
        return item
    }

    /// Returns a pending removal as it appears in InstallInfo.plist
    func removal(_ name: String, requires: [String] = [], updateFor: [String] = []) -> PlistDict {
        var item: PlistDict = ["name": name, "installed": true]
        if !requires.isEmpty {
            item["requires"] = requires
        }
        if !updateFor.isEmpty {
            item["update_for"] = updateFor
        }
        return item
    }

    @Test func aNamedInstallIsSelectedAndOthersAreNot() {
        let installInfo: PlistDict = [
            "managed_installs": [install("Firefox"), install("Chrome")],
            "removals": [removal("Skype")],
        ]
        let selection = selectItems(named: ["Firefox"], in: installInfo)
        #expect(selection.installs == ["Firefox"])
        #expect(selection.removals.isEmpty)
        #expect(selection.notPending.isEmpty)
        #expect(selection.notInManifests.isEmpty)
    }

    @Test func severalNamesCanBeGiven() {
        let installInfo: PlistDict = [
            "managed_installs": [install("Firefox"), install("Chrome"), install("Slack")],
            "removals": [removal("Skype"), removal("Zoom")],
        ]
        let selection = selectItems(named: ["Firefox", "Slack", "Zoom"], in: installInfo)
        #expect(selection.installs == ["Firefox", "Slack"])
        #expect(selection.removals == ["Zoom"])
    }

    @Test func namesAreCaseSensitive() {
        let installInfo: PlistDict = ["managed_installs": [install("Firefox")]]
        let selection = selectItems(named: ["firefox"], in: installInfo)
        #expect(selection.installs.isEmpty)
        #expect(selection.notInManifests == ["firefox"])
    }

    @Test func aNameCanIncludeTheVersionToInstall() {
        let installInfo: PlistDict = [
            "managed_installs": [install("Firefox", version: "140.0"), install("Chrome")],
        ]
        #expect(selectItems(named: ["Firefox-140.0"], in: installInfo).installs == ["Firefox"])
        // a different version is not what is pending
        let selection = selectItems(named: ["Firefox-139.0"], in: installInfo)
        #expect(selection.installs.isEmpty)
        #expect(selection.notPending == ["Firefox-139.0"])
    }

    @Test func pendingRequiredItemsAreSelectedToo() {
        let installInfo: PlistDict = [
            "managed_installs": [
                install("Runtime"),
                install("Library", requires: ["Runtime"]),
                install("App", requires: ["Library-1.0", "AlreadyInstalled"]),
                install("Unrelated"),
            ],
        ]
        let selection = selectItems(named: ["App"], in: installInfo)
        #expect(selection.installs == ["App", "Library", "Runtime"])
    }

    @Test func pendingUpdatesForASelectedItemAreSelectedToo() {
        let installInfo: PlistDict = [
            "managed_installs": [
                install("App"),
                install("AppUpdate", updateFor: ["App"]),
                install("AppUpdateHelper"),
                install("AppUpdatePlugin", requires: ["AppUpdateHelper"], updateFor: ["AppUpdate"]),
                install("OtherAppUpdate", updateFor: ["OtherApp"]),
            ],
        ]
        let selection = selectItems(named: ["App"], in: installInfo)
        #expect(selection.installs == ["App", "AppUpdate", "AppUpdatePlugin", "AppUpdateHelper"])
    }

    @Test func aNamedUpdateSelectsTheItemItUpdates() {
        let installInfo: PlistDict = [
            "managed_installs": [
                install("App"),
                install("AppUpdate", updateFor: ["App"]),
                install("Unrelated"),
            ],
        ]
        let selection = selectItems(named: ["AppUpdate"], in: installInfo)
        #expect(selection.installs == ["App", "AppUpdate"])
    }

    @Test func anUpdateSharedWithAnUnselectedPendingItemIsLeftPending() {
        let installInfo: PlistDict = [
            "managed_installs": [
                install("App"),
                install("OtherApp"),
                install("OtherAppHelper", updateFor: ["OtherApp"]),
                install("SharedPlugin", updateFor: ["App", "OtherApp-1.0"]),
                install("AppOnlyUpdate", updateFor: ["App"]),
            ],
        ]
        let selection = selectItems(named: ["App"], in: installInfo)
        #expect(selection.installs == ["App", "AppOnlyUpdate"])
        #expect(selection.updatesNotSelected == ["SharedPlugin": ["OtherApp"]])
    }

    @Test func aSharedUpdateIsSelectedWhenAllTheItemsItUpdatesAre() {
        let installInfo: PlistDict = [
            "managed_installs": [
                install("App"),
                install("OtherApp"),
                install("SharedPlugin", updateFor: ["App", "OtherApp"]),
            ],
        ]
        let selection = selectItems(named: ["OtherApp", "App"], in: installInfo)
        #expect(selection.installs == ["App", "OtherApp", "SharedPlugin"])
        #expect(selection.updatesNotSelected.isEmpty)
    }

    @Test func aSharedUpdateIsSelectedWhenTheOtherItemItUpdatesIsNotPending() {
        let installInfo: PlistDict = [
            "managed_installs": [
                install("App"),
                install("SharedPlugin", updateFor: ["App", "OtherApp"]),
            ],
            "processed_installs": ["App", "OtherApp"],
        ]
        let selection = selectItems(named: ["App"], in: installInfo)
        #expect(selection.installs == ["App", "SharedPlugin"])
        #expect(selection.updatesNotSelected.isEmpty)
    }

    @Test func aSharedUpdateIsSelectedWhenTheOtherItemIsRequiredAnyway() {
        // listed before the items that get OtherApp selected, so this is
        // only right if the selection is repeated until it stops growing
        let installInfo: PlistDict = [
            "managed_installs": [
                install("SharedPlugin", updateFor: ["App", "OtherApp"]),
                install("OtherApp"),
                install("App", requires: ["OtherApp"]),
            ],
        ]
        let selection = selectItems(named: ["App"], in: installInfo)
        #expect(selection.installs == ["App", "OtherApp", "SharedPlugin"])
        #expect(selection.updatesNotSelected.isEmpty)
    }

    @Test func namingASharedUpdateSelectsEveryPendingItemItUpdates() {
        let installInfo: PlistDict = [
            "managed_installs": [
                install("App"),
                install("OtherApp"),
                install("SharedPlugin", updateFor: ["App", "OtherApp"]),
                install("Unrelated"),
            ],
        ]
        let selection = selectItems(named: ["SharedPlugin"], in: installInfo)
        #expect(selection.installs == ["App", "OtherApp", "SharedPlugin"])
        #expect(selection.updatesNotSelected.isEmpty)
    }

    @Test func aMisspelledNameSelectsNothing() {
        let installInfo: PlistDict = [
            "managed_installs": [install("Firefox"), install("Chrome")],
            "removals": [removal("Skype")],
        ]
        for name in ["Firefx", "Firefox ", " ", "*", "Firefox-", "-1.0"] {
            let selection = selectItems(named: [name], in: installInfo)
            #expect(selection.installs.isEmpty)
            #expect(selection.removals.isEmpty)
        }
    }

    @Test func itemsThatRequireASelectedItemAreNotSelectedForInstall() {
        let installInfo: PlistDict = [
            "managed_installs": [
                install("Runtime"),
                install("App", requires: ["Runtime"]),
            ],
        ]
        let selection = selectItems(named: ["Runtime"], in: installInfo)
        #expect(selection.installs == ["Runtime"])
    }

    @Test func removalsOfDependentItemsAreSelectedToo() {
        let installInfo: PlistDict = [
            "removals": [
                removal("Plugin", updateFor: ["App"]),
                removal("App", requires: ["Runtime"]),
                removal("Runtime"),
                removal("Unrelated"),
            ],
        ]
        #expect(selectItems(named: ["Runtime"], in: installInfo).removals == ["Runtime", "App", "Plugin"])
        // removing an item does not remove the items it requires
        #expect(selectItems(named: ["Plugin"], in: installInfo).removals == ["Plugin"])
    }

    @Test func itemsThatNeedNoActionAreNotSelected() {
        var installed = install("Firefox")
        installed["installed"] = true
        var notInstalled = removal("Skype")
        notInstalled["installed"] = false
        let installInfo: PlistDict = [
            "managed_installs": [installed],
            "removals": [notInstalled],
            "processed_installs": ["Firefox"],
            "processed_uninstalls": ["Skype"],
        ]
        let selection = selectItems(named: ["Firefox", "Skype"], in: installInfo)
        #expect(selection.installs.isEmpty)
        #expect(selection.removals.isEmpty)
        #expect(selection.notPending == ["Firefox", "Skype"])
        #expect(selection.notInManifests.isEmpty)
    }

    @Test func namesThatSelectNothingAreSortedByWhetherTheyAreInTheManifests() {
        let installInfo: PlistDict = [
            "managed_installs": [install("Chrome")],
            "processed_installs": ["Chrome", "Firefox"],
            "managed_updates": ["Slack"],
            "optional_installs": [["name": "Zoom", "installed": false] as PlistDict],
        ]
        let selection = selectItems(
            named: ["Firefox", "Slack-4.0", "Zoom", "NotInAnyManifest", "Chrome"],
            in: installInfo
        )
        #expect(selection.installs == ["Chrome"])
        #expect(selection.notPending == ["Firefox", "Slack-4.0", "Zoom"])
        #expect(selection.notInManifests == ["NotInAnyManifest"])
    }

    @Test func anOptionalInstallThatWasNotChosenIsNotSelected() {
        // an optional install only becomes a pending install when it has
        // been chosen in Managed Software Center; naming it changes nothing
        let installInfo: PlistDict = [
            "managed_installs": [install("Chrome")],
            "optional_installs": [install("Zoom")],
        ]
        let selection = selectItems(named: ["Zoom"], in: installInfo)
        #expect(selection.installs.isEmpty)
        #expect(selection.removals.isEmpty)
        #expect(selection.notPending == ["Zoom"])
    }

    @Test func emptyInstallInfoSelectsNothing() {
        let selection = selectItems(named: ["Firefox"], in: PlistDict())
        #expect(selection == ItemSelection(notInManifests: ["Firefox"]))
    }
}
