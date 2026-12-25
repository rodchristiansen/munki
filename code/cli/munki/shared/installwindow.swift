//
//  installwindow.swift
//  munki
//
//  Per-item install windows: a pkginfo can restrict automatic installs of an
//  item to certain hours of the day, and optionally certain weekdays.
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

/// The hours (and optionally the weekdays) during which an item may be
/// installed automatically. Parsed from the pkginfo `install_window` dictionary:
///
///     <key>install_window</key>
///     <dict>
///         <key>start</key>
///         <string>22:00</string>
///         <key>end</key>
///         <string>05:00</string>
///         <key>weekdays</key>
///         <array>
///             <string>Sat</string>
///             <string>Sun</string>
///         </array>
///     </dict>
///
/// `start` is inclusive and `end` is exclusive, both in the machine's local time.
/// `24:00` is accepted for either; as a `start` it is the same as `00:00`.
/// A `start` later than `end` is an overnight window. For the after-midnight part
/// of an overnight window, `weekdays` is matched against the day the window
/// opened, so `22:00`-`05:00` on `Sat` covers Saturday 22:00 to Sunday 05:00.
struct InstallWindow: Equatable {
    /// minutes after midnight
    let start: Int
    /// minutes after midnight
    let end: Int
    /// Calendar weekday numbers (1 = Sunday ... 7 = Saturday); empty means every day
    let weekdays: Set<Int>

    static let weekdayNames = ["sun": 1, "mon": 2, "tue": 3, "wed": 4, "thu": 5, "fri": 6, "sat": 7]

    /// Parses `HH:MM` (or `H:MM`) into minutes after midnight.
    static func minutes(from string: String) -> Int? {
        let parts = string.trimmingCharacters(in: .whitespaces).split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2,
              let hours = Int(parts[0]), let minutes = Int(parts[1]),
              (0 ... 24).contains(hours), (0 ... 59).contains(minutes),
              hours * 60 + minutes <= 24 * 60
        else {
            return nil
        }
        return hours * 60 + minutes
    }

    /// Returns nil when the value is missing or malformed. A malformed window
    /// imposes no restriction: it fails open rather than blocking the item forever.
    init?(_ value: Any?) {
        guard let dict = value as? PlistDict,
              let startString = dict["start"] as? String,
              let endString = dict["end"] as? String,
              let startMinutes = InstallWindow.minutes(from: startString),
              let end = InstallWindow.minutes(from: endString)
        else {
            return nil
        }
        // a start of 24:00 is midnight; left as 1440 it could never be reached
        let start = startMinutes % (24 * 60)
        if start == end {
            return nil
        }
        var weekdays = Set<Int>()
        if let weekdaysValue = dict["weekdays"] {
            guard let names = weekdaysValue as? [String] else {
                // weekdays were given but are not an array of strings: fail open
                return nil
            }
            for name in names {
                if let day = InstallWindow.weekdayNames[String(name.lowercased().prefix(3))] {
                    weekdays.insert(day)
                }
            }
            if weekdays.isEmpty, !names.isEmpty {
                // weekdays were given but none could be read: fail open
                return nil
            }
        }
        self.start = start
        self.end = end
        self.weekdays = weekdays
    }

    init(start: Int, end: Int, weekdays: Set<Int> = []) {
        self.start = start
        self.end = end
        self.weekdays = weekdays
    }

    var isOvernight: Bool {
        return start > end
    }

    /// Is `date` inside this window, in `calendar`'s time zone?
    func contains(_ date: Date, calendar: Calendar = Calendar.current) -> Bool {
        let components = calendar.dateComponents([.hour, .minute, .weekday], from: date)
        let minuteOfDay = (components.hour ?? 0) * 60 + (components.minute ?? 0)
        var weekday = components.weekday ?? 1

        let inHours: Bool
        if isOvernight {
            inHours = minuteOfDay >= start || minuteOfDay < end
            if minuteOfDay < end {
                // after midnight: this part of the window opened yesterday
                weekday = weekday == 1 ? 7 : weekday - 1
            }
        } else {
            inHours = minuteOfDay >= start && minuteOfDay < end
        }
        if !inHours {
            return false
        }
        return weekdays.isEmpty || weekdays.contains(weekday)
    }

    var description: String {
        let text = String(format: "%02d:%02d-%02d:%02d", start / 60, start % 60, end / 60, end % 60)
        if weekdays.isEmpty {
            return text
        }
        let names = ["Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat"]
        return text + " " + weekdays.sorted().map { names[$0 - 1] }.joined(separator: ",")
    }
}

/// Why an item may or may not be installed right now, as far as its
/// install window is concerned.
enum InstallWindowDecision: Equatable {
    /// the item has no install_window
    case noWindow
    /// the item has an install_window that could not be read; it is ignored
    case invalidWindow
    /// the current time is inside the item's window
    case insideWindow
    /// outside the window, but force_install_after_date has passed
    case deadlinePassed
    /// outside the window: hold the install
    case outsideWindow(InstallWindow)

    var allowsInstall: Bool {
        if case .outsideWindow = self {
            return false
        }
        return true
    }
}

/// Decides whether `item` (an InstallInfo managed_installs entry or a pkginfo)
/// may be installed at `now`. `forceInstallAfterDate` is expected to already be
/// adjusted to local time, as installinfo.swift does for force installs.
func installWindowDecision(
    for item: PlistDict,
    now: Date = Date(),
    calendar: Calendar = Calendar.current,
    forceInstallAfterDate: Date? = nil
) -> InstallWindowDecision {
    guard let value = item["install_window"] else {
        return .noWindow
    }
    guard let window = InstallWindow(value) else {
        return .invalidWindow
    }
    if window.contains(now, calendar: calendar) {
        return .insideWindow
    }
    if let deadline = forceInstallAfterDate, now >= deadline {
        return .deadlinePassed
    }
    return .outsideWindow(window)
}

/// The item's force_install_after_date in local time, the way
/// forceInstallPackageCheck() interprets it.
func localForceInstallAfterDate(_ item: PlistDict) -> Date? {
    guard let date = item["force_install_after_date"] as? Date else {
        return nil
    }
    return subtractTZOffsetFromDate(date)
}
