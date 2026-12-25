//
//  manifestsTests.swift
//  munkiCLItesting
//
//  Created by Greg Neagle on 12/23/25.
//

import Testing

@Suite(.serialized)
struct manifestsTests {
    @Test func prepareManifestDestinationReplacesCachedManifestFile() throws {
        let testDirectoryPath = try #require(
            TempDir.shared.path, "Can't get temp directory path"
        )
        let manifestDirectory = testDirectoryPath + "/manifest-file-\(UUID().uuidString)"
        try #require(
            FileManager.default.createFile(
                atPath: manifestDirectory,
                contents: Data("cached manifest".utf8),
                attributes: nil
            ),
            "Can't create cached manifest file"
        )

        let manifestPath = manifestDirectory + "/child"
        #expect(prepareManifestDestination(manifestPath, cacheRoot: testDirectoryPath))
        #expect(pathIsDirectory(manifestDirectory))
    }

    @Test func prepareManifestDestinationReplacesCachedAncestorManifest() throws {
        let testDirectoryPath = try #require(
            TempDir.shared.path, "Can't get temp directory path"
        )
        let ancestorPath = testDirectoryPath + "/ancestor-file-\(UUID().uuidString)"
        let manifestDirectory = ancestorPath + "/nested/manifest"
        try #require(
            FileManager.default.createFile(
                atPath: ancestorPath,
                contents: Data("cached manifest".utf8),
                attributes: nil
            ),
            "Can't create cached ancestor manifest"
        )

        let manifestPath = manifestDirectory + "/child"
        #expect(prepareManifestDestination(manifestPath, cacheRoot: testDirectoryPath))
        #expect(pathIsDirectory(manifestDirectory))
    }

    @Test func prepareManifestDestinationReplacesParentSymlink() throws {
        let testDirectoryPath = try #require(
            TempDir.shared.path, "Can't get temp directory path"
        )
        let targetPath = testDirectoryPath + "/target-directory-\(UUID().uuidString)"
        let manifestDirectory = testDirectoryPath + "/manifest-link-\(UUID().uuidString)"
        let targetContents = targetPath + "/preserved"
        try FileManager.default.createDirectory(
            atPath: targetPath, withIntermediateDirectories: false
        )
        try #require(
            FileManager.default.createFile(atPath: targetContents, contents: nil),
            "Can't create file in symlink target"
        )
        try FileManager.default.createSymbolicLink(
            atPath: manifestDirectory, withDestinationPath: targetPath
        )

        let manifestPath = manifestDirectory + "/child"
        #expect(prepareManifestDestination(manifestPath, cacheRoot: testDirectoryPath))
        #expect(pathIsDirectory(manifestDirectory))
        #expect(!pathIsSymlink(manifestDirectory))
        #expect(pathIsRegularFile(targetContents))
    }

    @Test func prepareManifestDestinationRemovesCachedDirectory() throws {
        let testDirectoryPath = try #require(
            TempDir.shared.path, "Can't get temp directory path"
        )
        let manifestPath = testDirectoryPath + "/manifest-directory-\(UUID().uuidString)"
        let cachedChildPath = manifestPath + "/cached-child"
        try FileManager.default.createDirectory(
            atPath: manifestPath, withIntermediateDirectories: false
        )
        try #require(
            FileManager.default.createFile(
                atPath: cachedChildPath,
                contents: Data("cached manifest".utf8),
                attributes: nil
            ),
            "Can't create cached child manifest"
        )

        #expect(prepareManifestDestination(manifestPath, cacheRoot: testDirectoryPath))
        #expect(!pathExists(manifestPath))
        #expect(
            FileManager.default.createFile(
                atPath: manifestPath,
                contents: Data("new parent manifest".utf8),
                attributes: nil
            )
        )
        #expect(pathIsRegularFile(manifestPath))
    }

    @Test func prepareManifestDestinationPreservesCachedManifestFile() throws {
        let testDirectoryPath = try #require(
            TempDir.shared.path, "Can't get temp directory path"
        )
        let manifestPath = testDirectoryPath + "/cached-manifest-\(UUID().uuidString)"
        let contents = Data("cached manifest".utf8)
        try #require(
            FileManager.default.createFile(
                atPath: manifestPath, contents: contents, attributes: nil
            ),
            "Can't create cached manifest"
        )

        #expect(prepareManifestDestination(manifestPath, cacheRoot: testDirectoryPath))
        #expect(try Data(contentsOf: URL(fileURLWithPath: manifestPath)) == contents)
    }

    @Test func prepareManifestDestinationReplacesFinalSymlink() throws {
        let testDirectoryPath = try #require(
            TempDir.shared.path, "Can't get temp directory path"
        )
        let targetPath = testDirectoryPath + "/target-file-\(UUID().uuidString)"
        let manifestPath = testDirectoryPath + "/manifest-link-\(UUID().uuidString)"
        try #require(
            FileManager.default.createFile(atPath: targetPath, contents: nil),
            "Can't create symlink target"
        )
        try FileManager.default.createSymbolicLink(
            atPath: manifestPath, withDestinationPath: targetPath
        )

        #expect(prepareManifestDestination(manifestPath, cacheRoot: testDirectoryPath))
        #expect(!pathExists(manifestPath))
        #expect(pathIsRegularFile(targetPath))
    }

    @Test func prepareManifestDestinationReplacesDanglingSymlink() throws {
        let testDirectoryPath = try #require(
            TempDir.shared.path, "Can't get temp directory path"
        )
        let missingTargetPath = testDirectoryPath + "/missing-\(UUID().uuidString)"
        let manifestPath = testDirectoryPath + "/manifest-link-\(UUID().uuidString)"
        try FileManager.default.createSymbolicLink(
            atPath: manifestPath, withDestinationPath: missingTargetPath
        )

        #expect(prepareManifestDestination(manifestPath, cacheRoot: testDirectoryPath))
        #expect(!pathIsSymlink(manifestPath))
        #expect(!pathExists(manifestPath))
        #expect(!pathExists(missingTargetPath))
    }

    @Test func prepareManifestDestinationRejectsCacheRoot() throws {
        let testDirectoryPath = try #require(
            TempDir.shared.path, "Can't get temp directory path"
        )

        #expect(!prepareManifestDestination(testDirectoryPath, cacheRoot: testDirectoryPath))
        #expect(pathIsDirectory(testDirectoryPath))
    }

    @Test func prepareManifestDestinationRejectsPathOutsideCache() throws {
        let testDirectoryPath = try #require(
            TempDir.shared.path, "Can't get temp directory path"
        )
        let cacheRoot = testDirectoryPath + "/cache-\(UUID().uuidString)"
        let outsidePath = testDirectoryPath + "/outside-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            atPath: cacheRoot, withIntermediateDirectories: false
        )
        try FileManager.default.createDirectory(
            atPath: outsidePath, withIntermediateDirectories: false
        )

        #expect(!prepareManifestDestination(outsidePath, cacheRoot: cacheRoot))
        #expect(pathIsDirectory(outsidePath))
    }

    /// Test that we can read a (plist) manifest file
    @Test func manifestDataReturnsExpectedDict() throws {
        let manifestPath = try #require(
            TestingResource.path(for: "test_manifest.plist"),
            "Could not get path for test manifest"
        )
        let manifest = manifestData(manifestPath)
        #expect(manifest != nil)
        #expect(manifest?.isEmpty == false)
        #expect(try #require(manifest?["catalogs"]) as? [String] == ["testing", "production"])
        #expect(try #require(manifest?["managed_installs"]) as? [String] == ["Firefox", "GoogleChrome"])
    }

    /// Test that getManifestValue gets the expected values from a manifest file
    @Test func getManifestValueReturnsExpectedValue() throws {
        let manifestPath = try #require(
            TestingResource.path(for: "test_manifest.plist"),
            "Could not get path for test manifest"
        )
        #expect(getManifestValue(manifestPath, forKey: "catalogs") as? [String] == ["testing", "production"])
        #expect(getManifestValue(manifestPath, forKey: "managed_installs") as? [String] == ["Firefox", "GoogleChrome"])
        #expect(getManifestValue(manifestPath, forKey: "managed_uninstalls") as? [String] == nil)
    }

    /// Writes manifests to a temp directory and adds them to the Manifests
    /// cache so getManifest() returns them without contacting a server.
    /// Returns a dictionary of manifest names to local paths.
    private func cacheTestManifests(_ manifests: [String: PlistDict]) throws -> [String: String] {
        let testDirectoryPath = try #require(
            TempDir.shared.path, "Can't get temp directory path"
        )
        let manifestDirectory = testDirectoryPath + "/manifests-\(UUID().uuidString)"
        try FileManager.default.createDirectory(
            atPath: manifestDirectory, withIntermediateDirectories: true
        )
        var paths = [String: String]()
        for (name, manifest) in manifests {
            let manifestPath = manifestDirectory + "/" + name
            try writePlist(manifest, toFile: manifestPath)
            Manifests.shared.set(name, path: manifestPath)
            paths[name] = manifestPath
        }
        return paths
    }

    /// Removes test manifests from the Manifests cache
    private func uncacheTestManifests(_ names: [String]) {
        for name in names {
            Manifests.shared.delete(name)
        }
    }

    /// Test that a primary manifest that includes itself is skipped
    /// without being processed again. The primary manifest is processed
    /// from its data under its own name, as checkForUpdates does, and is
    /// deliberately not in the Manifests cache: re-entering it would mean
    /// fetching it, which would throw here.
    @Test func primaryManifestIncludingItselfIsSkipped() async throws {
        let primary: PlistDict = [
            "included_manifests": ["selfIncludingPrimary"],
            "featured_items": ["PrimaryItem"],
        ]
        var installInfo = PlistDict()
        try await processManifest(
            primary,
            forKey: "featured_items",
            installInfo: &installInfo,
            parentCatalogs: ["testing"],
            manifestName: "selfIncludingPrimary"
        )
        #expect(installInfo["featured_items"] as? [String] == ["PrimaryItem"])
    }

    /// Test that an included manifest that includes itself is processed
    /// without recursing forever. The manifest is in the cache, so without
    /// the guard this would never return; the time limit turns that into
    /// a failure.
    @Test(.timeLimit(.minutes(1)))
    func includedManifestIncludingItselfIsSkipped() async throws {
        let paths = try cacheTestManifests([
            "selfIncluding": [
                "included_manifests": ["selfIncluding"],
                "featured_items": ["IncludedItem"],
            ],
        ])
        defer { uncacheTestManifests(Array(paths.keys)) }

        let primary: PlistDict = [
            "included_manifests": ["selfIncluding"],
            "featured_items": ["PrimaryItem"],
        ]
        var installInfo = PlistDict()
        try await processManifest(
            primary,
            forKey: "featured_items",
            installInfo: &installInfo,
            parentCatalogs: ["testing"],
            manifestName: "selfIncludingParent"
        )
        let featuredItems = installInfo["featured_items"] as? [String] ?? []
        #expect(Set(featuredItems) == ["PrimaryItem", "IncludedItem"])
    }

    /// Test that two cached manifests that include each other are each
    /// processed once. As above, a regression here would recurse forever,
    /// so the test has a time limit.
    @Test(.timeLimit(.minutes(1)))
    func cachedManifestsIncludingEachOtherAreSkipped() async throws {
        let paths = try cacheTestManifests([
            "cycleB": [
                "included_manifests": ["cycleC"],
                "featured_items": ["ItemB"],
            ],
            "cycleC": [
                "included_manifests": ["cycleB"],
                "featured_items": ["ItemC"],
            ],
        ])
        defer { uncacheTestManifests(Array(paths.keys)) }

        let primary: PlistDict = [
            "included_manifests": ["cycleB"],
            "featured_items": ["TopItem"],
        ]
        var installInfo = PlistDict()
        try await processManifest(
            primary,
            forKey: "featured_items",
            installInfo: &installInfo,
            parentCatalogs: ["testing"],
            manifestName: "top"
        )
        let featuredItems = installInfo["featured_items"] as? [String] ?? []
        #expect(Set(featuredItems) == ["TopItem", "ItemB", "ItemC"])
    }

    /// Test that a manifest that includes the primary manifest is caught
    /// on the first hop, without fetching the primary manifest again
    @Test func manifestIncludingPrimaryManifestIsSkipped() async throws {
        let paths = try cacheTestManifests([
            "mutualB": [
                "included_manifests": ["mutualA"],
                "featured_items": ["ItemB"],
            ],
        ])
        defer { uncacheTestManifests(Array(paths.keys)) }

        // mutualA is the primary manifest and is not in the cache
        let primary: PlistDict = [
            "included_manifests": ["mutualB"],
            "featured_items": ["ItemA"],
        ]
        var installInfo = PlistDict()
        try await processManifest(
            primary,
            forKey: "featured_items",
            installInfo: &installInfo,
            parentCatalogs: ["testing"],
            manifestName: "mutualA"
        )
        let featuredItems = installInfo["featured_items"] as? [String] ?? []
        #expect(Set(featuredItems) == ["ItemA", "ItemB"])
    }

    /// Test that a conditional item that includes the primary manifest is
    /// skipped without fetching the primary manifest again
    @Test func conditionalItemIncludingPrimaryManifestIsSkipped() async throws {
        let conditionalItem: PlistDict = [
            "condition": "TRUEPREDICATE",
            "included_manifests": ["conditionalPrimary"],
            "featured_items": ["ConditionalItem"],
        ]
        let primary: PlistDict = [
            "conditional_items": [conditionalItem],
            "featured_items": ["PrimaryItem"],
        ]
        // TRUEPREDICATE doesn't need real machine facts, so provide
        // placeholder info rather than gathering it from this machine.
        // This suite is serialized and is the only one using PredicateInfo.
        let savedPredicateInfo = PredicateInfo.shared.info
        PredicateInfo.shared.info = ["os_vers": "test"]
        defer { PredicateInfo.shared.info = savedPredicateInfo }

        var installInfo = PlistDict()
        try await processManifest(
            primary,
            forKey: "featured_items",
            installInfo: &installInfo,
            parentCatalogs: ["testing"],
            manifestName: "conditionalPrimary"
        )
        let featuredItems = installInfo["featured_items"] as? [String] ?? []
        #expect(Set(featuredItems) == ["PrimaryItem", "ConditionalItem"])
    }

    /// Test that nested included manifests are all processed, and that a
    /// manifest included from more than one place isn't treated as a
    /// circular reference
    @Test func nestedIncludedManifestsAreProcessed() async throws {
        let paths = try cacheTestManifests([
            "left": [
                "included_manifests": ["shared"],
                "featured_items": ["LeftItem"],
            ],
            "right": [
                "included_manifests": ["shared"],
                "featured_items": ["RightItem"],
            ],
            "shared": [
                "featured_items": ["SharedItem"],
            ],
        ])
        defer { uncacheTestManifests(Array(paths.keys)) }

        let primary: PlistDict = [
            "included_manifests": ["left", "right"],
        ]
        var installInfo = PlistDict()
        try await processManifest(
            primary,
            forKey: "featured_items",
            installInfo: &installInfo,
            parentCatalogs: ["testing"],
            manifestName: "top"
        )
        let featuredItems = installInfo["featured_items"] as? [String] ?? []
        #expect(Set(featuredItems) == ["LeftItem", "RightItem", "SharedItem"])
    }

    /// Test that manifest keys map to the installInfo lists that hold
    /// their entries
    @Test func installInfoListNameMapsManifestKeys() {
        #expect(installInfoListName(forManifestKey: "managed_installs") == "managed_installs")
        #expect(installInfoListName(forManifestKey: "managed_updates") == "managed_installs")
        #expect(installInfoListName(forManifestKey: "managed_uninstalls") == "removals")
        #expect(installInfoListName(forManifestKey: "optional_installs") == "optional_installs")
        #expect(installInfoListName(forManifestKey: "optional_uninstalls") == "optional_uninstalls")
        #expect(installInfoListName(forManifestKey: "default_installs") == nil)
        #expect(installInfoListName(forManifestKey: "featured_items") == nil)
    }

    /// Test that manifests naming an item are recorded once each, in the
    /// order seen, under the item's name without any version
    @Test func recordSourceManifestKeepsOrderWithoutDuplicates() {
        var table = SourceManifestTable()
        for (manifest, item) in [
            ("site_default", "Firefox"),
            ("design", "Firefox-125.0"),
            ("site_default", "Firefox"),
            ("design", "apps/GoogleChrome"),
        ] {
            recordSourceManifest(
                manifest, forItem: item, manifestKey: "managed_installs", in: &table
            )
        }
        recordSourceManifest(
            "updates", forItem: "Firefox", manifestKey: "managed_updates", in: &table
        )
        recordSourceManifest(
            "cleanup", forItem: "Firefox", manifestKey: "managed_uninstalls", in: &table
        )
        #expect(table["managed_installs"]?["Firefox"] == ["site_default", "design", "updates"])
        #expect(table["managed_installs"]?["GoogleChrome"] == ["design"])
        #expect(table["removals"]?["Firefox"] == ["cleanup"])
    }

    /// Test that manifest keys without item entries record nothing
    @Test func recordSourceManifestIgnoresKeysWithoutEntries() {
        var table = SourceManifestTable()
        for key in ["default_installs", "featured_items", "catalogs"] {
            recordSourceManifest(
                "site_default", forItem: "Firefox", manifestKey: key, in: &table
            )
        }
        #expect(table.isEmpty)
    }

    /// Test that recorded manifests are added to the matching entries only,
    /// that items no manifest named are left alone, and that nothing else
    /// in installInfo changes: in particular, no top-level key is added
    @Test func addSourceManifestsAnnotatesNamedEntriesOnly() {
        let managedInstallEntries: [PlistDict] = [
            ["name": "Firefox", "installed": false, "requires": ["FirefoxHelper"]],
            ["name": "FirefoxHelper", "installed": false],
        ]
        let removalEntries: [PlistDict] = [
            ["name": "Firefox", "installed": false],
            ["name": "OldTool", "installed": true],
        ]
        let optionalInstallEntries: [PlistDict] = [
            ["name": "Firefox", "installed": false],
        ]
        var installInfo: PlistDict = [
            "managed_installs": managedInstallEntries,
            "removals": removalEntries,
            "optional_installs": optionalInstallEntries,
            "optional_uninstalls": [PlistDict](),
            "managed_updates": ["Firefox"],
            "processed_installs": ["FirefoxHelper", "Firefox"],
        ]
        let originalKeys = Set(installInfo.keys)
        var table = SourceManifestTable()
        recordSourceManifest(
            "site_default", forItem: "Firefox", manifestKey: "managed_installs", in: &table
        )
        recordSourceManifest(
            "SelfServeManifest", forItem: "Firefox", manifestKey: "managed_installs", in: &table
        )
        recordSourceManifest(
            "cleanup", forItem: "OldTool-1.0", manifestKey: "managed_uninstalls", in: &table
        )
        recordSourceManifest(
            "optional", forItem: "Firefox", manifestKey: "optional_installs", in: &table
        )
        recordSourceManifest(
            "optional", forItem: "NotInAnyCatalog", manifestKey: "optional_uninstalls", in: &table
        )

        addSourceManifests(from: table, to: &installInfo)

        let managedInstalls = installInfo["managed_installs"] as? [PlistDict] ?? []
        #expect(managedInstalls.count == 2)
        #expect(managedInstalls.first?["source_manifests"] as? [String] == ["site_default", "SelfServeManifest"])
        #expect(managedInstalls.first?["requires"] as? [String] == ["FirefoxHelper"])
        // only here because Firefox requires it
        #expect(managedInstalls.last?["source_manifests"] == nil)

        let removals = installInfo["removals"] as? [PlistDict] ?? []
        #expect(removals.first?["source_manifests"] == nil)
        #expect(removals.last?["source_manifests"] as? [String] == ["cleanup"])

        let optionalInstalls = installInfo["optional_installs"] as? [PlistDict] ?? []
        #expect(optionalInstalls.first?["source_manifests"] as? [String] == ["optional"])
        #expect((installInfo["optional_uninstalls"] as? [PlistDict])?.isEmpty == true)

        // no top-level keys come or go, and the other keys are untouched
        #expect(Set(installInfo.keys) == originalKeys)
        #expect(installInfo["managed_updates"] as? [String] == ["Firefox"])
        #expect(installInfo["processed_installs"] as? [String] == ["FirefoxHelper", "Firefox"])
    }

    /// Test that installInfo is unchanged when no manifest named anything
    @Test func addSourceManifestsWithNothingRecordedChangesNothing() {
        let managedInstallEntries: [PlistDict] = [
            ["name": "Firefox", "installed": true],
        ]
        let original: PlistDict = [
            "managed_installs": managedInstallEntries,
            "removals": [PlistDict](),
        ]
        var installInfo = original
        addSourceManifests(from: SourceManifestTable(), to: &installInfo)
        #expect((installInfo as NSDictionary).isEqual(to: original))
    }

    /// Test that processing manifests records the manifest that names each
    /// item: included manifests by their own names, and items in
    /// conditional_items under the manifest that contains them. The catalog
    /// named here doesn't exist, so no item is found and nothing is
    /// scheduled; only the bookkeeping is under test. The bookkeeping must
    /// stay out of installInfo, since installInfo is what gets written to
    /// InstallInfo.plist.
    @Test func processManifestRecordsSourceManifests() async throws {
        let conditionalItem: PlistDict = [
            "condition": "TRUEPREDICATE",
            "managed_uninstalls": ["SourceTestConditional", "SourceTestShared"],
        ]
        let paths = try cacheTestManifests([
            "sourceTestIncluded": [
                "conditional_items": [conditionalItem],
                "managed_uninstalls": ["SourceTestIncluded", "SourceTestShared"],
            ],
        ])
        defer { uncacheTestManifests(Array(paths.keys)) }

        let primary: PlistDict = [
            "included_manifests": ["sourceTestIncluded"],
            "managed_uninstalls": ["SourceTestShared-1.0", "SourceTestPrimary"],
            "featured_items": ["SourceTestFeatured"],
        ]
        // TRUEPREDICATE doesn't need real machine facts; see
        // conditionalItemIncludingPrimaryManifestIsSkipped
        let savedPredicateInfo = PredicateInfo.shared.info
        PredicateInfo.shared.info = ["os_vers": "test"]
        defer { PredicateInfo.shared.info = savedPredicateInfo }
        // This suite is serialized and is the only one using SourceManifests
        SourceManifests.shared.reset()
        defer { SourceManifests.shared.reset() }

        var installInfo = PlistDict()
        for key in ["managed_uninstalls", "featured_items"] {
            try await processManifest(
                primary,
                forKey: key,
                installInfo: &installInfo,
                parentCatalogs: ["source-manifest-test-missing-catalog"],
                manifestName: "sourceTestPrimary"
            )
        }
        #expect(installInfo["source_manifests"] == nil)
        let table = SourceManifests.shared.table
        #expect(table.count == 1)
        let removals = try #require(table["removals"])
        #expect(removals.count == 4)
        #expect(removals["SourceTestConditional"] == ["sourceTestIncluded"])
        #expect(removals["SourceTestIncluded"] == ["sourceTestIncluded"])
        #expect(removals["SourceTestPrimary"] == ["sourceTestPrimary"])
        #expect(removals["SourceTestShared"] == ["sourceTestIncluded", "sourceTestPrimary"])
    }

    /// Test the install path from manifests to InstallInfo.plist: an item
    /// named by two manifests lists both, an item that is only there because
    /// another item requires it has no source_manifests, and the plist that
    /// is written never has source_manifests as a top-level key. The items
    /// are nopkg items that aren't installed, so nothing is downloaded.
    @Test func managedInstallsGetSourceManifestsInWrittenInstallInfo() async throws {
        let catalogName = "source-manifest-test-catalog"
        let missingPath = "/private/tmp/source-manifest-test-\(UUID().uuidString)"
        let catalogItems: [PlistDict] = [
            [
                "name": "SourceTestApp",
                "version": "1.0",
                "installer_type": "nopkg",
                "requires": ["SourceTestHelper"],
                "installs": [["type": "file", "path": missingPath + "/app"]],
            ],
            [
                "name": "SourceTestHelper",
                "version": "1.0",
                "installer_type": "nopkg",
                "installs": [["type": "file", "path": missingPath + "/helper"]],
            ],
        ]
        Catalogs.shared.set(catalogName, to: makeCatalogDB(catalogItems))
        defer { Catalogs.shared.set(catalogName, to: nil) }

        let paths = try cacheTestManifests([
            "sourceTestInstallIncluded": [
                "managed_installs": ["SourceTestApp-1.0"],
            ],
        ])
        defer { uncacheTestManifests(Array(paths.keys)) }
        SourceManifests.shared.reset()
        defer { SourceManifests.shared.reset() }

        let primary: PlistDict = [
            "included_manifests": ["sourceTestInstallIncluded"],
            "managed_installs": ["SourceTestApp"],
        ]
        var installInfo: PlistDict = [
            "managed_installs": [PlistDict](),
            "removals": [PlistDict](),
            "processed_installs": [String](),
            "processed_uninstalls": [String](),
        ]
        let originalKeys = Set(installInfo.keys)
        try await processManifest(
            primary,
            forKey: "managed_installs",
            installInfo: &installInfo,
            parentCatalogs: [catalogName],
            manifestName: "sourceTestInstallPrimary"
        )
        #expect(Set(installInfo.keys) == originalKeys)
        addSourceManifests(from: SourceManifests.shared.table, to: &installInfo)
        #expect(Set(installInfo.keys) == originalKeys)

        // write and read back, as the update check and the installer do
        let testDirectoryPath = try #require(
            TempDir.shared.path, "Can't get temp directory path"
        )
        let installInfoPath = testDirectoryPath + "/InstallInfo-\(UUID().uuidString).plist"
        try writePlist(installInfo, toFile: installInfoPath)
        let written = try #require(try readPlist(fromFile: installInfoPath) as? PlistDict)
        #expect(Set(written.keys) == originalKeys)
        #expect(written["source_manifests"] == nil)

        let managedInstalls = written["managed_installs"] as? [PlistDict] ?? []
        // the required item is processed, and so listed, first
        #expect(managedInstalls.map { $0["name"] as? String } == ["SourceTestHelper", "SourceTestApp"])
        #expect(managedInstalls.first?["source_manifests"] == nil)
        #expect(managedInstalls.last?["source_manifests"] as? [String] == ["sourceTestInstallIncluded", "sourceTestInstallPrimary"])
        #expect(managedInstalls.last?["requires"] as? [String] == ["SourceTestHelper"])
        #expect(managedInstalls.last?["installer_item"] as? String == "packageless_install")
        #expect(written["processed_installs"] as? [String] == ["SourceTestHelper", "SourceTestApp"])
    }
}
