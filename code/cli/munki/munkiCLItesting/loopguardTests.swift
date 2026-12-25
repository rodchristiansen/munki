//
//  loopguardTests.swift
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

final class LoopGuardTests {
    private func makeTempRoot() -> String {
        let root = NSTemporaryDirectory() + "loopguard-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
        return root
    }

    /// A guard with a controllable clock and no bootstrap flag.
    private func makeGuard(_ root: String, disabled: Bool = false, bootstrap: Bool = false, maxDays: Int = 7) -> LoopGuard {
        let clock = Clock()
        let g = LoopGuard(baseDir: root, isBootstrap: bootstrap, disabled: disabled, maxSuppressionDays: maxDays,
                          now: { clock.now }, bootTime: { clock.boot })
        clocks[ObjectIdentifier(g)] = clock
        return g
    }

    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var boot = Date(timeIntervalSince1970: 1_799_000_000)
    }

    private var clocks = [ObjectIdentifier: Clock]()

    private func clock(_ g: LoopGuard) -> Clock { clocks[ObjectIdentifier(g)]! }

    private let trigger = InstallTrigger.from(
        reasonCode: "version_outdated", detectionMethod: "installs_array",
        detail: "installs[0] application /Applications/Foo.app: CFBundleShortVersionString 1.0 is older than the catalog's 1.1",
        installedVersion: "1.0"
    )!

    /// Records `count` attempts, each in its own session, one minute apart.
    private func attempts(_ g: LoopGuard, name: String = "Foo", version: String = "1.1", count: Int, spacing: TimeInterval = 60, trigger: InstallTrigger? = nil) {
        for i in 0 ..< count {
            g.setCurrentSession(id: "2026-08-30-\(String(format: "%04d", i))")
            g.recordAttempt(name: name, version: version, success: true, catalogFingerprint: "fp1", trigger: trigger)
            clock(g).now = clock(g).now.addingTimeInterval(spacing)
        }
    }

    @Test func newGuardSuppressesNothing() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        #expect(g.shouldSuppress(name: "Foo", version: "1.0").suppress == false)
        #expect(g.shouldSuppress(name: "", version: "1.0").suppress == false)
        #expect(g.suppressedPackages().isEmpty)
    }

    @Test func onDemandRequestsDoNotCreateLoopSuppression() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        let request = InstallTrigger.from(reasonCode: "on_demand", detectionMethod: "none", detail: "Explicit request")!
        attempts(g, name: "RequestedAction", count: 9, trigger: request)
        #expect(g.packageState(name: "RequestedAction") == nil)
        #expect(g.suppressedReport().isEmpty)
        attempts(g, count: 3, trigger: trigger)
        #expect(g.suppressedReport().map(\.packageName) == ["Foo"])
    }

    @Test func onDemandRecordInStateIsLeftAloneAndNotReportedAsAPause() throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let stamp = Date(timeIntervalSince1970: 1_800_000_000)
        var legacy = PackageLoopState(packageName: "RequestedAction")
        legacy.lastVersion = "1.1"
        legacy.suppressedUntil = stamp.addingTimeInterval(86400)
        legacy.suppressionReason = "installed 9 times across 9 sessions"
        legacy.trigger = InstallTrigger.from(reasonCode: "on_demand", detectionMethod: "none", detail: "Explicit request")
        let reports = (root as NSString).appendingPathComponent("reports")
        try FileManager.default.createDirectory(atPath: reports, withIntermediateDirectories: true)
        let statePath = (reports as NSString).appendingPathComponent("state.json")
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let saved = try encoder.encode(LoopGuardStateFile(loopGuard: LoopGuardState(packages: ["requestedaction": legacy])))
        try saved.write(to: URL(fileURLWithPath: statePath))
        let g = makeGuard(root)
        #expect(g.packageState(name: "RequestedAction")?.suppressedUntil == legacy.suppressedUntil)
        #expect(g.suppressedReport().isEmpty)
        #expect(try Data(contentsOf: URL(fileURLWithPath: statePath)) == saved)
        attempts(g, count: 3, trigger: trigger)
        #expect(g.suppressedReport().map(\.packageName) == ["Foo"])
    }

    @Test func rapidFireThreeInstallsWithinTwoHoursSuppressesForTwelveHours() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 3, trigger: trigger)
        let result = g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1", trigger: trigger)
        #expect(result.suppress)
        #expect(result.reason.hasPrefix("Looping install detected: Foo v1.1: 3 installs within 2 hours; paused for 11h"))
        #expect(!result.reason.contains("Needs install because"))
        let until = g.packageState(name: "foo")?.suppressedUntil
        #expect(until != nil)
        let cause = g.suppressionCause(name: "Foo")
        #expect(cause == "Needs install because installs[0] application /Applications/Foo.app: CFBundleShortVersionString 1.0 is older than the catalog's 1.1 [version_outdated, unchanged over all 3 attempts]")
    }

    @Test func sameVersionTiersEscalateWithAttempts() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        // spread attempts beyond the rapid-fire window
        attempts(g, count: 3, spacing: 3 * 3600)
        var state = g.packageState(name: "Foo")!
        #expect(state.suppressionReason == "installed 3 times across 3 sessions")
        #expect(abs(state.suppressedUntil!.timeIntervalSince(clock(g).now) - 6 * 3600) < 3600 * 3 + 1)
        g.clearLoop(name: "Foo")
        attempts(g, count: 5, spacing: 3 * 3600)
        state = g.packageState(name: "Foo")!
        #expect(state.suppressionReason == "installed 5 times across 5 sessions")
        g.clearLoop(name: "Foo")
        attempts(g, count: 8, spacing: 3 * 3600)
        state = g.packageState(name: "Foo")!
        #expect(state.suppressionReason == "installed 8 times across 8 sessions")
        #expect(state.suppressedUntil!.timeIntervalSince(clock(g).now) > 6 * 86400)
    }

    @Test func expiredWindowRetriesThenEscalates() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 3)
        #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress)
        clock(g).now = clock(g).now.addingTimeInterval(13 * 3600)
        let retry = g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1")
        #expect(retry.suppress == false)
        #expect(g.packageState(name: "Foo")?.suppressionCycles == 1)
        #expect(g.packageState(name: "Foo")?.attemptCount == 0)
        attempts(g, count: 3)
        let again = g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1")
        #expect(again.suppress)
        #expect(again.reason.contains("escalated to 1d 0h after 1 prior suppression window(s)"))
    }

    /// Records spaced reruns, checking the gate before each one the way a run does.
    private func spacedReruns(_ g: LoopGuard, count: Int, spacing: TimeInterval) -> [Bool] {
        var suppressed = [Bool]()
        for i in 0 ..< count {
            suppressed.append(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress)
            g.setCurrentSession(id: "rerun-\(i)")
            g.recordAttempt(name: "Foo", version: "1.1", success: true, catalogFingerprint: "fp1", trigger: trigger)
            clock(g).now = clock(g).now.addingTimeInterval(spacing)
        }
        suppressed.append(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress)
        return suppressed
    }

    @Test func dailyRerunsForTenDaysNeverTrip() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        let suppressed = spacedReruns(g, count: 10, spacing: 86400)
        #expect(!suppressed.contains(true))
        let state = g.packageState(name: "Foo")!
        #expect(state.suppressedUntil == nil)
        #expect(state.attemptCount <= 2)
        #expect(state.sessionCount <= 2)
    }

    @Test func weeklyAndPostUpdateRerunsNeverTrip() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        #expect(!spacedReruns(g, count: 10, spacing: 7 * 86400).contains(true))
        #expect(g.packageState(name: "Foo")?.attemptCount ?? 0 <= 1)
    }

    @Test func attemptsOlderThanTheWindowArePrunedFromPersistedState() throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 2, spacing: 3600)
        #expect(g.packageState(name: "Foo")?.attemptCount == 2)
        clock(g).now = clock(g).now.addingTimeInterval(25 * 3600)
        #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress == false)
        let state = g.packageState(name: "Foo")!
        #expect(state.attemptCount == 0)
        #expect(state.sessionCount == 0)
        #expect(state.versionAttempts.isEmpty)
        #expect(state.attempts?.isEmpty == true)

        let data = try #require(FileManager.default.contents(atPath: "\(root)/reports/state.json"))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let foo = try #require(((json["loop_guard"] as? [String: Any])?["packages"] as? [String: Any])?["foo"] as? [String: Any])
        #expect((foo["attempts"] as? [Any])?.isEmpty == true)

        // one more install the next day is one install, not the third
        attempts(g, count: 1)
        #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress == false)
        #expect(g.packageState(name: "Foo")?.attemptCount == 1)
    }

    @Test func lifetimeTotalsFromAnOlderStateFileAreForgotten() throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        // the shape written before the counting window: lifetime totals, no attempt list
        let legacy = """
        {"loop_guard":{"packages":{"cleanscripts":{
          "package_name":"CleanScripts","attempt_count":3,"session_count":10,
          "last_version":"1.0","catalog_fingerprint":"fp1","last_success":true,
          "suppression_reason":"","version_attempts":{"1.0":3},
          "recent_timestamps":[],"processed_sessions":["a","b","c","d","e","f","g","h","i","j"],
          "suppression_cycles":0,"trigger_counts":{}
        }}}}
        """
        try FileManager.default.createDirectory(atPath: "\(root)/reports", withIntermediateDirectories: true)
        try Data(legacy.utf8).write(to: URL(fileURLWithPath: "\(root)/reports/state.json"))
        let g = makeGuard(root)
        // nothing in the entry is worth keeping, so it is dropped
        #expect(g.packageState(name: "CleanScripts") == nil)
        g.setCurrentSession(id: "after-upgrade")
        g.recordAttempt(name: "CleanScripts", version: "1.0", success: true, catalogFingerprint: "fp1")
        #expect(g.shouldSuppress(name: "CleanScripts", version: "1.0", catalogFingerprint: "fp1").suppress == false)
    }

    @Test func threeInstallsInConsecutiveHourlySessionsTrip() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 3, spacing: 3600)
        let result = g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1")
        #expect(result.suppress)
        #expect(result.reason.contains("Looping install detected: Foo v1.1"))
    }

    @Test func escalationStillClimbsToTheCapForARealLoop() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 3)
        #expect(g.packageState(name: "Foo")?.suppressionReason == "3 installs within 2 hours")
        // first window (12h) expires, the loop resumes: floored at 24h
        clock(g).now = clock(g).now.addingTimeInterval(13 * 3600)
        #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress == false)
        attempts(g, count: 3)
        #expect(g.packageState(name: "Foo")?.suppressionReason.contains("escalated to 1d 0h after 1 prior") == true)
        // second window expires, the loop resumes again: floored at the 7-day cap
        clock(g).now = clock(g).now.addingTimeInterval(25 * 3600)
        #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress == false)
        attempts(g, count: 3)
        let state = g.packageState(name: "Foo")!
        #expect(state.suppressionCycles == 2)
        #expect(state.suppressionReason.contains("escalated to 7d 0h after 2 prior"))
        #expect(state.suppressedUntil!.timeIntervalSince(clock(g).now) > 6 * 86400)
    }

    @Test func clearLoopAndClearAll() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 3)
        attempts(g, name: "Bar", count: 3)
        #expect(g.clearLoop(name: "Nope") == false)
        #expect(g.clearLoop(name: "FOO"))
        #expect(g.shouldSuppress(name: "Foo", version: "1.1").suppress == false)
        #expect(g.clearAll() == 1)
        #expect(g.suppressedPackages().isEmpty)
    }

    @Test func statePersistsAcrossInstancesAndCorruptStateStartsClean() throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 3, trigger: trigger)
        let data = try #require(FileManager.default.contents(atPath: "\(root)/reports/state.json"))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let wrapper = try #require(json["loop_guard"] as? [String: Any])
        let packages = try #require(wrapper["packages"] as? [String: Any])
        let foo = try #require(packages["foo"] as? [String: Any])
        #expect(foo["catalog_fingerprint"] as? String == "fp1")
        #expect((foo["trigger"] as? [String: Any])?["reason_code"] as? String == "version_outdated")

        let g2 = makeGuard(root)
        #expect(g2.packageState(name: "Foo")?.attemptCount == 3)
        #expect(g2.packageState(name: "Foo")?.trigger == trigger)
        #expect(g2.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress)

        try Data("not json".utf8).write(to: URL(fileURLWithPath: "\(root)/reports/state.json"))
        let g3 = makeGuard(root)
        #expect(g3.packageState(name: "Foo") == nil)
    }

    @Test func bootstrapAndDisabledNeverSuppress() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 3)
        #expect(makeGuard(root, bootstrap: true).shouldSuppress(name: "Foo", version: "1.1").suppress == false)
        let disabled = makeGuard(root, disabled: true)
        #expect(disabled.shouldSuppress(name: "Foo", version: "1.1").suppress == false)
        disabled.recordAttempt(name: "Baz", version: "1", success: true)
        #expect(disabled.packageState(name: "Baz") == nil)
    }

    @Test func selfReportedWarningDoesNotCountAsAnAttempt() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        for _ in 0 ..< 3 {
            g.recordAttempt(name: "Foo", version: "1.1", success: true, selfReportedWarning: true)
        }
        #expect(g.packageState(name: "Foo") == nil)
    }

    @Test func catalogChangeAutoClearsAndResetsHistory() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 3, trigger: trigger)
        #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress)
        let same = g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1")
        #expect(same.suppress)
        let changed = g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp2")
        #expect(changed.suppress == false)
        #expect(changed.reason == "Auto-cleared: catalog changed (pkgsinfo fields updated, same version 1.1)")
        let state = g.packageState(name: "Foo")!
        #expect(state.attemptCount == 0)
        #expect(state.processedSessions.isEmpty)
        #expect(state.triggerCounts.isEmpty)
        #expect(state.trigger == nil)
        #expect(state.suppressionCycles == 0)

        attempts(g, count: 3)
        let versionChange = g.shouldSuppress(name: "Foo", version: "1.2", catalogFingerprint: "fp3")
        #expect(versionChange.reason == "Auto-cleared: catalog changed (version 1.1 -> 1.2)")
        attempts(g, name: "Bar", count: 3)
        let noFingerprint = g.shouldSuppress(name: "Bar", version: "2.0")
        #expect(noFingerprint.reason == "Auto-cleared: catalog version changed from 1.1 to 2.0")
    }

    @Test func multipleTriggersSummarise() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        let missing = InstallTrigger.from(reasonCode: "file_missing", detectionMethod: "installs_array", detail: "installs[1] file /usr/local/bin/foo: not present")!
        g.setCurrentSession(id: "s1"); g.recordAttempt(name: "Foo", version: "1.1", success: true, trigger: trigger)
        g.setCurrentSession(id: "s2"); g.recordAttempt(name: "Foo", version: "1.1", success: true, trigger: trigger)
        g.setCurrentSession(id: "s3"); g.recordAttempt(name: "Foo", version: "1.1", success: true, trigger: missing)
        let cause = g.suppressionCause(name: "Foo")!
        #expect(cause.hasPrefix("Needs install because installs[1] file /usr/local/bin/foo: not present [most recent of 3 attempts: version_outdated x2, file_missing x1]"))
        // a suppressed evaluation refreshes the cause without counting
        _ = g.shouldSuppress(name: "Foo", version: "1.1", trigger: trigger)
        #expect(g.packageState(name: "Foo")?.triggerCounts.values.reduce(0, +) == 3)
        #expect(g.packageState(name: "Foo")?.attemptCount == 3)
    }

    @Test func noTriggerSaysNotRecordedYet() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 1)
        #expect(g.suppressionCause(name: "Foo") == "Needs install because the cause was not recorded yet; it is captured on the next check")
        #expect(g.suppressionCause(name: "Unknown") == nil)
    }

    @Test func triggerDetailIsFlattenedAndTruncated() {
        let long = String(repeating: "x ", count: 400)
        let t = InstallTrigger.from(reasonCode: "c", detectionMethod: nil, detail: "a\n\n  b\t c " + long)!
        #expect(t.detectionMethod == "none")
        #expect(t.detail.hasPrefix("a b c x x"))
        #expect(t.detail.count <= InstallTrigger.maxDetailLength + 3)
        #expect(t.detail.hasSuffix("..."))
        #expect(t.detail.allSatisfy { $0.isASCII })
        #expect(InstallTrigger.from(reasonCode: "", detectionMethod: "x", detail: "  ") == nil)
    }

    @Test func markNonConvergedSuppressesAndReplays() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        let reason = g.markNonConverged(name: "Foo", version: "1.1", catalogFingerprint: "fp1", reprobeHours: 24, trigger: trigger)
        #expect(reason == "installcheck still reported action needed immediately after a successful install")
        let replay = g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1")
        #expect(replay.suppress)
        #expect(replay.reason == "Looping install detected: Foo v1.1: installcheck still reported action needed immediately after a successful install; paused for 1d 0h")
        let reload = makeGuard(root)
        #expect(reload.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress)
        let cleared = reload.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp2")
        #expect(cleared.suppress == false)
        #expect(cleared.reason.hasPrefix("Auto-cleared"))
    }

    @Test func pendingRestartDefersUntilRebootOrCatalogChange() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        #expect(g.shouldDeferForRestart(name: "Foo").defer == false)
        g.recordPendingRestart(name: "Foo", version: "1.1", catalogFingerprint: "fp1")
        let deferred = g.shouldDeferForRestart(name: "Foo", catalogFingerprint: "fp1")
        #expect(deferred.defer)
        #expect(deferred.reason == "Pending restart: Foo v1.1 installed successfully and is finalized by a restart; reinstall deferred until the machine restarts")
        clock(g).boot = clock(g).now.addingTimeInterval(600)
        clock(g).now = clock(g).now.addingTimeInterval(900)
        #expect(g.shouldDeferForRestart(name: "Foo", catalogFingerprint: "fp1").defer == false)
        #expect(g.packageState(name: "Foo")?.pendingRestartSince == nil)

        g.recordPendingRestart(name: "Bar", version: "2.0", catalogFingerprint: "fp1")
        #expect(g.shouldDeferForRestart(name: "Bar", catalogFingerprint: "fp2").defer == false)
        let report = g.suppressedReport()
        #expect(report.isEmpty)
    }

    @Test func fingerprintIsDeterministicSixteenLowercaseHex() {
        let a = LoopGuard.computeFingerprint("one|two")
        #expect(a == LoopGuard.computeFingerprint("one|two"))
        #expect(a != LoopGuard.computeFingerprint("one|three"))
        #expect(a.count == 16)
        #expect(a.allSatisfy { "0123456789abcdef".contains($0) })
        let pkginfo: PlistDict = ["name": "Foo", "version": "1.0", "installs": [["type": "application", "path": "/Applications/Foo.app", "CFBundleShortVersionString": "1.0"]]]
        var changed = pkginfo
        changed["installs"] = [["type": "application", "path": "/Applications/Foo.app", "CFBundleShortVersionString": "1.1"]]
        #expect(LoopGuard.catalogFingerprint(for: pkginfo) == LoopGuard.catalogFingerprint(for: pkginfo))
        #expect(LoopGuard.catalogFingerprint(for: pkginfo) != LoopGuard.catalogFingerprint(for: changed))
        let stamped: PlistDict = ["name": "Foo", "loop_fingerprint": "abc"]
        #expect(LoopGuard.catalogFingerprint(for: stamped) == LoopGuard.computeFingerprint("abc|\(LoopGuard.clientVersion)"))
        // a stamp written by a repo tool and a client's own computation agree
        var stampedCopy = pkginfo
        stampedCopy["loop_fingerprint"] = LoopGuard.canonicalFingerprint(for: pkginfo)
        #expect(LoopGuard.catalogFingerprint(for: stampedCopy) == LoopGuard.catalogFingerprint(for: pkginfo))
        #expect(LoopGuard.canonicalFingerprint(for: stampedCopy) == LoopGuard.canonicalFingerprint(for: pkginfo))
        #expect(LoopGuard.canonicalFingerprint(for: pkginfo) != LoopGuard.canonicalFingerprint(for: changed))
    }

    @Test func historyRebuildsFromEventsAndArchives() throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fm = FileManager.default
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // three sessions in events.jsonl, one minute apart, laid out the way
        // the session log does: Logs/yyyy-MM-dd/HHmm/events.jsonl
        for i in 0 ..< 3 {
            let start = base.addingTimeInterval(TimeInterval(i * 60))
            let sessionId = LoopGuard.sessionId(for: start)
            let day = String(sessionId.prefix(10))
            let time = String(sessionId.suffix(4))
            let dir = "\(root)/Logs/\(day)/\(time)"
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let stamp = iso.string(from: start)
            let lines = [
                #"{"event_type":"install","action":"install","status":"started","package_name":"Foo","package_version":"1.1","timestamp":"\#(stamp)","session_id":"\#(sessionId)"}"#,
                #"{"event_type":"install","action":"install","status":"completed","package_name":"Foo","package_version":"1.1","timestamp":"\#(stamp)","session_id":"\#(sessionId)"}"#,
                #"{"event_type":"status_check","package_name":"Foo","timestamp":"\#(stamp)","session_id":"\#(sessionId)"}"#,
            ]
            try lines.joined(separator: "\n").write(toFile: "\(dir)/events.jsonl", atomically: true, encoding: .utf8)
        }
        // one archived report for a fourth session, and one that duplicates an events session
        try fm.createDirectory(atPath: "\(root)/Archives", withIntermediateDirectories: true)
        let fourth = base.addingTimeInterval(4 * 60)
        let archive: PlistDict = ["StartTime": fourth, "InstallResults": [["name": "Foo", "version": "1.1", "status": 0, "time": fourth]]]
        try writePlist(archive, toFile: "\(root)/Archives/ManagedInstallReport-fourth.plist")
        // same session as the first events.jsonl entry: must not count twice
        let duplicate: PlistDict = ["StartTime": base, "InstallResults": [["name": "Foo", "version": "1.1", "status": 0, "time": base]]]
        try writePlist(duplicate, toFile: "\(root)/Archives/ManagedInstallReport-duplicate.plist")

        let g = makeGuard(root)
        clock(g).now = fourth.addingTimeInterval(60)
        let state = g.packageState(name: "Foo")!
        #expect(state.attemptCount == 4)
        #expect(state.sessionCount == 4)
        #expect(g.shouldSuppress(name: "Foo", version: "1.1").suppress)

        // a clear sticks across the next rebuild
        g.clearAll()
        let g2 = makeGuard(root)
        clock(g2).now = fourth.addingTimeInterval(120)
        #expect(g2.packageState(name: "Foo")?.attemptCount ?? 0 == 0)
        #expect(g2.shouldSuppress(name: "Foo", version: "1.1").suppress == false)
        // and fresh attempts after the clear still trip
        attempts(g2, count: 3)
        #expect(g2.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress)
    }

    @Test func cacheCheckAndDiagnostics() throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        #expect(g.checkCacheForPackage(name: "Foo").hasCache == false)
        try FileManager.default.createDirectory(atPath: "\(root)/Cache", withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: "\(root)/Cache/Foo-1.1.pkg"))
        #expect(g.checkCacheForPackage(name: "Foo").hasCache)
        try FileManager.default.createDirectory(atPath: "\(root)/Cache/Bar", withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: "\(root)/Cache/Bar/inner.pkg"))
        #expect(g.checkCacheForPackage(name: "Bar").cachePath?.hasSuffix("Bar/inner.pkg") == true)
        #expect(g.diagnosticInfo(name: "Nope") == "Nope: no loop history")
        attempts(g, count: 3, trigger: trigger)
        let info = g.diagnosticInfo(name: "Foo")
        #expect(info.contains("Attempts: 3 across 3 sessions"))
        #expect(info.contains("Cache: HIT"))
        #expect(info.contains("Needs install because installs[0] application"))
        #expect(info.contains("Reason: 3 installs within 2 hours"))
    }

    @Test func suppressedReportCarriesTriggerAndClearCommand() throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 3, trigger: trigger)
        let report = g.suppressedReport()
        #expect(report.count == 1)
        #expect(report[0].packageName == "Foo")
        #expect(report[0].clearCommand == "managedsoftwareupdate --clear-loop Foo")
        #expect(report[0].triggerSummary?.contains("/Applications/Foo.app") == true)
        #expect(report[0].cause?.hasPrefix("Needs install because") == true)
        let plist = report[0].plist
        #expect((plist["trigger"] as? PlistDict)?["reason_code"] as? String == "version_outdated")
    }

    @Test func formatDuration() {
        #expect(LoopGuard.formatDuration(5 * 60) == "5m")
        #expect(LoopGuard.formatDuration(11 * 3600 + 59 * 60) == "11h 59m")
        #expect(LoopGuard.formatDuration(7 * 86400) == "7d 0h")
    }

    @Test func itemsJSONCarriesLoopSuppression() {
        let item = LoopSuppressedReportItem(
            packageName: "Foo", version: "1.1",
            reason: "Looping install detected: Foo v1.1: 3 installs within 2 hours; paused for 11h 59m",
            cause: "Needs install because installs[0] application /Applications/Foo.app: not present [file_missing]",
            trigger: nil, triggerSummary: nil, suppressedUntil: Date(), pendingRestart: false,
            suppressionCycles: 0, attemptCount: 3, sessionCount: 3, clearCommand: "managedsoftwareupdate --clear-loop Foo"
        )
        let records = SessionLog.buildItems(
            from: [
                "ManagedInstalls": [["name": "Foo", "version_to_install": "1.1", "installed": true]],
                "LoopSuppressed": [item.plist],
            ],
            session: nil
        )
        #expect(records.count == 1)
        #expect(records[0].currentStatus == "Warning")
        #expect(records[0].actionPerformed == "loop_suppressed")
        #expect(records[0].statusReasonCode == "loop_suppressed")
        #expect(records[0].installLoopDetected == true)
        #expect(records[0].warningMessages?.count == 2)
        #expect(records[0].lastWarning == item.reason + "\n" + item.cause!)
    }

    @Test func itemsJSONCarriesAPendingRestartHold() {
        let item = LoopSuppressedReportItem(
            packageName: "Bar", version: "2.0", reason: "pending restart", cause: nil,
            trigger: nil, triggerSummary: nil, suppressedUntil: nil, pendingRestart: true,
            suppressionCycles: 0, attemptCount: 1, sessionCount: 1, clearCommand: "managedsoftwareupdate --clear-loop Bar"
        )
        // an item the run report does not mention is still listed while held
        let records = SessionLog.buildItems(from: ["LoopSuppressed": [item.plist]], session: nil)
        #expect(records.count == 1)
        #expect(records[0].itemName == "Bar")
        #expect(records[0].currentStatus == "Pending")
        #expect(records[0].actionPerformed == "restart_deferred")
        #expect(records[0].statusReasonCode == "pending_reboot")
        #expect(records[0].installLoopDetected == false)
        #expect(records[0].warningMessages == nil)
    }

    @Test func heldItemKeepsItsLoopFieldsThroughAnInstallOnlyRun() throws {
        let held = LoopSuppressedReportItem(
            packageName: "Foo", version: "1.1",
            reason: "Looping install detected: Foo v1.1: 3 installs within 2 hours; paused for 11h 59m",
            cause: "Needs install because installs[0] application /Applications/Foo.app: not present [file_missing]",
            trigger: nil, triggerSummary: nil, suppressedUntil: Date(), pendingRestart: false,
            suppressionCycles: 0, attemptCount: 3, sessionCount: 3, clearCommand: "managedsoftwareupdate --clear-loop Foo"
        )
        // items.json as the last check left it, read back from disk
        let checked = SessionLog.buildItems(from: ["LoopSuppressed": [held.plist]], session: nil)
        let earlier = try SessionLog.decoder.decode(
            [SessionItemRecord].self, from: SessionLog.prettyEncoder.encode(checked)
        )
        // a run that only installs another item carries the held one over
        let installOnly = SessionLog.buildItems(
            from: ["InstallResults": [["name": "Bar", "version": "2.0", "status": 0]]], session: nil
        )
        let merged = SessionLog.mergeItems(installOnly, into: earlier)
        let foo = try #require(merged.first { $0.itemName == "Foo" })
        #expect(foo.installLoopDetected == true)
        #expect(foo.statusReasonCode == "loop_suppressed")
        #expect(foo.actionPerformed == "loop_suppressed")
        #expect(foo.warningMessages?.count == 2)
        #expect(foo.currentStatus == "Warning")
        // and when the run reports the hold itself, that record is the one kept
        let again = SessionLog.mergeItems(checked, into: earlier)
        #expect(again.filter { $0.itemName == "Foo" }.count == 1)
    }

    @Test func itemsJSONIsUnchangedWithoutHeldItems() throws {
        let records = SessionLog.buildItems(
            from: ["ManagedInstalls": [["name": "Foo", "version_to_install": "1.1", "installed": true]]],
            session: nil
        )
        let data = try SessionLog.compactEncoder.encode(records)
        let text = try #require(String(data: data, encoding: .utf8))
        for key in ["warning_messages", "install_loop_detected", "status_reason", "detection_method"] {
            #expect(!text.contains(key))
        }
    }

    @Test func guardIsOffByDefault() {
        #expect(DEFAULT_PREFS["LoopGuardEnabled"] as? Bool == false)
        #expect(DEFAULT_PREFS["LoopMaxTime"] as? Int == LoopGuard.defaultMaxSuppressionDays)
        #expect(DEFAULT_PREFS["LoopReprobeHours"] as? Int == LoopGuard.defaultReprobeHours)
    }

    @Test func disabledGuardDoesNotRebuildHistoryButStillClears() throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 3, trigger: trigger)
        let disabled = makeGuard(root, disabled: true)
        // the saved pause is still visible to --loop-status and --clear-loop
        #expect(disabled.suppressedPackages().map(\.name) == ["Foo"])
        #expect(disabled.clearLoop(name: "Foo"))
        #expect(disabled.suppressedPackages().isEmpty)
        #expect(makeGuard(root).shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress == false)
    }

    @Test func suppressionExpiresAtTheEndOfItsWindow() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        g.markNonConverged(name: "Foo", version: "1.1", catalogFingerprint: "fp1", reprobeHours: 4, trigger: trigger)
        clock(g).now = clock(g).now.addingTimeInterval(4 * 3600 - 60)
        let held = g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1")
        #expect(held.suppress)
        #expect(held.reason.hasSuffix("paused for 1m"))
        #expect(g.suppressedReport().count == 1)
        clock(g).now = clock(g).now.addingTimeInterval(120)
        // the window has lapsed: nothing is reported and the item is probed again
        #expect(g.suppressedReport().isEmpty)
        #expect(g.suppressedPackages().isEmpty)
        #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress == false)
        #expect(g.packageState(name: "Foo")?.suppressedUntil == nil)
        #expect(g.packageState(name: "Foo")?.suppressionCycles == 1)
    }

    @Test func reprobeWindowIsCappedByTheMaximum() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root, maxDays: 1)
        g.markNonConverged(name: "Foo", version: "1.1", reprobeHours: 500)
        let until = g.packageState(name: "Foo")!.suppressedUntil!
        #expect(until.timeIntervalSince(clock(g).now) == 24 * 3600)
        g.markNonConverged(name: "Bar", version: "1.1", reprobeHours: 0)
        #expect(g.packageState(name: "Bar")!.suppressedUntil!.timeIntervalSince(clock(g).now) == 24 * 3600)
    }

    @Test func convergedItemDropsItsPause() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        #expect(g.noteConverged(name: "Foo") == false)
        attempts(g, count: 3, trigger: trigger)
        #expect(g.suppressedReport().count == 1)
        #expect(g.noteConverged(name: "Foo"))
        #expect(g.suppressedReport().isEmpty)
        #expect(g.packageState(name: "Foo")?.attemptCount == 0)
        // nothing left to clear
        #expect(g.noteConverged(name: "Foo") == false)
        g.recordPendingRestart(name: "Bar", version: "2.0", catalogFingerprint: "fp1")
        #expect(g.noteConverged(name: "Bar"))
        #expect(g.shouldDeferForRestart(name: "Bar", catalogFingerprint: "fp1").defer == false)
    }

    @Test func writeReportsWritesTheHeldItems() throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        #expect(g.writeReports().isEmpty)
        let path = "\(root)/reports/loop_suppressed.json"
        var json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [[String: Any]])
        #expect(json.isEmpty)
        attempts(g, count: 3, trigger: trigger)
        #expect(g.writeReports().count == 1)
        json = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: path))) as? [[String: Any]])
        #expect(json.count == 1)
        #expect(json[0]["package_name"] as? String == "Foo")
        #expect(json[0]["clear_command"] as? String == "managedsoftwareupdate --clear-loop Foo")
        #expect(json[0]["pending_restart"] as? Bool == false)
        #expect((json[0]["trigger"] as? [String: Any])?["reason_code"] as? String == "version_outdated")
    }

    // MARK: install phase

    /// An InstallInfo item as the check phase leaves it for the install phase
    private func installInfoItem(name: String, checkPath: String, extra: PlistDict = [:]) -> PlistDict {
        let check: PlistDict = ["name": name, "version": "1.1", "installs": [["type": "file", "path": checkPath]]]
        var item: PlistDict = [
            "name": name,
            "version_to_install": "1.1",
            "loop_catalog_fingerprint": "fp1",
            "loop_trigger": trigger.plist,
            "loop_check": check,
        ]
        item.merge(extra) { _, new in new }
        return item
    }

    @Test func installThatStillReadsAsNeededIsPaused() async {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        let item = installInfoItem(name: "Foo", checkPath: "\(root)/never-installed")
        await g.noteInstall(item: item, name: "Foo", version: "1.1", success: true)
        let state = g.packageState(name: "Foo")
        #expect(state?.attemptCount == 1)
        #expect(state?.suppressionReason == LoopGuard.nonConvergenceReason)
        #expect(state?.trigger?.reasonCode == "file_missing")
        #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress)
    }

    @Test func installThatReadsAsInstalledIsNotPaused() async throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        let path = "\(root)/installed-file"
        try Data("x".utf8).write(to: URL(fileURLWithPath: path))
        await g.noteInstall(item: installInfoItem(name: "Foo", checkPath: path), name: "Foo", version: "1.1", success: true)
        #expect(g.packageState(name: "Foo")?.attemptCount == 1)
        #expect(g.packageState(name: "Foo")?.suppressedUntil == nil)
        #expect(g.suppressedReport().isEmpty)
    }

    @Test func failedInstallsAreNeverCountedOrPaused() async {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        let item = installInfoItem(name: "Foo", checkPath: "\(root)/never-installed")
        // an install that fails on every hourly run is retried, not held
        for i in 0 ..< 9 {
            g.setCurrentSession(id: "run-\(i)")
            await g.noteInstall(item: item, name: "Foo", version: "1.1", success: false)
            clock(g).now = clock(g).now.addingTimeInterval(3600)
            #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress == false)
        }
        #expect(g.packageState(name: "Foo") == nil)
        #expect(g.suppressedReport().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: "\(root)/reports/state.json"))
        // a failure between successes is noted but adds nothing to the count
        attempts(g, count: 2)
        g.recordAttempt(name: "Foo", version: "1.1", success: false, catalogFingerprint: "fp1")
        #expect(g.packageState(name: "Foo")?.attemptCount == 2)
        #expect(g.packageState(name: "Foo")?.lastSuccess == false)
        #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress == false)
    }

    @Test func failedInstallsInHistoryAreNotCounted() throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fm = FileManager.default
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        var results = [PlistDict]()
        for i in 0 ..< 4 {
            let start = base.addingTimeInterval(TimeInterval(i * 600))
            let sessionId = LoopGuard.sessionId(for: start)
            let dir = "\(root)/Logs/\(sessionId.prefix(10))/\(sessionId.suffix(4))"
            try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            let line = #"{"event_type":"install","action":"install","status":"failed","package_name":"Foo","package_version":"1.1","timestamp":"\#(iso.string(from: start))","session_id":"\#(sessionId)"}"#
            try line.write(toFile: "\(dir)/events.jsonl", atomically: true, encoding: .utf8)
            results.append(["name": "Bar", "version": "2.0", "status": 1, "time": start])
        }
        try fm.createDirectory(atPath: "\(root)/Archives", withIntermediateDirectories: true)
        try writePlist(["StartTime": base, "InstallResults": results] as PlistDict, toFile: "\(root)/Archives/ManagedInstallReport-failed.plist")
        let clock = Clock()
        clock.now = base.addingTimeInterval(3600)
        let g = LoopGuard(baseDir: root, now: { clock.now }, bootTime: { clock.boot })
        #expect(g.packageState(name: "Foo") == nil)
        #expect(g.packageState(name: "Bar") == nil)
        #expect(g.shouldSuppress(name: "Foo", version: "1.1").suppress == false)
    }

    @Test func oneInstallSeenInBothHistoriesCountsOnce() throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let fm = FileManager.default
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        // the session log names the run by a different minute (or with a
        // suffix) than the report's start time gives
        let dir = "\(root)/Logs/\(LoopGuard.sessionId(for: base).prefix(10))/\(LoopGuard.sessionId(for: base).suffix(4))_2"
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let line = #"{"event_type":"install","action":"install","status":"completed","package_name":"Foo","package_version":"1.1","timestamp":"\#(iso.string(from: base))","session_id":"\#(LoopGuard.sessionId(for: base))_2"}"#
        try line.write(toFile: "\(dir)/events.jsonl", atomically: true, encoding: .utf8)
        try fm.createDirectory(atPath: "\(root)/Archives", withIntermediateDirectories: true)
        let archive: PlistDict = ["StartTime": base.addingTimeInterval(-70),
                                  "InstallResults": [["name": "Foo", "version": "1.1", "status": 0, "time": base.addingTimeInterval(0.4)]]]
        try writePlist(archive, toFile: "\(root)/Archives/ManagedInstallReport-same.plist")
        let clock = Clock()
        clock.now = base.addingTimeInterval(600)
        let g = LoopGuard(baseDir: root, now: { clock.now }, bootTime: { clock.boot })
        #expect(g.packageState(name: "Foo")?.attemptCount == 1)
    }

    @Test func archivesFromBeforeTheWindowAreSkippedByName() throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let base = Date(timeIntervalSince1970: 1_800_000_000)
        try FileManager.default.createDirectory(atPath: "\(root)/Archives", withIntermediateDirectories: true)
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd-HHmmss"
        // archived three days ago: not read, whatever it claims to hold
        let old: PlistDict = ["StartTime": base, "InstallResults": [["name": "Old", "version": "1", "status": 0, "time": base]]]
        try writePlist(old, toFile: "\(root)/Archives/ManagedInstallReport-\(f.string(from: base.addingTimeInterval(-3 * 86400))).plist")
        // archived an hour ago
        let recent: PlistDict = ["StartTime": base.addingTimeInterval(-7200),
                                 "InstallResults": [["name": "Recent", "version": "1", "status": 0, "time": base.addingTimeInterval(-7000)]]]
        try writePlist(recent, toFile: "\(root)/Archives/ManagedInstallReport-\(f.string(from: base.addingTimeInterval(-3600))).plist")
        let g = makeGuard(root)
        #expect(g.packageState(name: "Old") == nil)
        #expect(g.packageState(name: "Recent")?.attemptCount == 1)
    }

    @Test func itemFinalizedByAShutdownOrAnInstallerRestartIsDeferredNotPaused() async {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        let shutdown = installInfoItem(name: "Foo", checkPath: "\(root)/never-installed", extra: ["RestartAction": "RequireShutdown"])
        await g.noteInstall(item: shutdown, name: "Foo", version: "1.1", success: true)
        #expect(g.packageState(name: "Foo")?.suppressedUntil == nil)
        #expect(g.shouldDeferForRestart(name: "Foo", catalogFingerprint: "fp1").defer)
        // no RestartAction, but the installer itself asked for a restart
        let plain = installInfoItem(name: "Bar", checkPath: "\(root)/never-installed")
        await g.noteInstall(item: plain, name: "Bar", version: "1.1", success: true, restartNeeded: true)
        #expect(g.packageState(name: "Bar")?.suppressedUntil == nil)
        #expect(g.shouldDeferForRestart(name: "Bar", catalogFingerprint: "fp1").defer)
        #expect(g.suppressedReport().allSatisfy { $0.pendingRestart })
    }

    @Test func itemFinalizedByARestartIsDeferredNotPaused() async {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        let item = installInfoItem(name: "Foo", checkPath: "\(root)/never-installed", extra: ["RestartAction": "RequireRestart"])
        await g.noteInstall(item: item, name: "Foo", version: "1.1", success: true)
        #expect(g.packageState(name: "Foo")?.suppressedUntil == nil)
        #expect(g.shouldDeferForRestart(name: "Foo", catalogFingerprint: "fp1").defer)
        let report = g.suppressedReport()
        #expect(report.count == 1)
        #expect(report[0].pendingRestart)
        #expect(report[0].reason == "pending restart")
    }

    @Test func onDemandInstallsAreNeverCountedOrPaused() async {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        let onDemand = InstallTrigger.from(reasonCode: StatusReasonCode.onDemand, detectionMethod: "none", detail: "Foo is an OnDemand item")!
        let item = installInfoItem(
            name: "Foo", checkPath: "\(root)/never-installed",
            extra: ["OnDemand": true, "loop_trigger": onDemand.plist]
        )
        for i in 0 ..< 9 {
            g.setCurrentSession(id: "request-\(i)")
            await g.noteInstall(item: item, name: "Foo", version: "1.1", success: true)
        }
        #expect(g.packageState(name: "Foo") == nil)
        #expect(g.suppressedReport().isEmpty)
        // the OnDemand key alone is enough, with or without the trigger
        var untagged = item
        untagged["loop_trigger"] = nil
        await g.noteInstall(item: untagged, name: "Foo", version: "1.1", success: true)
        #expect(g.packageState(name: "Foo") == nil)
        // the same item without OnDemand is paused at once
        untagged["OnDemand"] = nil
        await g.noteInstall(item: untagged, name: "Foo", version: "1.1", success: true)
        #expect(g.suppressedReport().map(\.packageName) == ["Foo"])
    }

    // MARK: recurring items

    @Test func onlyOnDemandAndRecurringItemsAreExempt() {
        #expect(LoopGuard.isExempt([:]) == false)
        #expect(LoopGuard.isExempt(["name": "Foo", "version": "1.0"]) == false)
        #expect(LoopGuard.isExempt(["recurring": true]))
        #expect(LoopGuard.isExempt(["OnDemand": true]))
        #expect(LoopGuard.isExempt(["OnDemand": true, "recurring": true]))
        #expect(LoopGuard.isExempt(["OnDemand": false, "recurring": true]))
        #expect(LoopGuard.isExempt(["OnDemand": false, "recurring": false]) == false)
        // the value must be a boolean; anything else is not a request
        #expect(LoopGuard.isExempt(["recurring": "true"]) == false)
        #expect(LoopGuard.isExempt(["recurring": "daily"]) == false)
        #expect(LoopGuard.isExempt(["recurring": ["interval": 24]]) == false)
        // the key is spelled exactly "recurring"
        #expect(LoopGuard.isExempt(["Recurring": true]) == false)
    }

    @Test func recurringSurvivesAPlistRoundTrip() throws {
        let data = try plistToData(["name": "Foo", "recurring": true] as PlistDict)
        let pkginfo = try #require(try readPlist(fromData: data) as? PlistDict)
        #expect(LoopGuard.isExempt(pkginfo))
        #expect(LoopGuard.isExempt(LoopGuard.checkInfo(for: pkginfo)))
    }

    @Test func recurringInstallsAreNeverCountedOrPaused() async {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        // the check that follows the install still asks for another one
        let item = installInfoItem(name: "Foo", checkPath: "\(root)/never-installed", extra: ["recurring": true])
        for i in 0 ..< 9 {
            g.setCurrentSession(id: "run-\(i)")
            await g.noteInstall(item: item, name: "Foo", version: "1.1", success: true)
            clock(g).now = clock(g).now.addingTimeInterval(3600)
        }
        #expect(g.packageState(name: "Foo") == nil)
        #expect(g.suppressedReport().isEmpty)
        #expect(!FileManager.default.fileExists(atPath: "\(root)/reports/state.json"))
        // the same item without the key is paused after its first install
        var unmarked = item
        unmarked["recurring"] = false
        await g.noteInstall(item: unmarked, name: "Foo", version: "1.1", success: true)
        #expect(g.suppressedReport().map(\.packageName) == ["Foo"])
    }

    @Test func recurringLeavesTheStatusCheckAlone() async {
        // unlike OnDemand, a recurring item is installed when its checks say so
        let done: PlistDict = ["name": "Foo", "version": "1.0", "recurring": true, "installcheck_script": "#!/bin/sh\nexit 1\n"]
        #expect(await installedState(done) == .thisVersionInstalled)
        #expect(await someVersionInstalled(done))
        let due: PlistDict = ["name": "Foo", "version": "1.0", "recurring": true, "installcheck_script": "#!/bin/sh\nexit 0\n"]
        let status = await installStatus(due)
        #expect(status.needsAction)
        #expect(status.reasonCode == StatusReasonCode.installcheckNeeded)
        // and with nothing to test it is assumed installed, as any item is
        #expect(await installedState(["name": "Foo", "version": "1.0", "recurring": true]) == .thisVersionInstalled)
        // OnDemand still wins when both are set
        let both = await installStatus(["name": "Foo", "version": "1.0", "recurring": true, "OnDemand": true])
        #expect(both.reasonCode == StatusReasonCode.onDemand)
    }

    // MARK: disabled guard, clock changes, state size

    @Test func disabledGuardLeavesSavedStateUntouched() throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 3, trigger: trigger)
        g.recordPendingRestart(name: "Bar", version: "2.0", catalogFingerprint: "fp1")
        let statePath = "\(root)/reports/state.json"
        let saved = try Data(contentsOf: URL(fileURLWithPath: statePath))
        let disabled = makeGuard(root, disabled: true)
        clock(disabled).now = clock(g).now
        // every call the check and install phases make
        #expect(disabled.noteConverged(name: "Foo") == false)
        #expect(disabled.noteConverged(name: "Bar") == false)
        #expect(disabled.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp2").suppress == false)
        #expect(disabled.shouldDeferForRestart(name: "Bar", catalogFingerprint: "fp1").defer == false)
        disabled.recordAttempt(name: "Foo", version: "1.1", success: true)
        disabled.recordAttempt(name: "Foo", version: "1.1", success: false)
        disabled.recordPendingRestart(name: "Foo", version: "1.1")
        disabled.markNonConverged(name: "Foo", version: "1.1")
        #expect(try Data(contentsOf: URL(fileURLWithPath: statePath)) == saved)
        #expect(!FileManager.default.fileExists(atPath: "\(root)/reports/loop_suppressed.json"))
    }

    @Test func pauseSetWhileTheClockWasAheadIsCappedAtTheLongestWindow() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        let real = clock(g).now
        // the clock jumps years ahead, a pause is set, and the clock is corrected
        clock(g).now = real.addingTimeInterval(10 * 365 * 86400)
        g.markNonConverged(name: "Foo", version: "1.1", catalogFingerprint: "fp1")
        attempts(g, name: "Bar", count: 3)
        g.recordPendingRestart(name: "Baz", version: "1.0", catalogFingerprint: "fp1")
        clock(g).now = real
        #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress)
        let until = g.packageState(name: "Foo")?.suppressedUntil
        #expect(until == real.addingTimeInterval(7 * 86400))
        // installs stamped in the future are not installs inside the window
        #expect(g.shouldSuppress(name: "Bar", version: "1.1", catalogFingerprint: "fp1").suppress)
        #expect(g.packageState(name: "Bar")?.attemptCount == 0)
        #expect(g.packageState(name: "Bar")!.suppressedUntil! <= real.addingTimeInterval(7 * 86400))
        // a restart hold stamped in the future would never age out
        #expect(g.shouldDeferForRestart(name: "Baz", catalogFingerprint: "fp1").defer == false)
        // the same holds for a state file read at startup
        let reloaded = makeGuard(root)
        #expect(reloaded.suppressedReport().allSatisfy { ($0.suppressedUntil ?? real) <= real.addingTimeInterval(7 * 86400) })
        // and the pause ends
        clock(g).now = real.addingTimeInterval(7 * 86400 + 60)
        #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress == false)
    }

    @Test func clockMovingBackwardsNeitherPausesNorLosesAPause() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 3)
        let until = g.packageState(name: "Foo")?.suppressedUntil
        clock(g).now = clock(g).now.addingTimeInterval(-3 * 3600)
        #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress)
        #expect(g.packageState(name: "Foo")?.suppressedUntil == until)
        // two installs do not become a loop because the clock stepped back
        attempts(g, name: "Bar", count: 2)
        clock(g).now = clock(g).now.addingTimeInterval(-3 * 3600)
        #expect(g.shouldSuppress(name: "Bar", version: "1.1", catalogFingerprint: "fp1").suppress == false)
    }

    @Test func runsAreCountedWithoutASessionLog() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        // the session log gives no id when it is turned off
        for _ in 0 ..< 3 {
            g.setCurrentSession(id: "")
            g.recordAttempt(name: "Foo", version: "1.1", success: true, catalogFingerprint: "fp1")
            clock(g).now = clock(g).now.addingTimeInterval(3 * 3600)
        }
        #expect(g.packageState(name: "Foo")?.sessionCount == 3)
        #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress)
    }

    @Test func packagesWithNothingToRememberAreDropped() throws {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        for i in 0 ..< 200 {
            g.setCurrentSession(id: "run-\(i)")
            g.recordAttempt(name: "Item\(i)", version: "1.0", success: true, catalogFingerprint: "fp")
        }
        attempts(g, count: 3)
        #expect(g.packageState(name: "Item7") != nil)
        // a week and more later only what is still relevant remains
        clock(g).now = clock(g).now.addingTimeInterval(9 * 86400)
        g.setCurrentSession(id: "later")
        g.recordAttempt(name: "Fresh", version: "1.0", success: true)
        let data = try #require(FileManager.default.contents(atPath: "\(root)/reports/state.json"))
        let json = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let packages = try #require((json["loop_guard"] as? [String: Any])?["packages"] as? [String: Any])
        #expect(Array(packages.keys) == ["fresh"])
        #expect(makeGuard(root).packageState(name: "Item7") == nil)
    }

    @Test func activePauseAndRestartHoldAreNotDropped() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root, maxDays: 30)
        g.markNonConverged(name: "Foo", version: "1.1", catalogFingerprint: "fp1", reprobeHours: 30 * 24)
        g.recordPendingRestart(name: "Bar", version: "2.0", catalogFingerprint: "fp1")
        clock(g).now = clock(g).now.addingTimeInterval(20 * 86400)
        g.recordAttempt(name: "Other", version: "1.0", success: true)
        let reloaded = makeGuard(root, maxDays: 30)
        clock(reloaded).now = clock(g).now
        #expect(reloaded.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").suppress)
        #expect(reloaded.shouldDeferForRestart(name: "Bar", catalogFingerprint: "fp1").defer)
    }

    // MARK: fingerprint stability

    @Test func fingerprintIsTheSameHoweverTheItemWasBuilt() throws {
        let installs: [PlistDict] = [["type": "application", "path": "/Applications/Foo.app", "CFBundleShortVersionString": "1.0"]]
        let pkginfo: PlistDict = [
            "name": "Foo", "version": "1.0", "installer_item_size": 1234, "minimum_os_version": "13.0",
            "unattended_install": true, "installs": installs, "catalogs": ["testing", "production"],
            "installer_item_hash": "abc", "weight": 1.5,
        ]
        let expected = LoopGuard.canonicalFingerprint(for: pkginfo)
        // keys inserted in another order
        var reordered = PlistDict()
        for key in pkginfo.keys.sorted().reversed() { reordered[key] = pkginfo[key] }
        #expect(LoopGuard.canonicalFingerprint(for: reordered) == expected)
        // read back from an XML and from a binary plist, as a catalog is
        for format in [PropertyListSerialization.PropertyListFormat.xml, .binary] {
            let data = try PropertyListSerialization.data(fromPropertyList: pkginfo, format: format, options: 0)
            let read = try #require(try readPlist(fromData: data) as? PlistDict)
            #expect(LoopGuard.canonicalFingerprint(for: read) == expected)
        }
        // a real change is a change: an integer is not the same as a real or a string
        let changes: [(String, Any)] = [
            ("installer_item_size", 1234.5), ("installer_item_size", "1234"),
            ("unattended_install", false), ("catalogs", ["production", "testing"]),
        ]
        for (key, value) in changes {
            var changed = pkginfo
            changed[key] = value
            #expect(LoopGuard.canonicalFingerprint(for: changed) != expected)
        }
    }

    @Test func fingerprintOfAnItemThatIsNotAPropertyListIsStable() {
        // a catalog format that allows values a plist does not have
        let nested: [String: Any] = ["b": NSNull(), "a": ["z": 1, "y": [NSNull(), "x"] as [Any]] as [String: Any]]
        let item: PlistDict = ["name": "Foo", "version": "1.0", "extra": nested]
        let expected = LoopGuard.canonicalFingerprint(for: item)
        for _ in 0 ..< 20 {
            var rebuilt = PlistDict()
            for key in item.keys.shuffled() { rebuilt[key] = item[key] }
            #expect(LoopGuard.canonicalFingerprint(for: rebuilt) == expected)
        }
        var changed = item
        changed["extra"] = ["b": NSNull(), "a": ["z": 2, "y": [NSNull(), "x"] as [Any]] as [String: Any]] as [String: Any]
        #expect(LoopGuard.canonicalFingerprint(for: changed) != expected)
    }

    @Test func clearCommandQuotesNamesThatNeedIt() {
        #expect(LoopGuard.shellQuoted("Foo") == "Foo")
        #expect(LoopGuard.shellQuoted("Foo-Bar_1.2+x") == "Foo-Bar_1.2+x")
        #expect(LoopGuard.shellQuoted("Foo Bar") == "'Foo Bar'")
        #expect(LoopGuard.shellQuoted("it's") == #"'it'\''s'"#)
        #expect(LoopGuard.shellQuoted("a;b") == "'a;b'")
        #expect(LoopGuard.shellQuoted("") == "''")
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, name: "Foo Bar", count: 3)
        #expect(g.suppressedReport().first?.clearCommand == "managedsoftwareupdate --clear-loop 'Foo Bar'")
        // and the name clears whatever its case
        #expect(g.clearLoop(name: "foo bar"))
        #expect(g.suppressedReport().isEmpty)
    }

    @Test func messagesAreASCII() {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let g = makeGuard(root)
        attempts(g, count: 3)
        #expect(g.shouldSuppress(name: "Foo", version: "1.1", catalogFingerprint: "fp1").reason.allSatisfy { $0.isASCII })
        #expect(g.suppressionCause(name: "Foo")?.allSatisfy { $0.isASCII } == true)
        #expect(g.diagnosticInfo(name: "Foo").allSatisfy { $0.isASCII })
        #expect(g.shouldSuppress(name: "Foo", version: "1.2", catalogFingerprint: "fp2").reason.allSatisfy { $0.isASCII })
        g.recordPendingRestart(name: "Bar", version: "2.0")
        #expect(g.shouldDeferForRestart(name: "Bar").reason.allSatisfy { $0.isASCII })
        // an expired pause that trips again reports its escalation
        attempts(g, name: "Baz", count: 3)
        clock(g).now = clock(g).now.addingTimeInterval(13 * 3600)
        #expect(g.shouldSuppress(name: "Baz", version: "1.1", catalogFingerprint: "fp1").suppress == false)
        attempts(g, name: "Baz", count: 3)
        let escalated = g.shouldSuppress(name: "Baz", version: "1.1", catalogFingerprint: "fp1")
        #expect(escalated.reason.contains("escalated"))
        #expect(escalated.reason.allSatisfy { $0.isASCII })
    }

    @Test func disabledOrBootstrappingGuardRecordsNoInstalls() async {
        let root = makeTempRoot()
        defer { try? FileManager.default.removeItem(atPath: root) }
        let item = installInfoItem(name: "Foo", checkPath: "\(root)/never-installed")
        let disabled = makeGuard(root, disabled: true)
        await disabled.noteInstall(item: item, name: "Foo", version: "1.1", success: true)
        #expect(disabled.packageState(name: "Foo") == nil)
        let bootstrapping = makeGuard(root, bootstrap: true)
        await bootstrapping.noteInstall(item: item, name: "Foo", version: "1.1", success: true)
        #expect(bootstrapping.packageState(name: "Foo") == nil)
        #expect(!FileManager.default.fileExists(atPath: "\(root)/reports/state.json"))
    }
}

