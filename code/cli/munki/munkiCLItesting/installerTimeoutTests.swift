//
//  installerTimeoutTests.swift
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

private func scratchPath() throws -> String {
    try #require(tempFile(), "Can't get a temp file path") + "." + UUID().uuidString
}

struct restartAfterTimeoutTests {
    @Test func noRestartWhenSomethingTimedOutButItIsRemembered() throws {
        let owed = try scratchPath()
        #expect(!restartAllowed(needed: true, onlyUnattended: false, timedOut: true, owedPath: owed))
        // an unattended session cannot restart and must not forget it
        #expect(!restartAllowed(needed: false, onlyUnattended: true, timedOut: false, owedPath: owed))
        #expect(restartAllowed(needed: false, onlyUnattended: false, timedOut: false, owedPath: owed))
        #expect(!restartAllowed(needed: false, onlyUnattended: false, timedOut: false, owedPath: owed))
    }

    @Test func nothingIsOwedIfNoRestartWasNeeded() throws {
        let owed = try scratchPath()
        #expect(!restartAllowed(needed: false, onlyUnattended: false, timedOut: true, owedPath: owed))
        #expect(!restartAllowed(needed: false, onlyUnattended: false, timedOut: false, owedPath: owed))
    }

    @Test func restartIsUnchangedWithoutATimeout() throws {
        let owed = try scratchPath()
        #expect(restartAllowed(needed: true, onlyUnattended: false, timedOut: false, owedPath: owed))
    }
}

struct scriptRetriesTests {
    @Test func recordsAndClearsOneItem() throws {
        let retries = try ScriptRetries(path: scratchPath())
        #expect(!retries.isPending(.install, name: "Foo", version: "1.0"))
        retries.set(true, .install, name: "Foo", version: "1.0")
        #expect(retries.isPending(.install, name: "Foo", version: "1.0"))
        #expect(!retries.isPending(.install, name: "Foo", version: "1.1"))
        #expect(!retries.isPending(.removal, name: "Foo", version: "1.0"))
        retries.set(false, .install, name: "Foo", version: "1.0")
        #expect(!retries.isPending(.install, name: "Foo", version: "1.0"))
    }
}

/// These run real scripts through installItem and uninstallItem
@Suite(.serialized)
struct timedOutItemTests {
    init() throws {
        ScriptRetries.sharedPath = try scratchPath()
    }

    private let hang = "#!/bin/sh\nsleep 30\n"

    @Test func timedOutPostinstallScriptFailsTheItemWithoutARestart() async {
        let item: PlistDict = [
            "name": "Slow", "version_to_install": "1.0", "installer_type": "nopkg",
            "RestartAction": "RequireRestart", "installer_timeout": 1,
            "postinstall_script": hang,
        ]
        let (retcode, restart) = await installItem(item)
        #expect(retcode == PROCESS_TIMED_OUT_EXIT_CODE)
        #expect(!restart)
        #expect(TimeoutState.shared.somethingTimedOut)
        #expect(!TimeoutState.shared.installerTimedOut)
        #expect(ScriptRetries.shared.isPending(.install, name: "Slow", version: "1.0"))

        var fixed = item
        fixed["postinstall_script"] = "#!/bin/sh\nexit 0\n"
        let (secondRetcode, secondRestart) = await installItem(fixed)
        #expect(secondRetcode == 0)
        #expect(secondRestart)
        #expect(!ScriptRetries.shared.isPending(.install, name: "Slow", version: "1.0"))
    }

    @Test func failedPostinstallScriptIsStillNotFatal() async {
        let item: PlistDict = [
            "name": "Grumpy", "version_to_install": "1.0", "installer_type": "nopkg",
            "postinstall_script": "#!/bin/sh\nexit 1\n",
        ]
        let (retcode, _) = await installItem(item)
        #expect(retcode == 0)
    }

    @Test func timedOutPostuninstallScriptFailsTheRemoval() async {
        let item: PlistDict = [
            "name": "Slow", "script_retry_version": "1.0", "installer_timeout": 1,
            "uninstall_method": "uninstall_script",
            "uninstall_script": "#!/bin/sh\nexit 0\n",
            "postuninstall_script": hang,
        ]
        let (retcode, restart) = await uninstallItem(item)
        #expect(retcode == PROCESS_TIMED_OUT_EXIT_CODE)
        #expect(!restart)
        #expect(ScriptRetries.shared.isPending(.removal, name: "Slow", version: "1.0"))
    }
}
