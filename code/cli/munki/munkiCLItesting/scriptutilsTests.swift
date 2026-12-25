//
//  scriptutilsTests.swift
//  munkiCLItesting
//
//  Created by Greg Neagle on 12/24/25.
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

private let SCRIPT_TEXT = """
#!/bin/sh
/bin/echo "Hello, world!"
"""

private let ERROR_SCRIPT_TEXT = """
#!/bin/sh
exit 1
"""

private let SLEEP_SCRIPT_TEXT = """
#!/bin/sh
sleep 5
"""

private let PKGINFO: PlistDict = [
    "postinstall_script": """
    #!/bin/sh
    /bin/echo "Hello, world!"
    """,
    "version_script": """
    #!/bin/sh
    /bin/echo "1.0"
    """,
]

struct createExecutableFileTests {
    @Test func returnsTrue() throws {
        let filePath = try #require(tempFile(), "Can't get a temp file path")
        let success = createExecutableFile(
            atPath: filePath, withStringContents: SCRIPT_TEXT
        )
        #expect(success)
    }
}

struct runScriptTests {
    @Test func returnsZero() async throws {
        let filePath = try #require(tempFile(), "Can't get a temp file path")
        let success = createExecutableFile(
            atPath: filePath, withStringContents: SCRIPT_TEXT
        )
        try #require(success, "Expected to create a file at \(filePath)")
        let exitCode = await runScript(filePath, itemName: "Foo", scriptName: "Bar")
        #expect(exitCode == 0)
    }

    @Test func returnsNonZero() async throws {
        let filePath = try #require(tempFile(), "Can't get a temp file path")
        let success = createExecutableFile(
            atPath: filePath, withStringContents: ERROR_SCRIPT_TEXT
        )
        try #require(success, "Expected to create a file at \(filePath)")
        let exitCode = await runScript(
            filePath, itemName: "Foo", scriptName: "error_script"
        )
        #expect(exitCode != 0)
    }
}

struct runScriptAndReturnResultsTests {
    @Test func returnsExpected() async throws {
        let filePath = try #require(tempFile(), "Can't get a temp file path")
        let success = createExecutableFile(
            atPath: filePath, withStringContents: SCRIPT_TEXT
        )
        try #require(success, "Expected to create a file at \(filePath)")
        let results = await runScriptAndReturnResults(
            filePath, itemName: "Foo", scriptName: "Bar"
        )
        #expect(results.exitcode == 0)
        #expect(results.output == "Hello, world!")
    }

    @Test func timesOut() async throws {
        let filePath = try #require(tempFile(), "Can't get a temp file path")
        let success = createExecutableFile(
            atPath: filePath, withStringContents: SLEEP_SCRIPT_TEXT
        )
        try #require(success, "Expected to create a file at \(filePath)")
        let results = await runScriptAndReturnResults(
            filePath, itemName: "Foo", scriptName: "Bar", timeout: 2
        )
        #expect(results.timedOut == true)
        #expect(results.exitcode != 0)
    }

    @Test func doesntTimeOut() async throws {
        let filePath = try #require(tempFile(), "Can't get a temp file path")
        let success = createExecutableFile(
            atPath: filePath, withStringContents: SLEEP_SCRIPT_TEXT
        )
        try #require(success, "Expected to create a file at \(filePath)")
        let results = await runScriptAndReturnResults(
            filePath, itemName: "Foo", scriptName: "Bar", timeout: 60
        )
        #expect(results.timedOut == false)
        #expect(results.exitcode == 0)
    }
}

struct runEmbeddedScriptTests {
    @Test func returnsZero() async {
        let exitCode = await runEmbeddedScript(
            name: "postinstall_script", pkginfo: PKGINFO
        )
        #expect(exitCode == 0)
    }
}

struct runEmbeddedScriptAndReturnResultsTests {
    @Test func returnsExpected() async {
        let results = await runEmbeddedScriptAndReturnResults(
            name: "version_script", pkginfo: PKGINFO
        )
        #expect(results.exitcode == 0)
        #expect(results.output == "1.0")
    }
}

struct installerTimeoutTests {
    @Test func noTimeoutByDefault() {
        #expect(installerTimeout(for: [:], defaultTimeout: nil) == 0)
        #expect(installerTimeout(for: [:], defaultTimeout: -5) == 0)
        #expect(installerTimeout(for: ["installer_timeout": -5], defaultTimeout: nil) == 0)
    }

    @Test func pkginfoKeyOverridesPreference() {
        #expect(installerTimeout(for: [:], defaultTimeout: 600) == 600)
        #expect(installerTimeout(for: ["installer_timeout": 30], defaultTimeout: 600) == 30)
        #expect(installerTimeout(for: ["installer_timeout": 0], defaultTimeout: 600) == 0)
    }