struct installStatusTests {
    @Test func onDemandItemSaysWhy() async {
        let status = await installStatus(["name": "Foo", "version": "1.0", "OnDemand": true])
        #expect(status.state == .thisVersionNotInstalled)
        #expect(status.needsAction)
        #expect(status.reasonCode == StatusReasonCode.onDemand)
        #expect(status.trigger?.reasonCode == "on_demand")
    }

    @Test func installcheckScriptSaysWhy() async {
        let needed = await installStatus(["name": "Foo", "version": "1.0", "installcheck_script": "#!/bin/sh\nexit 0\n"])
        #expect(needed.needsAction)
        #expect(needed.reasonCode == StatusReasonCode.installcheckNeeded)
        #expect(needed.detectionMethod == DetectionMethod.script)
        let notNeeded = await installStatus(["name": "Foo", "version": "1.0", "installcheck_script": "#!/bin/sh\nexit 1\n"])
        #expect(notNeeded.state == .thisVersionInstalled)
        #expect(notNeeded.detail == "installcheck_script exited 1")
    }

    @Test func missingInstallsItemIsNamed() async {
        let path = NSTemporaryDirectory() + "no-such-file-" + UUID().uuidString
        let status = await installStatus([
            "name": "Foo", "version": "1.0",
            "installs": [["type": "file", "path": NSTemporaryDirectory()], ["type": "file", "path": path]],
        ])
        #expect(status.needsAction)
        #expect(status.reasonCode == StatusReasonCode.fileMissing)
        #expect(status.detectionMethod == DetectionMethod.installsArray)
        #expect(status.detail == "installs[1] file \(path): not present")
    }

