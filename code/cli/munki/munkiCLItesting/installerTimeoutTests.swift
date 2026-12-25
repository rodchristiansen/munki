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

    private func fakeInstaller(_ body: String) throws -> String {
        let path = try scratchPath()
        try "#!/bin/sh\n\(body)\n".write(toFile: path, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    @Test func aHungInstallerIsStoppedAndNothingElseIsInstalled() async throws {
        defer {
            TimeoutState.shared.installerTimedOut = false
            TimeoutState.shared.somethingTimedOut = false
        }
        let tool = try fakeInstaller("sleep 30")
        let started = Date()
        let retcode = await runInstaller(arguments: [], environment: [:], pkgName: "Hung.pkg", timeout: 1, tool: tool)
        #expect(retcode == PROCESS_TIMED_OUT_EXIT_CODE)
        #expect(Date().timeIntervalSince(started) < 20)
        #expect(TimeoutState.shared.installerTimedOut)
        #expect(TimeoutState.shared.somethingTimedOut)

        let next: PlistDict = ["name": "Next", "version_to_install": "1.0", "installer_type": "nopkg"]
        let (restart, skipped) = await installWithInstallInfo(installList: [next])
        #expect(!restart)
        #expect(skipped.first?["name"] as? String == "Next")
    }

    @Test func anInstallerThatFinishesInTimeKeepsItsExitCode() async throws {
        let tool = try fakeInstaller("exit 3")
        let retcode = await runInstaller(arguments: [], environment: [:], pkgName: "Quick.pkg", timeout: 20, tool: tool)
        #expect(retcode == 3)
    }

    /// An item that reads as installed, in a catalog of its own
    private func addCatalog(_ name: String, _ changes: PlistDict) {
        let pkginfo: PlistDict = [
            "name": name, "version": "1.0", "installer_type": "nopkg",
            "installcheck_script": "#!/bin/sh\nexit 1\n",
        ]
        Catalogs.shared.set("timeout-\(name)", to: makeCatalogDB([pkginfo.merging(changes) { _, new in new }]))
    }

    @Test func theNextCheckInstallsAgainAfterAStoppedPostinstallScript() async throws {
        addCatalog("RetryInstall", ["postinstall_script": "#!/bin/sh\nexit 0\n"])
        var installInfo = PlistDict()
        #expect(await processInstall("RetryInstall", catalogList: ["timeout-RetryInstall"], installInfo: &installInfo))
        #expect((installInfo["managed_installs"] as? [PlistDict])?.first?["installed"] as? Bool == true)

        ScriptRetries.shared.set(true, .install, name: "RetryInstall", version: "1.0")
        installInfo = PlistDict()
        #expect(await processInstall("RetryInstall", catalogList: ["timeout-RetryInstall"], installInfo: &installInfo))
        let item = try #require((installInfo["managed_installs"] as? [PlistDict])?.first)
        #expect(item["installed"] as? Bool == false)
        #expect(item["version_to_install"] as? String == "1.0")
    }

    @Test func theNextCheckRunsAStoppedPostuninstallScriptAgain() async throws {
        // for a removal, exit 1 from installcheck_script would mean installed
        addCatalog("RetryRemoval", [
            "installcheck_script": "#!/bin/sh\nexit 0\n",
            "uninstallable": true, "uninstall_method": "uninstall_script",
            "uninstall_script": "#!/bin/sh\nexit 0\n",
            "postuninstall_script": "#!/bin/sh\nexit 0\n",
            "installer_timeout": 60,
        ])
        var installInfo = PlistDict()
        #expect(await processRemoval("RetryRemoval", catalogList: ["timeout-RetryRemoval"], installInfo: &installInfo))
        #expect((installInfo["removals"] as? [PlistDict])?.first?["installed"] as? Bool == false)

        ScriptRetries.shared.set(true, .removal, name: "RetryRemoval", version: "1.0")
        installInfo = PlistDict()
        #expect(await processRemoval("RetryRemoval", catalogList: ["timeout-RetryRemoval"], installInfo: &installInfo))
        let item = try #require((installInfo["removals"] as? [PlistDict])?.first)
        #expect(item["installed"] as? Bool == true)
        #expect(item["uninstall_method"] as? String == "uninstall_script")
        #expect(item["uninstall_script"] as? String == "#!/bin/sh\nexit 0\n")
        #expect(item["script_retry_version"] as? String == "1.0")
        #expect(item["installer_timeout"] as? Int == 60)
    }
}
