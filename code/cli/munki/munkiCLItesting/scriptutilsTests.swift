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

struct scriptWarningTextTests {
    @Test func markerAtLineStartReturnsText() {
        #expect(scriptWarningText(fromLine: "MUNKI-WARNING: needs a restart") == "needs a restart")
    }

    @Test func noSpaceAfterMarkerReturnsText() {
        #expect(scriptWarningText(fromLine: "MUNKI-WARNING:needs a restart") == "needs a restart")
    }

    @Test func surroundingWhitespaceIsTrimmed() {
        #expect(scriptWarningText(fromLine: "  \tMUNKI-WARNING:   spaced reason \t ") == "spaced reason")
    }

    @Test func colonsInTextAreKept() {
        #expect(scriptWarningText(fromLine: "MUNKI-WARNING: disk: 2 GB free") == "disk: 2 GB free")
    }

    @Test(arguments: ["MUNKI-WARNING:", "MUNKI-WARNING:   ", "  MUNKI-WARNING: \t"])
    func emptyTextReturnsNil(line: String) {
        #expect(scriptWarningText(fromLine: line) == nil)
    }

    @Test(arguments: [
        "",
        "Hello, world!",
        "note MUNKI-WARNING: buried in a longer line",
        "echo 'MUNKI-WARNING: quoted'",
        "munki-warning: wrong case",
        "MUNKI-WARNING no colon",
        "MUNKI WARNING: no hyphen",
    ])
    func otherLinesReturnNil(line: String) {
        #expect(scriptWarningText(fromLine: line) == nil)
    }

    @Test func multipleWarningsAreAllFound() {
        let output = """
        Starting
        MUNKI-WARNING: first reason
        still working MUNKI-WARNING: not this one
        MUNKI-WARNING: second reason
        MUNKI-WARNING:
        Done
        """
        let warnings = output.components(separatedBy: .newlines)
            .compactMap { scriptWarningText(fromLine: $0) }
        #expect(warnings == ["first reason", "second reason"])
    }
}

struct scriptRunnerWarningTests {
    private func scriptFile(_ text: String) throws -> String {
        let filePath = try #require(tempFile(), "Can't get a temp file path")
        let success = createExecutableFile(atPath: filePath, withStringContents: text)
        try #require(success, "Expected to create a file at \(filePath)")
        return filePath
    }

    /// Runs the script the way runScript() does and returns the runner
    private func run(_ text: String, warningLabel: String?) async throws -> ScriptRunner {
        let proc = try ScriptRunner(scriptFile(text))
        proc.warningLabel = warningLabel
        await proc.run()
        proc.processRemainingOutput()
        return proc
    }

    @Test func stdoutWarningsAreCollected() async throws {
        let proc = try await run("""
        #!/bin/sh
        /bin/echo "MUNKI-WARNING: first warning"
        /bin/echo "some other output"
        /bin/echo "not a MUNKI-WARNING: line"
        /bin/echo "  MUNKI-WARNING:  second warning  "
        """, warningLabel: "postinstall_script for Foo")
        #expect(proc.results.exitcode == 0)
        #expect(proc.warnings == ["first warning", "second warning"])
    }

    @Test func warningWithoutTrailingNewlineIsCollected() async throws {
        let proc = try await run("""
        #!/bin/sh
        /bin/echo "MUNKI-WARNING: first warning"
        /usr/bin/printf "MUNKI-WARNING: last warning"
        """, warningLabel: "postinstall_script for Foo")
        #expect(proc.warnings == ["first warning", "last warning"])
    }

    @Test func warningLinesStayInCapturedOutput() async throws {
        let proc = try await run("""
        #!/bin/sh
        /bin/echo "MUNKI-WARNING: first warning"
        """, warningLabel: "postinstall_script for Foo")
        #expect(proc.results.output.contains("MUNKI-WARNING: first warning"))
    }

    @Test func exitCodeIsUnchangedByWarning() async throws {
        let proc = try await run("""
        #!/bin/sh
        /bin/echo "MUNKI-WARNING: failing warning"
        exit 3
        """, warningLabel: "preinstall_script for Foo")
        #expect(proc.results.exitcode == 3)
        #expect(proc.warnings == ["failing warning"])
    }

    @Test func stderrMarkerIsNotAWarning() async throws {
        let proc = try await run("""
        #!/bin/sh
        /bin/echo "MUNKI-WARNING: stderr warning" >&2
        """, warningLabel: "postinstall_script for Foo")
        #expect(proc.warnings.isEmpty)
    }

    @Test func noWarningsWithoutLabel() async throws {
        let proc = try await run("""
        #!/bin/sh
        /bin/echo "MUNKI-WARNING: check script warning"
        """, warningLabel: nil)
        #expect(proc.warnings.isEmpty)
    }
}

/// These feed output to a ScriptRunner directly, the way the pipe handler
/// does, so the chunk boundaries are known
struct scriptRunnerOutputChunkTests {
    private func runner() -> ScriptRunner {
        let proc = ScriptRunner("/usr/bin/true")
        proc.warningLabel = "postinstall_script for Foo"
        return proc
    }

