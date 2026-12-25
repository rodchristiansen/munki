//
//  manifestsTests.swift
//  munkiCLItesting
//
//  Created by Greg Neagle on 12/23/25.
//

import Testing

struct manifestsTests {
    /// Test that we can read a (plist) manifest file
    @Test func manifestDataReturnsExpectedDict() async throws {
        let manifestPath = try #require(
            TestingResource.path(for: "test_manifest.plist"),
            "Could not get path for test manifest"
        )
        let manifest = manifestData(manifestPath)
        #expect(manifest != nil)
        #expect(manifest!.isEmpty == false)
        #expect(manifest!["catalogs"] as? [String] == ["testing", "production"])
        #expect(manifest!["managed_installs"] as? [String] == ["Firefox", "GoogleChrome"])
    }

    /// Test that getManifestValue gets the expected values from a manifest file
    @Test func getManifestValueReturnsExpectedValue() async throws {
        let manifestPath = try #require(
            TestingResource.path(for: "test_manifest.plist"),
            "Could not get path for test manifest"
        )
        #expect(getManifestValue(manifestPath, forKey: "catalogs") as? [String] == ["testing", "production"])
        #expect(getManifestValue(manifestPath, forKey: "managed_installs") as? [String] == ["Firefox", "GoogleChrome"])
        #expect(getManifestValue(manifestPath, forKey: "managed_uninstalls") as? [String] == nil)
    }
}

struct manifestFallbackTests {
    /// Runs the chain against a repo where each name either has a manifest (nil)
    /// or fails with the given HTTP status
    private func walk(_ statuses: [String: Int?]) -> (asked: [String], used: String?, status: Int?) {
        var asked = [String]()
        do {
            let found = try firstAvailableManifest(
                ["mine", "Orphaned", "site_default"], configured: "mine"
            ) { name in
                asked.append(name)
                if let status = statuses[name] ?? 404 {
                    throw ManifestError.http(errorCode: status, description: "status \(status)")
                }
                return "/manifests/\(name)"
            }
            return (asked, found.identifier, nil)
        } catch let ManifestError.http(errorCode, _) {
            return (asked, nil, errorCode)
        } catch {
            return (asked, nil, nil)
        }
    }

    @Test func ownManifestIsUsedWhenItExists() {
        let result = walk(["mine": nil, "Orphaned": nil])
        #expect(result.asked == ["mine"])
        #expect(result.used == "mine")
    }

    @Test func missingManifestFallsBackInOrder() {
        #expect(walk(["Orphaned": nil, "site_default": nil]).used == "Orphaned")
        let result = walk(["site_default": nil])
        #expect(result.asked == ["mine", "Orphaned", "site_default"])
        #expect(result.used == "site_default")
    }

    @Test func nothingFoundReportsNotFound() {
        let result = walk([:])
        #expect(result.asked == ["mine", "Orphaned", "site_default"])
        #expect(result.status == 404)
    }

    @Test(arguments: [403, 500, 503])
    func otherErrorsNeverFallBack(status: Int) {
        let own = walk(["mine": status, "Orphaned": nil])
        #expect(own.asked == ["mine"])
        #expect(own.status == status)

        let later = walk(["Orphaned": status, "site_default": nil])
        #expect(later.asked == ["mine", "Orphaned"])
        #expect(later.status == status)
    }
}
