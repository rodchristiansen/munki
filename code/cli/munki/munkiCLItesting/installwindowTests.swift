//
//  installwindowTests.swift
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

struct InstallWindowTests {
    /// A fixed-zone Gregorian calendar so results never depend on the test machine.
    private var calendar: Calendar {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!
        return cal
    }

    /// 2026-12-14 is a Monday.
    private func date(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour, minute: minute))!
    }

    private func item(start: String, end: String, weekdays: [String]? = nil) -> PlistDict {
        var window: PlistDict = ["start": start, "end": end]
        if let weekdays { window["weekdays"] = weekdays }
        return ["name": "Foo", "install_window": window]
    }

    @Test func parsesTimes() {
        #expect(InstallWindow.minutes(from: "04:00") == 240)
        #expect(InstallWindow.minutes(from: "4:30") == 270)
        #expect(InstallWindow.minutes(from: " 22:15 ") == 1335)
        #expect(InstallWindow.minutes(from: "24:00") == 1440)
        #expect(InstallWindow.minutes(from: "24:01") == nil)
        #expect(InstallWindow.minutes(from: "25:00") == nil)
        #expect(InstallWindow.minutes(from: "4") == nil)
        #expect(InstallWindow.minutes(from: "ab:cd") == nil)
    }

    @Test func malformedWindowFailsOpen() {
        #expect(InstallWindow(nil) == nil)
        #expect(InstallWindow("04:00-06:00") == nil)
        #expect(InstallWindow(["start": "04:00"]) == nil)
        #expect(InstallWindow(["start": "nope", "end": "06:00"]) == nil)
        #expect(InstallWindow(["start": "04:00", "end": "04:00"]) == nil)
        #expect(InstallWindow(["start": "04:00", "end": "06:00", "weekdays": ["Funday"]]) == nil)
        #expect(InstallWindow(["start": "04:00", "end": "06:00", "weekdays": "Sat"] as PlistDict) == nil)
        #expect(InstallWindow(["start": "04:00", "end": "06:00", "weekdays": [6, 7]] as PlistDict) == nil)
        let decision = installWindowDecision(for: item(start: "bad", end: "06:00"), now: date(14, 12), calendar: calendar)
        #expect(decision == .invalidWindow)
        #expect(decision.allowsInstall)
    }

    /// A start of 24:00 means midnight; it must not make a window that never opens
    @Test func startOfTwentyFourHundredIsMidnight() {
        let window = InstallWindow(["start": "24:00", "end": "05:00"])!
        #expect(window == InstallWindow(start: 0, end: 300))
        #expect(window.contains(date(15, 0, 0), calendar: calendar))
        #expect(window.contains(date(15, 4, 59), calendar: calendar))
        #expect(!window.contains(date(15, 5), calendar: calendar))
        // 24:00 to 00:00 is empty, the same as a start equal to the end
        #expect(InstallWindow(["start": "24:00", "end": "00:00"]) == nil)
        // midnight to midnight is the whole day
        #expect(InstallWindow(["start": "24:00", "end": "24:00"]) == InstallWindow(start: 0, end: 1440))
    }

    /// An end of 24:00 or 00:00 closes the window at midnight
    @Test func windowCanEndAtMidnight() {
        for end in ["24:00", "00:00"] {
            let window = InstallWindow(["start": "22:00", "end": end, "weekdays": ["Mon"]])!
            #expect(window.contains(date(14, 23, 59), calendar: calendar)) // Monday
            #expect(!window.contains(date(15, 0, 0), calendar: calendar)) // Tuesday
            #expect(!window.contains(date(14, 21, 59), calendar: calendar))
        }
        let allDay = InstallWindow(["start": "00:00", "end": "24:00"])!
        #expect(allDay.contains(date(14, 0, 0), calendar: calendar))
        #expect(allDay.contains(date(14, 23, 59), calendar: calendar))
    }

    /// The window follows the wall clock across a daylight saving change
    @Test func followsLocalTimeAcrossDaylightSavingChange() {
        let window = InstallWindow(["start": "01:00", "end": "04:00"])!
        // 2026-03-08 in Los Angeles: 02:00 to 03:00 does not exist
        let springForward = calendar.date(from: DateComponents(year: 2026, month: 3, day: 8, hour: 3, minute: 30))!
        #expect(window.contains(springForward, calendar: calendar))
        #expect(!window.contains(springForward.addingTimeInterval(3600), calendar: calendar)) // 04:30
        #expect(window.contains(springForward.addingTimeInterval(-3600), calendar: calendar)) // 01:30
        #expect(!window.contains(springForward.addingTimeInterval(-7200), calendar: calendar)) // 00:30
    }

    @Test func sameDayWindowStartInclusiveEndExclusive() {
        let window = InstallWindow(["start": "04:00", "end": "06:00"])!
        #expect(!window.contains(date(14, 3, 59), calendar: calendar))
        #expect(window.contains(date(14, 4, 0), calendar: calendar))
        #expect(window.contains(date(14, 5, 59), calendar: calendar))
        #expect(!window.contains(date(14, 6, 0), calendar: calendar))
        #expect(!window.contains(date(14, 12), calendar: calendar))
    }

    @Test func overnightWindowWraps() {
        let window = InstallWindow(["start": "22:00", "end": "05:00"])!
        #expect(window.isOvernight)
        #expect(window.contains(date(14, 22), calendar: calendar))
        #expect(window.contains(date(14, 23, 59), calendar: calendar))
        #expect(window.contains(date(15, 0, 30), calendar: calendar))
        #expect(window.contains(date(15, 4, 59), calendar: calendar))
        #expect(!window.contains(date(15, 5), calendar: calendar))
        #expect(!window.contains(date(14, 21, 59), calendar: calendar))
    }

    @Test func weekdaysMatchCaseInsensitively() {
        let window = InstallWindow(["start": "04:00", "end": "06:00", "weekdays": ["mon", "WED", "Friday"]])!
        #expect(window.weekdays == [2, 4, 6])
        #expect(window.contains(date(14, 5), calendar: calendar)) // Monday
        #expect(!window.contains(date(15, 5), calendar: calendar)) // Tuesday
        #expect(window.contains(date(16, 5), calendar: calendar)) // Wednesday
        #expect(window.contains(date(18, 5), calendar: calendar)) // Friday
    }

    @Test func overnightWeekdayUsesTheDayTheWindowOpened() {
        // Saturday night into Sunday morning
        let window = InstallWindow(["start": "22:00", "end": "05:00", "weekdays": ["Sat"]])!
        #expect(window.contains(date(19, 23), calendar: calendar)) // Saturday 23:00
        #expect(window.contains(date(20, 2), calendar: calendar)) // Sunday 02:00, opened Saturday
        #expect(!window.contains(date(20, 23), calendar: calendar)) // Sunday 23:00
        #expect(!window.contains(date(21, 2), calendar: calendar)) // Monday 02:00, opened Sunday
        // Sunday wraps back to Saturday
        let sunday = InstallWindow(["start": "22:00", "end": "05:00", "weekdays": ["Sun"]])!
        #expect(sunday.contains(date(21, 2), calendar: calendar)) // Monday 02:00, opened Sunday
        #expect(!sunday.contains(date(20, 2), calendar: calendar)) // Sunday 02:00, opened Saturday
    }

    @Test func decisionHoldsOutsideWindow() {
        let foo = item(start: "04:00", end: "06:00")
        #expect(installWindowDecision(for: foo, now: date(14, 5), calendar: calendar) == .insideWindow)
        let outside = installWindowDecision(for: foo, now: date(14, 12), calendar: calendar)
        #expect(outside == .outsideWindow(InstallWindow(start: 240, end: 360)))
        #expect(!outside.allowsInstall)
        #expect(installWindowDecision(for: ["name": "Bar"], now: date(14, 12), calendar: calendar) == .noWindow)
    }

    @Test func passedDeadlineOverridesWindow() {
        let foo = item(start: "04:00", end: "06:00")
        let noon = date(14, 12)
        let passed = installWindowDecision(
            for: foo, now: noon, calendar: calendar, forceInstallAfterDate: date(14, 9)
        )
        #expect(passed == .deadlinePassed)
        #expect(passed.allowsInstall)
        let future = installWindowDecision(
            for: foo, now: noon, calendar: calendar, forceInstallAfterDate: date(15, 9)
        )
        #expect(!future.allowsInstall)
    }

    @Test func descriptionIsReadable() {
        #expect(InstallWindow(start: 240, end: 360).description == "04:00-06:00")
        #expect(InstallWindow(start: 1320, end: 300, weekdays: [7, 1]).description == "22:00-05:00 Sun,Sat")
    }
}