    @Test func markerSplitAcrossChunksIsOneWarning() {
        let proc = runner()
        proc.processOutput("before\nMUNKI-WAR")
        proc.processOutput("NING: split ")
        proc.processOutput("warning\nafter\n")
        proc.processRemainingOutput()
        #expect(proc.warnings == ["split warning"])
    }

    @Test func markerInTheMiddleOfASplitLineIsNotAWarning() {
        let proc = runner()
        proc.processOutput("note ")
        proc.processOutput("MUNKI-WARNING: not at the line start\n")
        proc.processRemainingOutput()
        #expect(proc.warnings.isEmpty)
    }

    @Test func crlfLineEndingsAreHandled() {
        let proc = runner()
        proc.processOutput("MUNKI-WARNING: first\r\n")
        proc.processOutput("some output\r\nMUNKI-WARNING: second\r\n")
        proc.processOutput("MUNKI-WARNING: third\r\n")
        proc.processRemainingOutput()
        #expect(proc.warnings == ["first", "second", "third"])
    }

    @Test func chunkEndingInCRLFLeavesNoRemainder() {
        let proc = runner()
        let (lines, remainder) = proc.linesAndRemainderOf("one\r\ntwo\r\n")
        #expect(lines == ["one", "two"])
        #expect(remainder.isEmpty)
    }

    @Test func veryLongWarningLineIsKeptWhole() {
        let proc = runner()
        let text = String(repeating: "x", count: 100_000)
        proc.processOutput("MUNKI-WARNING: " + String(text.prefix(60000)))
        proc.processOutput(String(text.dropFirst(60000)) + "\n")
        proc.processRemainingOutput()
        #expect(proc.warnings == [text])
    }

    @Test func warningsOverTheLimitAreCountedNotRaised() {
        let proc = runner()
        let lineCount = MAX_SCRIPT_WARNINGS + 5000
        let output = (1 ... lineCount).map { "MUNKI-WARNING: warning \($0)\n" }.joined()
        proc.processOutput(output)
        #expect(proc.warnings.count == MAX_SCRIPT_WARNINGS)
        #expect(proc.warnings.first == "warning 1")
        #expect(proc.warnings.last == "warning \(MAX_SCRIPT_WARNINGS)")
        #expect(proc.unraisedWarningCount == 5000)
        // the lines are still all in the captured output
        #expect(proc.results.output == output)
    }

    @Test func noWarningsWithoutLabel() {
        let proc = ScriptRunner("/usr/bin/true")
        proc.processOutput("MUNKI-WARNING: a warning\nMUNKI-WARNING: another")
        proc.processRemainingOutput()
        #expect(proc.warnings.isEmpty)
        #expect(proc.unraisedWarningCount == 0)
    }
}

struct runScriptWarningTests {
    /// Runs a script that flags a warning with the given text, and returns
    /// whether that warning was added to the report
    private func warningIsReported(
        text: String, suppressError: Bool = false, flagsWarnings: Bool
    ) async throws -> Bool {
        let filePath = try #require(tempFile(), "Can't get a temp file path")
        let success = createExecutableFile(
            atPath: filePath,
            withStringContents: """
            #!/bin/sh
            /bin/echo "MUNKI-WARNING: \(text)"
            """
        )
        try #require(success, "Expected to create a file at \(filePath)")
        _ = await runScript(
            filePath, itemName: "Foo", scriptName: "Bar",
            suppressError: suppressError, flagsWarnings: flagsWarnings
        )
        let warnings = Report.shared.retrieve(key: "Warnings") as? [String] ?? []
        return warnings.contains("WARNING: Bar for Foo: \(text)")
    }

    @Test func warningIsRaisedWhenAskedFor() async throws {
        #expect(try await warningIsReported(text: "opted in 7c1f", flagsWarnings: true))
    }

    @Test func warningIsNotRaisedByDefault() async throws {
        #expect(try await !warningIsReported(text: "not opted in 2b9e", flagsWarnings: false))
        #expect(try await !warningIsReported(
            text: "check script 5d40", suppressError: true, flagsWarnings: false
        ))
    }

    @Test func exitCodesAreUnchangedByWarnings() async throws {
        for (status, suppressError) in [(0, false), (3, false), (0, true), (1, true)] {
            let filePath = try #require(tempFile(), "Can't get a temp file path")
            let success = createExecutableFile(
                atPath: filePath,
                withStringContents: """
                #!/bin/sh
                /bin/echo "MUNKI-WARNING: a warning"
                exit \(status)
                """
            )
            try #require(success, "Expected to create a file at \(filePath)")
            let exitCode = await runScript(
                filePath, itemName: "Foo", scriptName: "Bar",
                suppressError: suppressError, flagsWarnings: !suppressError
            )
            #expect(exitCode == status)
        }
    }
}
