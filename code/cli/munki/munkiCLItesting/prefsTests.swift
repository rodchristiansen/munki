//
//  prefsTests.swift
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

import Testing

struct preflightFailureActionTests {
    @Test func missingValueAborts() {
        let result = preflightFailureAction(fromPrefValue: nil)
        #expect(result.action == .abort)
        #expect(result.isValid)
    }

    @Test func defaultPrefAborts() {
        let result = preflightFailureAction(
            fromPrefValue: DEFAULT_PREFS["PreflightFailureAction"]
        )
        #expect(result.action == .abort)
        #expect(result.isValid)
    }

    @Test func abortValueAborts() {
        let result = preflightFailureAction(fromPrefValue: "abort")
        #expect(result.action == .abort)
        #expect(result.isValid)
    }

    @Test func continueValueContinues() {
        let result = preflightFailureAction(fromPrefValue: "continue")
        #expect(result.action == .continue)
        #expect(result.isValid)
    }

    @Test(arguments: ["Continue", "CONTINUE", " continue ", "continue\n"])
    func continueIgnoresCaseAndWhitespace(value: String) {
        let result = preflightFailureAction(fromPrefValue: value)
        #expect(result.action == .continue)
        #expect(result.isValid)
    }

    @Test(arguments: ["", "ignore", "warn", "continue anyway", "true"])
    func unknownStringAbortsAndIsInvalid(value: String) {
        let result = preflightFailureAction(fromPrefValue: value)
        #expect(result.action == .abort)
        #expect(!result.isValid)
    }

    @Test func nonStringValueAbortsAndIsInvalid() {
        for value: Any in [true, 1, ["continue"]] {
            let result = preflightFailureAction(fromPrefValue: value)
            #expect(result.action == .abort)
            #expect(!result.isValid)
        }
    }

    @Test func preferenceIsListedForShowConfig() {
        #expect(CONFIG_KEY_NAMES.contains("PreflightFailureAction"))
    }
}
