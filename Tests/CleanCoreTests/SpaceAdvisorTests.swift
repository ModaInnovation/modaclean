@testable import CleanCore
import Darwin
import Foundation
import XCTest

final class SpaceAdvisorTests: Fixture {
    private func writeAllocatedFile(_ relativePath: String, bytes: Int, modified: Date? = nil) throws -> URL {
        let target = url(relativePath)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(repeating: 0x5A, count: bytes).write(to: target)
        if let modified {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: target.path)
        }
        return target
    }

    private func writeSparseFile(_ relativePath: String, logicalBytes: Int64) throws -> URL {
        let target = url(relativePath)
        try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(target.path, O_CREAT | O_RDWR | O_TRUNC, 0o644)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        XCTAssertEqual(ftruncate(fd, logicalBytes), 0)
        return target
    }

    // MARK: - iCloud Drive Local Downloads

    func testICloudDriveSetsAndRestoresThreadIOPolicyAndMeasuresLocalPhysicalOnly() throws {
        _ = try writeAllocatedFile("home/Library/Mobile Documents/com~apple~CloudDocs/Design Assets/hero.bin", bytes: 128_000)
        _ = try writeAllocatedFile("home/Library/Mobile Documents/com~apple~CloudDocs/Notes/readme.txt", bytes: 32_768)
        _ = try writeSparseFile("home/Library/Mobile Documents/com~apple~CloudDocs/Sparse Folder/sparse.bin", logicalBytes: 20 * 1_024 * 1_024)
        let datalessFile = try writeAllocatedFile("home/Library/Mobile Documents/com~apple~CloudDocs/Cloud Only/remote.mov", bytes: 256_000)
        let datalessDir = url("home/Library/Mobile Documents/com~apple~CloudDocs/Dataless Dir")
        _ = try writeAllocatedFile("home/Library/Mobile Documents/com~apple~CloudDocs/Dataless Dir/nested.bin", bytes: 512_000)

        let previousPolicy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)
        final class PolicyBox: @unchecked Sendable {
            private let lock = NSLock()
            private var value: Int32?
            func set(_ v: Int32) { lock.withLock { value = v } }
            func get() -> Int32? { lock.withLock { value } }
        }
        let observedPolicy = PolicyBox()

        let scanner = SpaceAdvisorScanner(
            home: home.path,
            fullDiskAccess: true,
            datalessPredicate: { path in
                path == datalessFile.path || path == datalessDir.path
            },
            onICloudScanPolicyChecked: { policy in
                observedPolicy.set(policy)
            }
        )

        let advisory = scanner.inspectICloudDrive()
        let restoredPolicy = getiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_THREAD)

        XCTAssertEqual(observedPolicy.get(), Int32(IOPOL_MATERIALIZE_DATALESS_FILES_OFF))
        XCTAssertEqual(restoredPolicy, previousPolicy)
        XCTAssertEqual(advisory.status, .available)
        XCTAssertEqual(advisory.topDirectories.map(\.name), ["Design Assets", "Notes"])
        XCTAssertGreaterThanOrEqual(advisory.topDirectories[0].localBytes, 128_000)
        XCTAssertGreaterThan(advisory.topDirectories[0].localBytes, advisory.topDirectories[1].localBytes)
        XCTAssertEqual(advisory.skippedDatalessCount, 2)
        XCTAssertFalse(advisory.topDirectories.contains { $0.name == "Sparse Folder" }, "Sparse 0-block file must report 0 physical bytes")
        XCTAssertFalse(advisory.topDirectories.contains { $0.name == "Dataless Dir" })
        XCTAssertFalse(advisory.topDirectories.contains { $0.name == "Cloud Only" })
        XCTAssertTrue(DirectoryReader.isDatalessFlags(UInt32(SF_DATALESS)))
        XCTAssertFalse(DirectoryReader.isDatalessFlags(0))
    }

    func testICloudDrivePermissionDeniedAndNotConfigured() throws {
        let missing = SpaceAdvisorScanner(home: home.path, fullDiskAccess: true).inspectICloudDrive()
        XCTAssertEqual(missing.status, .notConfigured)

        let cloudDocs = url("home/Library/Mobile Documents/com~apple~CloudDocs")
        _ = try writeAllocatedFile("home/Library/Mobile Documents/com~apple~CloudDocs/Design Assets/a.bin", bytes: 4_096)

        let noFDA = SpaceAdvisorScanner(home: home.path, fullDiskAccess: false).inspectICloudDrive()
        XCTAssertEqual(noFDA.status, .permissionRequired)
        XCTAssertEqual(noFDA.totalLocalBytes, 0)
        XCTAssertTrue(noFDA.topDirectories.isEmpty)

        // Simulate real EACCES/EPERM on CloudDocs directory (non-root only).
        if geteuid() != 0 {
            try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: cloudDocs.path)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: cloudDocs.path) }
            let denied = SpaceAdvisorScanner(home: home.path, fullDiskAccess: true).inspectICloudDrive()
            XCTAssertEqual(denied.status, .permissionRequired)
        }
    }

    // MARK: - Swap Bloat Restart Reminder

    func testSwapSysctlParsingAndThresholdBoundaries() {
        let sample = "vm.swapusage: total = 32768.00M  used = 31348.25M  free = 1419.75M  (encrypted)"
        let parsed = SpaceAdvisorScanner.parseSysctlSwapUsage(sample)
        XCTAssertEqual(parsed?.totalBytes, 34_359_738_368)
        XCTAssertEqual(parsed?.usedBytes, Int64((31_348.25 * 1_048_576).rounded()))
        XCTAssertEqual(parsed?.freeBytes, Int64((1_419.75 * 1_048_576).rounded()))
        XCTAssertEqual(parsed?.encrypted, true)
        XCTAssertNil(SpaceAdvisorScanner.parseSysctlSwapUsage("invalid"))

        let atLimit = SwapAdvisory(source: .sysctl, usedBytes: 15_000_000_000, allocatedBytes: 16_000_000_000)
        XCTAssertFalse(atLimit.needsRestartReminder)

        let healthy = SwapAdvisory(source: .sysctl, usedBytes: 8_200_000_000, allocatedBytes: 10_000_000_000)
        XCTAssertFalse(healthy.needsRestartReminder)

        let bloated = SwapAdvisory(source: .sysctl, usedBytes: 15_000_000_001, allocatedBytes: 24_000_000_000)
        XCTAssertTrue(bloated.needsRestartReminder)

        let unavailable = SwapAdvisory(source: .unavailable, usedBytes: 25_000_000_000)
        XCTAssertFalse(unavailable.needsRestartReminder)
    }

    func testSwapFallbackSumsOnlySwapfilesAndNeverUsesContainerTotalFree() throws {
        let fakeVM = url("vm")
        _ = try writeAllocatedFile("vm/swapfile0", bytes: 262_144)
        _ = try writeAllocatedFile("vm/swapfile1", bytes: 131_072)
        _ = try writeAllocatedFile("vm/other.dat", bytes: 524_288)

        let scanner = SpaceAdvisorScanner(
            home: home.path,
            vmDirectory: fakeVM.path,
            swapUsageReader: { nil }
        )
        let swap = scanner.inspectSwap()
        XCTAssertEqual(swap.source, .swapfiles)
        XCTAssertEqual(swap.swapfileCount, 2)
        XCTAssertGreaterThanOrEqual(swap.swapfileBytes, 393_216)
        XCTAssertLessThan(swap.swapfileBytes, 524_288 + 393_216, "Non-swapfile entries must be excluded")
        XCTAssertEqual(swap.effectiveBytes, swap.swapfileBytes)
        XCTAssertFalse(swap.needsRestartReminder, "Must not report APFS container disk usage as swap")
    }

    // MARK: - Tart Virtual Machines

    func testTartVMDiscoveryIdleDaysAndSharedBlockProtection() throws {
        let missing = SpaceAdvisorScanner(home: home.path).inspectTartVMs()
        XCTAssertEqual(missing.status, .notInstalled)
        XCTAssertTrue(missing.vms.isEmpty)

        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let staleDate = now.addingTimeInterval(-46 * 86_400)
        let recentDate = now.addingTimeInterval(-5 * 86_400)

        let oldVM = try writeAllocatedFile("home/.tart/vms/macos-test-vm/disk.img", bytes: 128_000, modified: staleDate)
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: oldVM.deletingLastPathComponent().path)
        let activeVM = try writeAllocatedFile("home/.tart/vms/ubuntu-ci-base/disk.img", bytes: 64_000, modified: recentDate)
        try FileManager.default.setAttributes([.modificationDate: recentDate], ofItemAtPath: activeVM.deletingLastPathComponent().path)

        let scanner = SpaceAdvisorScanner(
            home: home.path,
            now: { now },
            apfsImageInspector: { path in
                if path.contains("macos-test-vm") {
                    return APFSDiskImageStats(
                        logicalBytes: 40_000_000_000,
                        allocatedBytes: 24_000_000_000,
                        privateBytes: 6_000_000_000,
                        mayShareBlocks: true
                    )
                }
                return APFSDiskImageStats(
                    logicalBytes: 20_000_000_000,
                    allocatedBytes: 12_000_000_000,
                    privateBytes: 12_000_000_000,
                    mayShareBlocks: false
                )
            }
        )

        let tart = scanner.inspectTartVMs()
        XCTAssertEqual(tart.status, .available)
        XCTAssertEqual(tart.vms.map(\.name), ["macos-test-vm", "ubuntu-ci-base"])

        let cloned = tart.vms[0]
        XCTAssertEqual(cloned.allocatedBytes, 24_000_000_000)
        XCTAssertEqual(cloned.privateBytes, 6_000_000_000)
        XCTAssertEqual(cloned.sharedBytes, 18_000_000_000)
        XCTAssertTrue(cloned.sharesBlocks)
        XCTAssertEqual(cloned.idleDays, 46)
        XCTAssertTrue(cloned.isLongUnused)
        XCTAssertEqual(cloned.deleteCommand, "tart delete macos-test-vm")

        let standalone = tart.vms[1]
        XCTAssertFalse(standalone.sharesBlocks)
        XCTAssertEqual(standalone.idleDays, 5)
        XCTAssertFalse(standalone.isLongUnused)
        XCTAssertEqual(tart.longUnusedCount, 1)
        XCTAssertEqual(SpaceAdvisorScanner.shellQuoteIfNeeded("vm with 'quote'"), "'vm with '\\''quote'\\'''")
    }

    func testTartVMRealAPFSCloneReportsPrivateSizeWithoutOverstating() throws {
        let baseImg = try writeAllocatedFile("home/.tart/vms/base-image/disk.img", bytes: 2 * 1_048_576)
        let cloneDir = url("home/.tart/vms/cloned-vm")
        try FileManager.default.createDirectory(at: cloneDir, withIntermediateDirectories: true)
        let cloneImg = cloneDir.appendingPathComponent("disk.img")
        let cloneStatus = clonefile(baseImg.path, cloneImg.path, 0)
        guard cloneStatus == 0 else {
            throw XCTSkip("APFS clonefile unavailable on this volume (errno=\(errno))")
        }

        let stats = try XCTUnwrap(SpaceAdvisorScanner.inspectAPFSDiskImage(atPath: cloneImg.path))
        XCTAssertGreaterThan(stats.allocatedBytes, 0)
        if let priv = stats.privateBytes {
            XCTAssertLessThanOrEqual(priv, stats.allocatedBytes)
        }
        let tart = SpaceAdvisorScanner(home: home.path).inspectTartVMs()
        XCTAssertEqual(tart.status, .available)
        XCTAssertEqual(tart.vms.count, 2)
    }

    // MARK: - IM Media Cache Guidance & SafetyPolicy Non-Regression

    func testIMMediaSizingAndPermissionHandling() throws {
        _ = try writeAllocatedFile("home/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/media.bin", bytes: 120_000)
        _ = try writeAllocatedFile("home/Library/Application Support/LarkShell/media/cache.bin", bytes: 90_000)
        _ = try writeAllocatedFile("home/Library/Application Support/LarkInternational/media/cache.bin", bytes: 30_000)

        let noFDA = SpaceAdvisorScanner(home: home.path, fullDiskAccess: false).inspectIMMedia()
        let wechatNoFDA = try XCTUnwrap(noFDA.apps.first { $0.kind == .wechat })
        let larkNoFDA = try XCTUnwrap(noFDA.apps.first { $0.kind == .feishuLark })
        XCTAssertTrue(wechatNoFDA.permissionRequired)
        XCTAssertEqual(wechatNoFDA.totalBytes, 0)
        XCTAssertFalse(larkNoFDA.permissionRequired)
        XCTAssertTrue(larkNoFDA.present)
        XCTAssertGreaterThanOrEqual(larkNoFDA.totalBytes, 120_000)

        let withFDA = SpaceAdvisorScanner(home: home.path, fullDiskAccess: true).inspectIMMedia()
        let wechatFDA = try XCTUnwrap(withFDA.apps.first { $0.kind == .wechat })
        XCTAssertFalse(wechatFDA.permissionRequired)
        XCTAssertTrue(wechatFDA.present)
        XCTAssertGreaterThanOrEqual(wechatFDA.totalBytes, 120_000)

        XCTAssertEqual(SpaceAdvisorScanner.imMediaKind(forBundleID: "com.tencent.xinWeChat"), .wechat)
        XCTAssertEqual(SpaceAdvisorScanner.imMediaKind(forBundleID: "com.electron.lark"), .feishuLark)
        XCTAssertEqual(SpaceAdvisorScanner.imMediaKind(forBundleID: "com.larksuite.larkapp"), .feishuLark)
        XCTAssertNil(SpaceAdvisorScanner.imMediaKind(forBundleID: "com.acme.editor"))
    }

    func testSafetyPolicyAndCleanerAlwaysBlockSpaceAdvisorTargets() throws {
        let support = url("support")
        let icloud = try writeAllocatedFile("home/Library/Mobile Documents/com~apple~CloudDocs/Design Assets/file.bin", bytes: 4_096)
        let wechat = try writeAllocatedFile("home/Library/Containers/com.tencent.xinWeChat/Data/Documents/xwechat_files/file.bin", bytes: 4_096)
        let lark = try writeAllocatedFile("home/Library/Application Support/LarkShell/storage/file.bin", bytes: 4_096)
        let tart = try writeAllocatedFile("home/.tart/vms/macos-test-vm/disk.img", bytes: 4_096)

        for path in [icloud.path, wechat.path, lark.path, "/System/Volumes/VM/swapfile0"] {
            XCTAssertTrue(SafetyPolicy.isDeniedPath(path, home: home.path, support: support.path), path)
        }

        let cleaner = Cleaner(options: options, support: support)
        let forgedItems = [
            Item(id: 0, path: icloud.path, kind: .folderItem, label: "file.bin", freed: 4_096, size: 4_096, inode: Identity(icloud.path)?.inode ?? 0, verdict: .safe),
            Item(id: 1, path: wechat.path, kind: .appCache, label: "file.bin", freed: 4_096, size: 4_096, inode: Identity(wechat.path)?.inode ?? 0, verdict: .safe),
            Item(id: 2, path: lark.path, kind: .updaterResidual, label: "file.bin", freed: 4_096, size: 4_096, inode: Identity(lark.path)?.inode ?? 0, verdict: .safe),
            Item(id: 3, path: tart.path, kind: .folderItem, label: "disk.img", freed: 4_096, size: 4_096, inode: Identity(tart.path)?.inode ?? 0, verdict: .safe),
            Item(id: 4, path: "/System/Volumes/VM/swapfile0", kind: .largeFile, label: "swapfile0", freed: 4_096, size: 4_096, inode: Identity("/System/Volumes/VM/swapfile0")?.inode ?? 0, verdict: .safe),
        ]
        let outcomes = cleaner.clean(forgedItems)
        for (item, outcome) in zip(forgedItems, outcomes) {
            if item.path == "/System/Volumes/VM/swapfile0", item.inode == 0 {
                XCTAssertEqual(outcome, .skipped(.missing), item.path)
            } else {
                XCTAssertEqual(outcome, .skipped(.notAllowed), item.path)
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: icloud.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: wechat.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: lark.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: tart.path))
    }

    func testLegacySystemInventoryJSONWithoutAdvisorDecodesCleanly() throws {
        let json = """
        {
          "docker": {
            "status": { "notInstalled": {} },
            "entries": [],
            "vmDisks": [],
            "vmDisksNeedFullDiskAccess": false
          },
          "apfs": {
            "status": { "available": {} },
            "snapshots": []
          },
          "scannedAt": 0
        }
        """
        let decoded = try JSONDecoder().decode(SystemInventory.self, from: Data(json.utf8))
        XCTAssertNil(decoded.advisor)
    }

    func testTartDeleteCommandAndHardLinkedCloneAccounting() {
        XCTAssertEqual(SpaceAdvisorScanner.tartDeleteCommand(for: "macos-test-vm"), "tart delete macos-test-vm")
        XCTAssertEqual(SpaceAdvisorScanner.tartDeleteCommand(for: "-flag-vm"), "tart delete -- -flag-vm")
        XCTAssertEqual(SpaceAdvisorScanner.tartDeleteCommand(for: "--weird vm"), "tart delete -- '--weird vm'")

        var linked: Set<UInt64> = []
        var clones: Set<UInt64> = []
        let first = SpaceAdvisorScanner.accountedBytes(
            allocated: 65_536,
            fileID: 10,
            links: 2,
            cloneID: 99,
            cloneRefs: 2,
            linked: &linked,
            clones: &clones
        )
        let secondHardLink = SpaceAdvisorScanner.accountedBytes(
            allocated: 65_536,
            fileID: 10,
            links: 2,
            cloneID: 99,
            cloneRefs: 2,
            linked: &linked,
            clones: &clones
        )
        let secondClone = SpaceAdvisorScanner.accountedBytes(
            allocated: 65_536,
            fileID: 11,
            links: 2,
            cloneID: 99,
            cloneRefs: 2,
            linked: &linked,
            clones: &clones
        )
        XCTAssertEqual(first, 65_536)
        XCTAssertEqual(secondHardLink, 0)
        XCTAssertEqual(secondClone, 0)
    }
}
