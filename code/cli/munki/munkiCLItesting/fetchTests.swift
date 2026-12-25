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

struct transientNetworkFailureTests {
    @Test(arguments: [
        NSURLErrorTimedOut,
        NSURLErrorCannotFindHost,
        NSURLErrorCannotConnectToHost,
        NSURLErrorNetworkConnectionLost,
        NSURLErrorDNSLookupFailed,
        NSURLErrorNotConnectedToInternet,
    ])
    func connectivityErrorsAreTransient(errorCode: Int) {
        let error = FetchError.connection(errorCode: errorCode, description: "")
        #expect(error.isTransientNetworkFailure)
    }

    /// Other connection errors, including TLS failures, are not transient
    @Test(arguments: [
        -1, // invalid URL
        0,
        NSURLErrorCancelled,
        NSURLErrorBadURL,
        NSURLErrorSecureConnectionFailed,
        NSURLErrorServerCertificateUntrusted,
        NSURLErrorClientCertificateRejected,
        NSURLErrorCannotWriteToFile,
        -9807, // errSSLXCertChainInvalid
    ])
    func otherConnectionErrorsAreNotTransient(errorCode: Int) {
        let error = FetchError.connection(errorCode: errorCode, description: "")
        #expect(!error.isTransientNetworkFailure)
    }

    /// Only connection errors can be transient, whatever the code
    @Test func otherErrorTypesAreNotTransient() {
        let code = NSURLErrorTimedOut
        #expect(!FetchError.download(errorCode: code, description: "").isTransientNetworkFailure)
        #expect(!FetchError.http(errorCode: code, description: "").isTransientNetworkFailure)
        #expect(!FetchError.http(errorCode: 503, description: "").isTransientNetworkFailure)
        #expect(!FetchError.fileSystem("").isTransientNetworkFailure)
        #expect(!FetchError.verification.isTransientNetworkFailure)
    }

    /// The description plays no part in the classification
    @Test func descriptionIsIgnored() {
        let description = "The request timed out."
        #expect(!FetchError.download(errorCode: -1, description: description).isTransientNetworkFailure)
        #expect(!FetchError.connection(errorCode: -1, description: description).isTransientNetworkFailure)
        #expect(FetchError.connection(
            errorCode: NSURLErrorTimedOut, description: "Insufficient disk space"
        ).isTransientNetworkFailure)
    }
}
