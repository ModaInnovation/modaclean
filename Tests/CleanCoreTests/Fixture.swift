@testable import CleanCore
import Foundation
import XCTest

/// 在独立的假用户目录里搭真实的仓库来扫描，不碰本机数据。
class Fixture: XCTestCase {
    var root: URL!
    var home: URL { root.appendingPathComponent("home") }
    var temporary: URL { root.appendingPathComponent("tmp") }

    override func setUpWithError() throws {
        root = URL(fileURLWithPath: "/private/tmp/modaclean-tests-\(UUID().uuidString)")
        for folder in [home, temporary] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        // 远端放在假用户目录之外，避免被当成项目扫到。
        try git(root, "init", "-q", "--bare", "-b", "main", "origin.git")
        try git(root, "clone", "-q", "origin.git", "seed")
        try write("seed/a.txt", "one\n")
        try write("seed/.gitignore", ".env\nnode_modules/\n")
        try commit("seed", "first")
        try git(url("seed"), "push", "-q", "origin", "main")
    }

    override func tearDownWithError() throws { try FileManager.default.removeItem(at: root) }

    // MARK: - 工具

    func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    func scan(protected: Bool = false) throws -> ScanResult {
        var options = options
        options.includeProtected = protected
        return try XCTUnwrap(Scanner(options: options).run())
    }

    var options: ScanOptions {
        var options = ScanOptions()
        options.home = home.path
        options.temporaryRoots = [temporary.path]
        options.userTemporary = nil
        options.applicationFolders = [root.appendingPathComponent("apps").path]
        return options
    }

    func item(_ path: String) throws -> Item { try XCTUnwrap(scan().items.first { $0.path == url(path).path }, path) }
    func verdict(_ path: String) throws -> Verdict? { try item(path).verdict }

    func write(_ path: String, _ text: String) throws {
        let file = url(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: file)
        try age(file)
    }

    func clone(_ path: String, old: Bool = true) throws {
        try git(root, "clone", "-q", url("origin.git").path, url(path).path)
        if old { try age(url(path)) }
    }

    func commit(_ path: String, _ message: String) throws {
        try git(url(path), "add", "-A")
        try git(url(path), "commit", "-qm", message)
        try age(url(path))
    }

    /// 把临时目录里的时间改到一个月前，否则都会算作刚改过。
    func age(_ target: URL) throws {
        let old = Date(timeIntervalSinceNow: -30 * 86400)
        var folder = target
        while folder.path.count > root.path.count {
            try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: folder.path)
            folder.deleteLastPathComponent()
        }
        guard let files = FileManager.default.enumerator(at: target, includingPropertiesForKeys: nil) else { return }
        for case let file as URL in files {
            try? FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: file.path)
        }
    }

    func git(_ folder: URL, _ arguments: String...) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: try XCTUnwrap(GitInspector.shared).executable)
        process.arguments = ["-C", folder.path, "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "-c", "maintenance.auto=false", "-c", "gc.auto=0", "-c", "protocol.file.allow=always"] + arguments
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0, arguments.joined(separator: " "))
    }

    func fingerprint() throws -> [String] {
        try FileManager.default.subpathsOfDirectory(atPath: root.path).sorted().map {
            var info = stat()
            lstat(root.path + "/" + $0, &info)
            return "\($0) \(info.st_size) \(info.st_mtimespec.tv_sec).\(info.st_mtimespec.tv_nsec) \(info.st_ino) \(info.st_mode)"
        }
    }
}
