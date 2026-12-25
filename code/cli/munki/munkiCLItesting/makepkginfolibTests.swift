//
//  makepkginfolibTests.swift
//  munkiCLItesting
//
//  Created by Greg Neagle on 5/9/25.
//

import Foundation
import Testing

struct pkginfolibTests {
    @Test func getOneMinimumOSVersionFromInstalls() {
        let pkginfo: PlistDict = [
            "installs": [
                ["minosversion": "10.11.0"],
            ],
        ]
        #expect(getMinimumOSVersionFromInstallsApps(pkginfo) == "10.11.0")
    }

    @Test func getHighestMinimumOSVersionFromInstalls() {
        let pkginfo: PlistDict = [
            "installs": [
                ["minosversion": "11.0"],
                ["minosversion": "10.15.0"],
            ],
        ]
        #expect(getMinimumOSVersionFromInstallsApps(pkginfo) == "11.0")
    }

    @Test func getHighestMinimumOSVersionFromInstallsAndPkginfoHigher() {
        let pkginfo: PlistDict = [
            "installs": [
                ["minosversion": "11.0"],
                ["minosversion": "10.15.0"],
            ],
            "minimum_os_version": "12.0",
        ]
        #expect(getMinimumOSVersionFromInstallsApps(pkginfo) == "12.0")
    }

    @Test func getHighestMinimumOSVersionFromInstallsAndPkginfoLower() {
        let pkginfo: PlistDict = [
            "installs": [
                ["minosversion": "11.0"],
                ["minosversion": "10.15.0"],
            ],
            "minimum_os_version": "10.7",
        ]
        #expect(getMinimumOSVersionFromInstallsApps(pkginfo) == "11.0")
    }

    @Test func getHighestMinimumOSVersionFromEmptyInstallsIsNil() {
        let pkginfo: PlistDict = [:]
        #expect(getMinimumOSVersionFromInstallsApps(pkginfo) == nil)
    }

    @Test func getHighestMinimumOSVersionFromStageOsInstallerIsNil() {
        let pkginfo: PlistDict = [
            "installer_type": "stage_os_installer",
            "installs": [
                ["minosversion": "11.0"],
                ["minosversion": "10.15.0"],
            ],
            "minimum_os_version": "10.7",
        ]
        #expect(getMinimumOSVersionFromInstallsApps(pkginfo) == nil)
    }
}

/// A repo held in memory
private final class MemoryRepo: Repo {
    var files = [String: Data]()

    init() {}
    init(_: String) throws {}

    func list(_ kind: String) async throws -> [String] {
        files.keys.filter { $0.hasPrefix(kind + "/") }.map { String($0.dropFirst(kind.count + 1)) }.sorted()
    }

    func get(_ identifier: String) async throws -> Data { files[identifier] ?? Data() }
    func get(_: String, toFile _: String) async throws {}
    func put(_ identifier: String, content: Data) async throws { files[identifier] = content }
    func put(_: String, fromFile _: String) async throws {}
    func delete(_ identifier: String) async throws { files[identifier] = nil }
    func pathFor(_: String) -> String? { nil }
}

struct duplicateItemTests {
    private func warnings(_ items: [String: PlistDict]) async throws -> [String] {
        let repo = MemoryRepo()
        for (name, item) in items {
            repo.files["pkgsinfo/\(name)"] = try plistToData(item)
        }
        var maker = try await CatalogsMaker(repo: repo, options: MakeCatalogOptions(skipPkgCheck: true))
        await maker.makecatalogs()
        return maker.warnings.filter { $0.contains("same name, version") }
    }

    private let item: PlistDict = ["name": "Foo", "version": "1.0", "catalogs": ["testing"]]

    private func item(_ changes: PlistDict) -> PlistDict {
        item.merging(changes) { _, new in new }
    }

    @Test func warnsOncePerPairOfFiles() async throws {
        let both = item(["catalogs": ["testing", "production"]])
        let result = try await warnings(["a": both, "b": both.merging(["version": "1.0.0"]) { _, new in new }])
        #expect(result.count == 1)
        #expect(result.first?.contains("pkgsinfo/a and pkgsinfo/b") ?? false)
        #expect(result.first?.contains("production") ?? false)
    }

    @Test func itemsAClientCanTellApartAreFine() async throws {
        let result = try await warnings([
            "arm": item(["supported_architectures": ["arm64"]]),
            "intel": item(["supported_architectures": ["x86_64"]]),
            "new-os": item(["minimum_os_version": "15.0"]),
            "other-version": item(["version": "2.0"]),
            "other-catalog": item(["catalogs": ["production"]]),
        ])
        #expect(result.isEmpty)
    }
}