    /// A pkginfo edited by hand may hold the value as a real or a string
    @Test func acceptsRealAndStringValues() {
        #expect(installerTimeout(for: ["installer_timeout": 90.0], defaultTimeout: 600) == 90)
        #expect(installerTimeout(for: ["installer_timeout": 90.9], defaultTimeout: 600) == 90)
        #expect(installerTimeout(for: ["installer_timeout": "90"], defaultTimeout: 600) == 90)
        #expect(installerTimeout(for: ["installer_timeout": " 0 "], defaultTimeout: 600) == 0)
        #expect(installerTimeout(for: ["installer_timeout": NSNumber(value: 45)], defaultTimeout: 600) == 45)
        #expect(installerTimeout(for: ["installer_timeout": NSNumber(value: 45.5)], defaultTimeout: 600) == 45)
    }

    /// A value that is not a number falls back to the preference
    @Test func ignoresValuesThatAreNotNumbers() {
        #expect(installerTimeout(for: ["installer_timeout": "soon"], defaultTimeout: 600) == 600)
        #expect(installerTimeout(for: ["installer_timeout": ""], defaultTimeout: nil) == 0)
        #expect(installerTimeout(for: ["installer_timeout": ["30"]], defaultTimeout: 600) == 600)
        #expect(installerTimeout(for: ["installer_timeout": Double.infinity], defaultTimeout: 600) == 600)
        #expect(installerTimeout(for: ["installer_timeout": Double.nan], defaultTimeout: 600) == 600)
    }
}

struct runStoppingAfterTimeoutTests {
    private func scriptFile(_ text: String) throws -> String {
        let path = try #require(tempFile(), "Can't get a temp file path")
        try #require(createExecutableFile(atPath: path, withStringContents: text))
        return path
    }

    @Test func scriptFinishingBeforeTimeoutIsNotStopped() async throws {
        let proc = try AsyncProcessRunner(scriptFile("#!/bin/sh\nsleep 1\necho done\nexit 3\n"))
        await proc.run(stoppingAfter: 30)
        #expect(proc.results.timedOut == false)
        #expect(proc.results.exitcode == 3)
        #expect(proc.results.output.contains("done"))
    }

    @Test func zeroTimeoutMeansNoTimeout() async throws {
        let proc = try AsyncProcessRunner(scriptFile("#!/bin/sh\nsleep 1\nexit 0\n"))
        await proc.run(stoppingAfter: 0)
        #expect(proc.results.timedOut == false)
        #expect(proc.results.exitcode == 0)
    }

    @Test func hungScriptAndItsChildrenAreStopped() async throws {
        let pidFile = try #require(tempFile(), "Can't get a temp file path")
        // both the script and its child ignore SIGTERM
        let proc = try AsyncProcessRunner(scriptFile("""
        #!/bin/sh
        trap '' TERM
        /bin/sleep 60 &
        echo $! > "\(pidFile)"
        wait
        """))
        let startTime = get_uptime()
        await proc.run(stoppingAfter: 2, terminationGrace: 1)
        #expect(get_uptime() - startTime < 20)
        #expect(proc.results.timedOut)
        #expect(proc.results.exitcode == PROCESS_TIMED_OUT_EXIT_CODE)
        let pidText = try String(contentsOfFile: pidFile, encoding: .utf8)
        let childPid = try #require(pid_t(pidText.trimmingCharacters(in: .whitespacesAndNewlines)))
        try await Task.sleep(nanoseconds: 500_000_000)
        // the child should no longer exist
        #expect(getpgid(childPid) == -1)
    }

    /// A process that exits when asked to is not waited on for the whole grace period
    @Test func processThatExitsOnSIGTERMReturnsPromptly() async throws {
        let proc = try AsyncProcessRunner(scriptFile("#!/bin/sh\nsleep 60\n"))
        let startTime = get_uptime()
        await proc.run(stoppingAfter: 1, terminationGrace: 60)
        #expect(get_uptime() - startTime < 30)
        #expect(proc.results.timedOut)
        #expect(proc.results.exitcode == PROCESS_TIMED_OUT_EXIT_CODE)
    }

    @Test func runScriptReturnsTimedOutExitCode() async throws {
        let path = try scriptFile("#!/bin/sh\nsleep 60\n")
        let exitCode = await runScript(path, itemName: "Foo", scriptName: "Bar", suppressError: true, timeout: 1)
        #expect(exitCode == PROCESS_TIMED_OUT_EXIT_CODE)
    }
}
