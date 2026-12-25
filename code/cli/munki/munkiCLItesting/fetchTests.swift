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
import Network
import Testing

struct headerDictFromListTests {
    /// Test basic splitting a string into header name and value
    @Test func parsesAuthHeader() async throws {
        let headers = ["Authorization: Basic foobarbaz"]
        let headerDict = headerDictFromList(headers)
        #expect(headerDict["Authorization"] == "Basic foobarbaz")
    }

    /// Test string with no colon separator
    @Test func ignoresBadlyFormattedString() async throws {
        let headers = ["Authorization Basic foobarbaz"]
        let headerDict = headerDictFromList(headers)
        // headerDict should contain only a value for User-Agent and nothing else
        #expect(headerDict == ["User-Agent": DEFAULT_USER_AGENT])
    }

    /// Ensure extra spaces after the colon are trimmed
    @Test func parsesAuthHeaderWithExtraWhitespace() async throws {
        let headers = ["Authorization:    Basic foobarbaz"]
        let headerDict = headerDictFromList(headers)
        #expect(headerDict["Authorization"] == "Basic foobarbaz")
    }

    /// Tests for issue in https://github.com/munki/munki/issues/1296/
    @Test func parsesValueContainingColon() async throws {
        let headers = ["Referer: https://foo.com"]
        let headerDict = headerDictFromList(headers)
        #expect(headerDict["Referer"] == "https://foo.com")
    }
}

/// Answers every request on a local port with one HTTP status
private final class OneStatusServer {
    let listener: NWListener

    init(status: Int) throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 8192) { _, _, _, _ in
                let response = "HTTP/1.1 \(status) Status\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(response.utf8), contentContext: .finalMessage,
                                isComplete: true, completion: .contentProcessed { _ in })
            }
        }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { state in
            if case .ready = state {
                ready.signal()
            }
        }
        listener.start(queue: .global())
        _ = ready.wait(timeout: .now() + 5)
    }

    deinit {
        listener.cancel()
    }

    var url: String {
        "http://127.0.0.1:\(listener.port?.rawValue ?? 0)/thing"
    }
}

struct fetchErrorNotFoundTests {
    private func failure(fetching url: String) throws -> FetchError? {
        let path = try #require(tempFile(), "Can't get a temp file path")
        do {
            _ = try getResourceIfChangedAtomically(url, destinationPath: path + ".dest")
        } catch let error as FetchError {
            return error
        }
        return nil
    }

    @Test func missingOnAServerIsNotFound() throws {
        let server = try OneStatusServer(status: 404)
        let error = try #require(try failure(fetching: server.url))
        #expect(error.httpStatusCode == 404, "\(error)")
        #expect(error.isNotFound)
    }

    @Test func serverErrorIsNotNotFound() throws {
        let server = try OneStatusServer(status: 501)
        let error = try #require(try failure(fetching: server.url))
        #expect(error.httpStatusCode == 501, "\(error)")
        #expect(!error.isNotFound)
    }

    @Test func missingFileInAFileRepoIsNotFound() throws {
        let error = try #require(try failure(fetching: "file:///nonexistent/thing"))
        #expect(error.isNotFound)
    }

    @Test func otherFailuresAreNotNotFound() {
        #expect(!FetchError.connection(errorCode: -1001, description: "").isNotFound)
        #expect(!FetchError.download(errorCode: -1, description: "disk full").isNotFound)
        #expect(!FetchError.fileSystem("Could not move file").isNotFound)
    }
}

struct httpsOnlyHeaderTests {
    private let configured = ["Authorization: Basic foobarbaz", "not a header"]

    private func request(_ url: String, httpsOnly: [String]) -> NSMutableURLRequest {
        let gurl = Gurl(options: GurlOptions(url: url, destinationPath: "/tmp/unused",
                                             httpsOnlyHeaders: httpsOnly))
        let request = NSMutableURLRequest(url: URL(string: url)!)
        request.setValue("Basic foobarbaz", forHTTPHeaderField: "Authorization")
        request.setValue("munki", forHTTPHeaderField: "User-Agent")
        gurl.removeHTTPSOnlyHeaders(from: request)
        return request
    }

    @Test func offByDefault() {
        #expect(httpsOnlyHeaderNames(configured, enabled: false) == [])
        let sent = request("http://munki/repo", httpsOnly: [])
        #expect(sent.value(forHTTPHeaderField: "Authorization") == "Basic foobarbaz")
    }

    @Test func namesOnlyTheConfiguredHeaders() {
        #expect(httpsOnlyHeaderNames(configured, enabled: true) == ["Authorization"])
        #expect(httpsOnlyHeaderNames(nil, enabled: true) == [])
    }

    @Test func withheldFromPlainHTTP() {
        let sent = request("http://munki/repo", httpsOnly: ["authorization"])
        #expect(sent.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(sent.value(forHTTPHeaderField: "User-Agent") == "munki")
    }

    @Test func sentOverHTTPS() {
        let sent = request("HTTPS://munki/repo", httpsOnly: ["Authorization"])
        #expect(sent.value(forHTTPHeaderField: "Authorization") == "Basic foobarbaz")
    }
}
