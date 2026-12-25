//
//  fetchTests.swift
//  munkiCLItesting
//
//  Created by Greg Neagle on 12/23/25.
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

struct headerDictFromListTests {
    /// Test basic splitting a string into header name and value
    @Test func parsesAuthHeader() {
        let headers = ["Authorization: Basic foobarbaz"]
        let headerDict = headerDictFromList(headers)
        #expect(headerDict["Authorization"] == "Basic foobarbaz")
    }

    /// Test string with no colon separator
    @Test func ignoresBadlyFormattedString() {
        let headers = ["Authorization Basic foobarbaz"]
        let headerDict = headerDictFromList(headers)
        // headerDict should contain only a value for User-Agent and nothing else
        #expect(headerDict == ["User-Agent": DEFAULT_USER_AGENT])
    }

    /// Ensure extra spaces after the colon are trimmed
    @Test func parsesAuthHeaderWithExtraWhitespace() {
        let headers = ["Authorization:    Basic foobarbaz"]
        let headerDict = headerDictFromList(headers)
        #expect(headerDict["Authorization"] == "Basic foobarbaz")
    }

    /// Tests for issue in https://github.com/munki/munki/issues/1296/
    @Test func parsesValueContainingColon() {
        let headers = ["Referer: https://foo.com"]
        let headerDict = headerDictFromList(headers)
        #expect(headerDict["Referer"] == "https://foo.com")
    }
}

struct httpsOnlyHeaderTests {
    let customHeaders = ["Authorization: Basic foobarbaz", "X-Custom: value"]

    /// Names come from the custom header list; the default User-Agent is not included
    @Test func namesExcludeUserAgent() async throws {
        #expect(httpsOnlyHeaderNames(customHeaders) == ["Authorization", "X-Custom"])
        #expect(httpsOnlyHeaderNames(["User-Agent: custom"]).isEmpty)
        #expect(httpsOnlyHeaderNames(nil).isEmpty)
    }

    /// With no https-only headers defined, everything is sent over plain http
    @Test func sendsAllHeadersOverHttpByDefault() async throws {
        let headers = headerDictFromList(customHeaders)
        let allowed = headersAllowed(
            headers,
            httpsOnly: [],
            for: URL(string: "http://munki.example.com/repo/catalogs/all")
        )
        #expect(allowed == headers)
    }

    /// Everything is sent over https
    @Test func sendsAllHeadersOverHttps() async throws {
        let headers = headerDictFromList(customHeaders)
        let allowed = headersAllowed(
            headers,
            httpsOnly: httpsOnlyHeaderNames(customHeaders),
            for: URL(string: "https://munki.example.com/repo/catalogs/all")
        )
        #expect(allowed == headers)
    }

    /// Custom headers are withheld over plain http; User-Agent is still sent
    @Test func withholdsCustomHeadersOverHttp() async throws {
        let allowed = headersAllowed(
            headerDictFromList(customHeaders),
            httpsOnly: httpsOnlyHeaderNames(customHeaders),
            for: URL(string: "http://munki.example.com/repo/catalogs/all")
        )
        #expect(allowed == ["User-Agent": DEFAULT_USER_AGENT])
    }

    /// A value middleware sets for an https-only header is withheld as well,
    /// whatever case it uses for the name; headers it adds under other names are sent
    @Test func withholdsMiddlewareValuesForCustomHeaderNamesOverHttp() async throws {
        var headers = headerDictFromList(customHeaders)
        headers["Authorization"] = nil
        headers["authorization"] = "Bearer set-by-middleware"
        headers["X-Middleware"] = "added-by-middleware"
        let allowed = headersAllowed(
            headers,
            httpsOnly: httpsOnlyHeaderNames(customHeaders),
            for: URL(string: "http://munki.example.com/repo/catalogs/all")
        )
        #expect(allowed == [
            "User-Agent": DEFAULT_USER_AGENT,
            "X-Middleware": "added-by-middleware",
        ])
    }

    /// Scheme and header name matching are case-insensitive
    @Test func matchingIsCaseInsensitive() async throws {
        let allowed = headersAllowed(
            ["authorization": "Basic foobarbaz"],
            httpsOnly: ["Authorization"],
            for: URL(string: "HTTP://munki.example.com/repo")
        )
        #expect(allowed.isEmpty)
        #expect(urlAllowsHTTPSOnlyHeaders(URL(string: "HTTPS://munki.example.com/repo")))
        #expect(!urlAllowsHTTPSOnlyHeaders(nil))
    }

    /// A redirect from https to http loses the https-only headers
    @Test func removesHeadersOnRedirectToHttp() async throws {
        let gurl = Gurl(options: GurlOptions(
            url: "https://munki.example.com/repo/pkgs/foo.pkg",
            destinationPath: "/tmp/foo.pkg",
            httpsOnlyHeaders: ["Authorization"],
            log: { _ in }
        ))
        var redirect = URLRequest(url: URL(string: "http://cache.example.com/repo/pkgs/foo.pkg")!)
        redirect.setValue("Basic foobarbaz", forHTTPHeaderField: "Authorization")
        redirect.setValue(DEFAULT_USER_AGENT, forHTTPHeaderField: "User-Agent")
        let newRequest = gurl.removingHTTPSOnlyHeaders(from: redirect)
        #expect(newRequest.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(newRequest.value(forHTTPHeaderField: "User-Agent") == DEFAULT_USER_AGENT)
    }

    /// A redirect to another https URL keeps them
    @Test func keepsHeadersOnRedirectToHttps() async throws {
        let gurl = Gurl(options: GurlOptions(
            url: "https://munki.example.com/repo/pkgs/foo.pkg",
            destinationPath: "/tmp/foo.pkg",
            httpsOnlyHeaders: ["Authorization"],
            log: { _ in }
        ))
        var redirect = URLRequest(url: URL(string: "https://cdn.example.com/repo/pkgs/foo.pkg")!)
        redirect.setValue("Basic foobarbaz", forHTTPHeaderField: "Authorization")
        let newRequest = gurl.removingHTTPSOnlyHeaders(from: redirect)
        #expect(newRequest.value(forHTTPHeaderField: "Authorization") == "Basic foobarbaz")
    }
}
