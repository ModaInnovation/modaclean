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
}