    @Test func changedFileIsAHashMismatch() async throws {
        let path = NSTemporaryDirectory() + "loopguard-file-" + UUID().uuidString
        try Data("x".utf8).write(to: URL(fileURLWithPath: path))
        defer { try? FileManager.default.removeItem(atPath: path) }
        let status = await installStatus([
            "name": "Foo", "version": "1.0",
            "installs": [["type": "file", "path": path, "md5checksum": "00000000000000000000000000000000"]],
        ])
        #expect(status.needsAction)
        #expect(status.reasonCode == StatusReasonCode.hashMismatch)
        #expect(status.detail.contains("expected 00000000000000000000000000000000, found 9dd4e461268c8034f5c8564e155c67a6"))
    }

    @Test func itemWithNothingToTestIsAssumedInstalled() async {
        let status = await installStatus(["name": "Foo", "version": "1.0"])
        #expect(status.state == .thisVersionInstalled)
        #expect(status.reasonCode == StatusReasonCode.versionMatch)
        #expect(status.detectionMethod == DetectionMethod.none)
        #expect(status.installedVersion == "1.0")
    }

    @Test func installedStateAgreesWithInstallStatus() async {
        let pkginfo: PlistDict = ["name": "Foo", "version": "1.0", "installs": [["type": "file", "path": "/no/such/path"]]]
        #expect(await installedState(pkginfo) == .thisVersionNotInstalled)
        #expect(await installedState(["name": "Foo", "version": "1.0"]) == .thisVersionInstalled)
    }
}
