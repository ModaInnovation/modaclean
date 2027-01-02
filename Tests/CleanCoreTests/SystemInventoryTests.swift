@testable import CleanCore
import Foundation
import XCTest

final class SystemInventoryTests: Fixture {
    private func createSparseFile(_ relativePath: String, bytes: Int) throws -> URL {
        let target = url(relativePath)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x2A, count: bytes).write(to: target)
        return target
    }

    func testParseDockerSystemDFJson() {
        let jsonOutput = """
        {"Active":"3","Reclaimable":"4.5GB (50%)","Size":"9GB","TotalCount":"7","Type":"Images"}
        {"Active":"1","Reclaimable":"250MB (25%)","Size":"1GB","TotalCount":"4","Type":"Containers"}
        {"Active":"2","Reclaimable":"1.2GB (40%)","Size":"3GB","TotalCount":"5","Type":"Local Volumes"}
        {"Active":"0","Reclaimable":"12.4GB","Size":"12.4GB","TotalCount":"28","Type":"Build Cache"}
        """
        let entries = DockerInventory.parseSystemDF(jsonOutput)
        XCTAssertEqual(entries.map(\.category), [.images, .containers, .volumes, .buildCache])
        XCTAssertEqual(entries[0].totalCount, 7)
        XCTAssertEqual(entries[0].activeCount, 3)
        XCTAssertEqual(entries[0].sizeBytes, 9_000_000_000)
        XCTAssertEqual(entries[0].reclaimableBytes, 4_500_000_000)
        XCTAssertEqual(entries[0].reclaimablePercent, 50)
        XCTAssertEqual(entries[3].reclaimableBytes, 12_400_000_000)
        XCTAssertNil(entries[3].reclaimablePercent)
    }

    func testParseDockerSystemDFTabularFallback() {
        let table = """
        TYPE            TOTAL     ACTIVE    SIZE      RECLAIMABLE
        Images          5         2         14.2GB    8.4GB (59%)
        Containers      3         1         512MB     256MB (50%)
        Local Volumes   4         2         2.5GiB    1.0GiB (40%)
        Build Cache     12        0         6.1GB     6.1GB
        """
        let entries = DockerInventory.parseSystemDF(table)
        XCTAssertEqual(entries.map(\.category), [.images, .containers, .volumes, .buildCache])
        XCTAssertEqual(entries[0].sizeBytes, 14_200_000_000)
        XCTAssertEqual(entries[0].reclaimableBytes, 8_400_000_000)
        XCTAssertEqual(entries[0].reclaimablePercent, 59)
        XCTAssertEqual(entries[2].sizeBytes, Int64((2.5 * 1_073_741_824).rounded()))
        XCTAssertEqual(entries[2].reclaimableBytes, 1_073_741_824)
        XCTAssertEqual(entries[3].totalCount, 12)
    }

    func testParseDockerSizeUnitsAndEdgeCases() {
        XCTAssertEqual(DockerInventory.parseSize("0B")?.bytes, 0)
        XCTAssertEqual(DockerInventory.parseSize("0B (0%)")?.bytes, 0)
        XCTAssertEqual(DockerInventory.parseSize("0B (0%)")?.percent, 0)
        XCTAssertEqual(DockerInventory.parseSize("1.5 KB")?.bytes, 1_500)
        XCTAssertEqual(DockerInventory.parseSize("2 KiB")?.bytes, 2_048)
        XCTAssertEqual(DockerInventory.parseSize("3.5MiB (100%)")?.bytes, Int64((3.5 * 1_048_576).rounded()))
        XCTAssertEqual(DockerInventory.parseSize("3.5MiB (100%)")?.percent, 100)
        XCTAssertEqual(DockerInventory.parseSize("1.2TB")?.bytes, 1_200_000_000_000)
        XCTAssertNil(DockerInventory.parseSize(""))
        XCTAssertNil(DockerInventory.parseSize("-5GB"))
        XCTAssertNil(DockerInventory.parseSize("abc"))
    }

    func testDockerEmptyOutput() {
        let scanner = SystemInventoryScanner(
            home: home.path,
            fullDiskAccess: true,
            dockerBinaryLookup: { "/fake/bin/docker" },
            commandRunner: { _, _, _ in CommandOutput(exitCode: 0, stdout: "   \n\n") }
        )
        let docker = scanner.inspectDocker()
        XCTAssertEqual(docker.status, .available)
        XCTAssertTrue(docker.entries.isEmpty)
        XCTAssertEqual(docker.totalSizeBytes, 0)
        XCTAssertEqual(docker.totalReclaimableBytes, 0)
    }

    func testDockerDaemonStoppedStillShowsVMDisks() throws {
        _ = try createSparseFile("home/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", bytes: 65_536)
        _ = try createSparseFile("home/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data/data.img", bytes: 32_768)
        _ = try createSparseFile("home/.colima/_lima/_disks/colima/diffdisk", bytes: 16_384)
        _ = try createSparseFile("home/.colima/_lima/_disks/work/datadisk", bytes: 8_192)
        _ = try createSparseFile("home/.colima/_lima/colima/diffdisk", bytes: 12_288)
        _ = try createSparseFile("home/.colima/_lima/dev/diffdisk", bytes: 4_096)

        let scanner = SystemInventoryScanner(
            home: home.path,
            fullDiskAccess: true,
            dockerBinaryLookup: { "/fake/bin/docker" },
            commandRunner: { _, _, _ in
                CommandOutput(exitCode: 1, stdout: "", stderr: "Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?")
            }
        )
        let docker = scanner.inspectDocker()
        XCTAssertEqual(docker.status, .daemonStopped)
        XCTAssertTrue(docker.entries.isEmpty)
        XCTAssertFalse(docker.vmDisksNeedFullDiskAccess)
        XCTAssertEqual(docker.vmDisks.count, 6)
        XCTAssertEqual(Set(docker.vmDisks.map(\.label)), ["Docker Desktop", "OrbStack", "Colima", "Colima (work)", "Colima (dev)"])
        XCTAssertTrue(docker.vmDisks.contains { $0.path.hasSuffix("/.colima/_lima/colima/diffdisk") && $0.runtime == .colima })
        XCTAssertTrue(docker.vmDisks.contains { $0.path.hasSuffix("/.colima/_lima/dev/diffdisk") && $0.runtime == .colima })
        XCTAssertGreaterThan(docker.totalVMDiskBytes, 0)
    }

    func testDockerNotInstalledDistinguishedFromDaemonStopped() throws {
        _ = try createSparseFile("home/.colima/_lima/_disks/default/diffdisk", bytes: 16_384)
        let scanner = SystemInventoryScanner(
            home: home.path,
            fullDiskAccess: true,
            dockerBinaryLookup: { nil },
            commandRunner: { _, _, _ in
                XCTFail("Runner must not be invoked when docker binary is missing")
                return CommandOutput(notFound: true)
            }
        )
        let docker = scanner.inspectDocker()
        XCTAssertEqual(docker.status, .notInstalled)
        XCTAssertEqual(docker.vmDisks.map(\.label), ["Colima"])
    }

    func testDockerCommandTimeoutReturnsTimedOutWithVMDisks() throws {
        _ = try createSparseFile("home/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", bytes: 32_768)
        let scanner = SystemInventoryScanner(
            home: home.path,
            timeout: 0.2,
            fullDiskAccess: true,
            dockerBinaryLookup: { "/fake/bin/docker" },
            commandRunner: { _, _, _ in CommandOutput(exitCode: -1, timedOut: true) }
        )
        let docker = scanner.inspectDocker()
        XCTAssertEqual(docker.status, .timedOut)
        XCTAssertEqual(docker.vmDisks.count, 1)
    }

    func testProcessCommandRunnerEnforcesShortTimeoutWithoutHanging() {
        let start = Date()
        let out = ProcessCommandRunner.run(executable: "/bin/sleep", arguments: ["5"], timeout: 0.15)
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertTrue(out.timedOut)
        XCTAssertLessThan(elapsed, 1.5)

        let missing = ProcessCommandRunner.run(executable: "/nonexistent/modaclean-missing-tool", arguments: [], timeout: 0.5)
        XCTAssertTrue(missing.notFound)
    }

    func testDockerVMDisksRespectFullDiskAccessGuard() throws {
        _ = try createSparseFile("home/Library/Containers/com.docker.docker/Data/vms/0/data/Docker.raw", bytes: 32_768)
        _ = try createSparseFile("home/Library/Group Containers/HUAQ24HBR6.dev.orbstack/data/data.img", bytes: 16_384)
        _ = try createSparseFile("home/.colima/_lima/_disks/colima/diffdisk", bytes: 8_192)

        let scanner = SystemInventoryScanner(
            home: home.path,
            fullDiskAccess: false,
            dockerBinaryLookup: { nil }
        )
        let docker = scanner.inspectDocker()
        XCTAssertTrue(docker.vmDisksNeedFullDiskAccess)
        XCTAssertEqual(docker.vmDisks.map(\.runtime), [.colima], "Must not touch Containers/Group Containers without FDA")
    }

    func testParseAPFSLocalSnapshotsNormalAndMixedTypes() {
        let tz = TimeZone(secondsFromGMT: 0)!
        let raw = """
        Snapshots for disk /:
        com.apple.TimeMachine.2026-12-28-091500.local
        com.apple.TimeMachine.2026-12-30-142530
        com.apple.os.update-MSUPrepareUpdate
        """
        let snapshots = APFSSnapshotsInventory.parseLocalSnapshots(raw, timeZone: tz)
        XCTAssertEqual(snapshots.count, 3)
        XCTAssertEqual(snapshots[0].name, "com.apple.TimeMachine.2026-12-30-142530")
        XCTAssertEqual(snapshots[0].dateToken, "2026-12-30-142530")
        XCTAssertTrue(snapshots[0].isTimeMachine)
        XCTAssertNotNil(snapshots[0].date)

        XCTAssertEqual(snapshots[1].name, "com.apple.TimeMachine.2026-12-28-091500.local")
        XCTAssertEqual(snapshots[1].dateToken, "2026-12-28-091500")
        XCTAssertTrue(snapshots[1].isTimeMachine)

        XCTAssertEqual(snapshots[2].name, "com.apple.os.update-MSUPrepareUpdate")
        XCTAssertNil(snapshots[2].dateToken)
        XCTAssertFalse(snapshots[2].isTimeMachine)

        let inv = APFSSnapshotsInventory(status: .available, snapshots: snapshots)
        XCTAssertEqual(inv.oldestDateToken, "2026-12-28-091500")
        XCTAssertEqual(inv.count, 3)
    }

    func testAPFSLocalSnapshotsEmptyOutput() {
        let scanner = SystemInventoryScanner(
            home: home.path,
            tmutilPath: "/fake/tmutil",
            commandRunner: { _, _, _ in CommandOutput(exitCode: 0, stdout: "Snapshots for disk /:\n\n") }
        )
        let apfs = scanner.inspectAPFSSnapshots()
        XCTAssertEqual(apfs.status, .available)
        XCTAssertTrue(apfs.snapshots.isEmpty)
        XCTAssertEqual(apfs.count, 0)
        XCTAssertNil(apfs.oldestDateToken)
    }

    func testAPFSLocalSnapshotsToolMissingAndTimeout() {
        let missing = SystemInventoryScanner(
            home: home.path,
            tmutilPath: "/fake/tmutil",
            commandRunner: { _, _, _ in CommandOutput(exitCode: -1, notFound: true) }
        ).inspectAPFSSnapshots()
        XCTAssertEqual(missing.status, .unavailable("notFound"))

        let timedOut = SystemInventoryScanner(
            home: home.path,
            tmutilPath: "/fake/tmutil",
            commandRunner: { _, _, _ in CommandOutput(exitCode: -1, timedOut: true) }
        ).inspectAPFSSnapshots()
        XCTAssertEqual(timedOut.status, .timedOut)
    }

    func testAnonymousVolumeRegexBoundaries() {
        let valid64 = String(repeating: "a", count: 32) + "0123456789abcdef0123456789abcdef"
        XCTAssertEqual(valid64.count, 64)
        XCTAssertTrue(DockerVolumeBreakdown.isAnonymousVolumeName(valid64))

        let allZeros = String(repeating: "0", count: 64)
        XCTAssertTrue(DockerVolumeBreakdown.isAnonymousVolumeName(allZeros))

        // Length boundaries
        XCTAssertFalse(DockerVolumeBreakdown.isAnonymousVolumeName(String(valid64.dropLast()))) // 63 chars
        XCTAssertFalse(DockerVolumeBreakdown.isAnonymousVolumeName(valid64 + "0")) // 65 chars

        // Uppercase hex rejected
        XCTAssertFalse(DockerVolumeBreakdown.isAnonymousVolumeName(valid64.uppercased()))
        XCTAssertFalse(DockerVolumeBreakdown.isAnonymousVolumeName(String(repeating: "a", count: 63) + "F"))

        // Non-hex, trailing newline, whitespace, named volumes
        XCTAssertFalse(DockerVolumeBreakdown.isAnonymousVolumeName(String(repeating: "a", count: 63) + "g"))
        XCTAssertFalse(DockerVolumeBreakdown.isAnonymousVolumeName(valid64 + "\n"))
        XCTAssertFalse(DockerVolumeBreakdown.isAnonymousVolumeName(" " + valid64))
        XCTAssertFalse(DockerVolumeBreakdown.isAnonymousVolumeName("demo_postgres_data"))
        XCTAssertFalse(DockerVolumeBreakdown.isAnonymousVolumeName("api_redis_data"))
        XCTAssertFalse(DockerVolumeBreakdown.isAnonymousVolumeName("vol-deadbeef" + String(repeating: "0", count: 52)))

        let breakdown = DockerVolumeBreakdown.classify(danglingVolumeNames: [
            valid64,
            String(valid64.dropLast()),
            valid64 + "0",
            valid64.uppercased(),
            "demo_postgres_data",
            "api_redis_data",
            "vol-deadbeef" + String(repeating: "0", count: 52),
            valid64, // duplicate ignored
        ])
        XCTAssertEqual(breakdown.anonymous.map(\.name), [valid64])
        XCTAssertEqual(breakdown.anonymousCount, 1)
        XCTAssertEqual(breakdown.namedProtectedCount, 6)
        XCTAssertTrue(breakdown.namedProtected.contains { $0.name == "demo_postgres_data" })
        XCTAssertTrue(breakdown.namedProtected.contains { $0.name == "api_redis_data" })
    }

    func testSafeAnonymousVolumeCleanupCommandAndZeroCountHandling() {
        let empty = DockerVolumeBreakdown.classify(danglingVolumeNames: [])
        XCTAssertEqual(empty.anonymousCount, 0)
        XCTAssertNil(empty.safeAnonymousCleanupCommand)
        XCTAssertEqual(empty.anonymousKnownSizeBytes, 0)

        let namedOnly = DockerVolumeBreakdown.classify(
            danglingVolumeNames: ["demo_postgres_data", "api_redis_data"],
            sizesByName: ["demo_postgres_data": 420_000_000, "api_redis_data": 90_000_000]
        )
        XCTAssertEqual(namedOnly.anonymousCount, 0)
        XCTAssertEqual(namedOnly.namedProtectedCount, 2)
        XCTAssertEqual(namedOnly.namedProtectedKnownSizeBytes, 510_000_000)
        XCTAssertNil(namedOnly.safeAnonymousCleanupCommand, "Must not offer deletion command when 0 anonymous volumes exist")

        let anon = String(repeating: "f", count: 64)
        let mixed = DockerVolumeBreakdown.classify(
            danglingVolumeNames: [anon, "demo_postgres_data"],
            sizesByName: [anon: 120_000_000, "demo_postgres_data": 420_000_000]
        )
        XCTAssertEqual(mixed.anonymousCount, 1)
        XCTAssertEqual(mixed.namedProtectedCount, 1)
        let expected = #"docker volume ls -qf dangling=true | grep -E '^[0-9a-f]{64}$' | while IFS= read -r v; do docker volume rm "$v"; done"#
        XCTAssertEqual(mixed.safeAnonymousCleanupCommand, expected)
        XCTAssertFalse(expected.contains("docker volume prune"))
        XCTAssertFalse(expected.contains("xargs -r"))
    }

    func testParseDanglingVolumeNamesFormatsAndIgnoresUnrelatedJSON() {
        let anon = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        XCTAssertEqual(
            DockerVolumeBreakdown.parseDanglingVolumeNames("\(anon)\ndemo_postgres_data\n"),
            [anon, "demo_postgres_data"]
        )
        let tabular = """
        DRIVER    VOLUME NAME
        local     \(anon)
        local     api_redis_data
        """
        XCTAssertEqual(
            DockerVolumeBreakdown.parseDanglingVolumeNames(tabular),
            [anon, "api_redis_data"]
        )
        let jsonLines = """
        {"Name":"\(anon)"}
        {"Type":"Images","TotalCount":"2","Active":"1","Size":"1GB","Reclaimable":"500MB (50%)"}
        {"Name":"demo_postgres_data"}
        """
        XCTAssertEqual(
            DockerVolumeBreakdown.parseDanglingVolumeNames(jsonLines),
            [anon, "demo_postgres_data"]
        )
    }

    func testDockerVerboseDFImageAndVolumeBreakdownParsing() {
        let anonA = String(repeating: "a", count: 64)
        let anonB = String(repeating: "b", count: 64)
        let verbose = """
        Images space usage:

        REPOSITORY      TAG           IMAGE ID       CREATED        SIZE      SHARED SIZE   UNIQUE SIZE   CONTAINERS
        postgres        16-alpine     111111111111   2 weeks ago    240MB     40MB          200MB         1
        <none>          <none>        222222222222   4 days ago     180MB     20MB          160MB         0
        redis           7-alpine      333333333333   3 weeks ago    60MB      10MB          50MB          0
        node            22-bookworm   444444444444   5 weeks ago    1.1GB     100MB         1.0GB         0
        nginx           1.27          555555555555   1 week ago     190MB     30MB          160MB         2

        Containers space usage:

        CONTAINER ID    IMAGE              COMMAND      LOCAL VOLUMES   SIZE      CREATED       STATUS     NAMES
        aaaa1111bbbb    postgres:16-alpine "postgres"   1               2MB       2 weeks ago   Up 2 days  demo-db

        Local Volumes space usage:

        VOLUME NAME                                                        LINKS     SIZE
        demo_postgres_data                                                 0         480MB
        \(anonA)   0         310MB
        \(anonB)   1         120MB
        api_redis_data                                                     0         95MB

        Build cache usage: 0B
        """

        let parsed = DockerInventory.parseVerboseDF(verbose)
        XCTAssertTrue(parsed.hasImagesSection)
        XCTAssertTrue(parsed.hasVolumesSection)
        XCTAssertEqual(parsed.images.count, 5)
        XCTAssertEqual(parsed.volumeSizesByName[anonA], 310_000_000)
        XCTAssertEqual(parsed.volumeSizesByName["demo_postgres_data"], 480_000_000)
        XCTAssertEqual(Set(parsed.unlinkedVolumeNames), [anonA, "demo_postgres_data", "api_redis_data"])

        let images = DockerImageBreakdown.from(entries: parsed.images)
        XCTAssertEqual(images.activeCount, 2)
        XCTAssertEqual(images.activeSizeBytes, 430_000_000)
        XCTAssertEqual(images.danglingCount, 1)
        XCTAssertEqual(images.danglingSizeBytes, 180_000_000)
        XCTAssertEqual(images.danglingUniqueSizeBytes, 160_000_000)
        XCTAssertEqual(images.unusedTaggedCount, 2)
        XCTAssertEqual(images.unusedTaggedSizeBytes, 1_160_000_000)
        XCTAssertEqual(images.unusedTaggedUniqueSizeBytes, 1_050_000_000)
        XCTAssertEqual(images.unusedTaggedSamples, ["node:22-bookworm", "redis:7-alpine"])

        let scanner = SystemInventoryScanner(
            home: home.path,
            fullDiskAccess: true,
            dockerBinaryLookup: { "/fake/docker" },
            commandRunner: { _, args, _ in
                if args == ["system", "df", "--format", "{{json .}}"] {
                    return CommandOutput(exitCode: 0, stdout: "{\"Active\":\"2\",\"Reclaimable\":\"1.34GB (80%)\",\"Size\":\"1.77GB\",\"TotalCount\":\"5\",\"Type\":\"Images\"}\n")
                }
                if args == ["volume", "ls", "--filter", "dangling=true", "--format", "{{.Name}}"] {
                    return CommandOutput(exitCode: 0, stdout: "\(anonA)\ndemo_postgres_data\napi_redis_data\n")
                }
                if args == ["system", "df", "-v"] {
                    return CommandOutput(exitCode: 0, stdout: verbose)
                }
                return CommandOutput(exitCode: 1, stderr: "unexpected args")
            }
        )
        let docker = scanner.inspectDocker()
        XCTAssertEqual(docker.status, .available)
        XCTAssertEqual(docker.volumeBreakdown?.anonymousCount, 1)
        XCTAssertEqual(docker.volumeBreakdown?.anonymousKnownSizeBytes, 310_000_000)
        XCTAssertEqual(docker.volumeBreakdown?.namedProtectedCount, 2)
        XCTAssertEqual(docker.volumeBreakdown?.namedProtectedKnownSizeBytes, 575_000_000)
        XCTAssertEqual(docker.imageBreakdown?.unusedTaggedCount, 2)

        // Partial timeout: df -v times out, volume ls succeeds -> volumes still classified with nil size.
        let partialScanner = SystemInventoryScanner(
            home: home.path,
            fullDiskAccess: true,
            dockerBinaryLookup: { "/fake/docker" },
            commandRunner: { _, args, _ in
                if args == ["system", "df", "--format", "{{json .}}"] {
                    return CommandOutput(exitCode: 0, stdout: "{\"Active\":\"1\",\"Reclaimable\":\"0B (0%)\",\"Size\":\"100MB\",\"TotalCount\":\"1\",\"Type\":\"Images\"}\n")
                }
                if args == ["volume", "ls", "--filter", "dangling=true", "--format", "{{.Name}}"] {
                    return CommandOutput(exitCode: 0, stdout: "\(anonA)\ndemo_postgres_data\n")
                }
                return CommandOutput(exitCode: -1, timedOut: true)
            }
        )
        let partial = partialScanner.inspectDocker()
        XCTAssertEqual(partial.status, .available)
        XCTAssertNil(partial.imageBreakdown)
        XCTAssertEqual(partial.volumeBreakdown?.anonymousCount, 1)
        XCTAssertNil(partial.volumeBreakdown?.anonymous.first?.sizeBytes)
        XCTAssertNil(partial.volumeBreakdown?.anonymousKnownSizeBytes)
        XCTAssertEqual(partial.volumeBreakdown?.namedProtectedCount, 1)

        // Fallback: volume ls fails, df -v succeeds -> unlinked volumes classified from df -v.
        let fallbackScanner = SystemInventoryScanner(
            home: home.path,
            fullDiskAccess: true,
            dockerBinaryLookup: { "/fake/docker" },
            commandRunner: { _, args, _ in
                if args == ["system", "df", "--format", "{{json .}}"] {
                    return CommandOutput(exitCode: 0, stdout: "{\"Active\":\"2\",\"Reclaimable\":\"1.34GB (80%)\",\"Size\":\"1.77GB\",\"TotalCount\":\"5\",\"Type\":\"Images\"}\n")
                }
                if args == ["volume", "ls", "--filter", "dangling=true", "--format", "{{.Name}}"] {
                    return CommandOutput(exitCode: 1, stderr: "error")
                }
                return CommandOutput(exitCode: 0, stdout: verbose)
            }
        )
        let fallback = fallbackScanner.inspectDocker()
        XCTAssertEqual(fallback.volumeBreakdown?.anonymousCount, 1)
        XCTAssertEqual(fallback.volumeBreakdown?.namedProtectedCount, 2)
    }

    func testDockerInventoryBackwardCompatibleDecoding() throws {
        let legacyJSON = """
        {
          "status": { "available": {} },
          "entries": [],
          "vmDisks": [],
          "vmDisksNeedFullDiskAccess": false
        }
        """
        let decoded = try JSONDecoder().decode(DockerInventory.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.status, .available)
        XCTAssertNil(decoded.volumeBreakdown)
        XCTAssertNil(decoded.imageBreakdown)
    }
}
