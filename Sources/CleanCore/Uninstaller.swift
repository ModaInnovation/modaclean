import Foundation

extension Cleaner {
    /// Apple’s apps belong to macOS, and modaClean can’t remove itself while it runs.
    static func isProtectedApp(_ bundleID: String) -> Bool {
        let id = bundleID.lowercased()
        return id.hasPrefix("com.apple.") || id == "com.modainnovation.modaclean"
    }

    /// Moves an app and the chosen parts of its Library data to the Trash, where everything can be put back.
    ///
    /// Everything is checked before anything moves. The app goes first, and if it can’t, its data stays put.
    @discardableResult
    public func uninstall(_ app: Item, related: [Item], onEvent: @escaping @Sendable (CleanEvent) -> Void = { _ in }) -> [CleanOutcome] {
        guard operationLock.try() else { return [.failed("busy")] }
        defer { operationLock.unlock() }
        stopped.store(false, ordering: .sequentiallyConsistent)
        let batch = UUID()
        func move(_ item: Item) -> CleanOutcome {
            do {
                let record = try discard(item, source: .apps, batch: batch)
                if !History(support).append(record) { onEvent(.historyFailed) }
                return .done(record)
            } catch let error as CleanFailure {
                return .failed(error.message)
            } catch {
                return .failed(error.localizedDescription)
            }
        }

        onEvent(.started(app))
        let installed = AppsScanner.installed(options)
        if let reason = check(app: app, installed: installed.map(\.app)) {
            let outcome = CleanOutcome.skipped(reason)
            onEvent(.finished(app, outcome))
            return [outcome]
        }
        // Decide who owns what while the app is still there to be matched.
        let matcher = AppsScanner.matcher(installed), target = installed.firstIndex { $0.app.path == app.path }
        let approved = related.map { ($0, approve($0, for: app, matcher: matcher, target: target)) }

        var outcomes = [isStopped || Task.isCancelled ? .failed("cancelled") : move(app)]
        onEvent(.finished(app, outcomes[0]))
        guard case .done = outcomes[0] else { return outcomes }
        for (item, fresh) in approved {
            onEvent(.started(item))
            // Stopping leaves the rest in place, and the summary says so.
            let outcome = isStopped ? .failed("cancelled") : fresh.map(move) ?? .skipped(Identity(item.path) == nil ? .missing : .notAllowed)
            onEvent(.finished(item, outcome))
            outcomes.append(outcome)
        }
        return outcomes
    }

    /// Moves user-confirmed Library leftovers for an app already dragged into `~/.Trash` to Trash.
    ///
    /// Re-verifies that the app bundle is still in Trash, not running, has no remaining installed copy,
    /// and that every selected residual is exclusively owned by this bundle before moving anything.
    @discardableResult
    public func removeTrashedAppResiduals(
        for trashedApp: TrashedAppResiduals,
        picked: [Item],
        onEvent: @escaping @Sendable (CleanEvent) -> Void = { _ in }
    ) -> [CleanOutcome] {
        guard !picked.isEmpty else { return [] }
        guard operationLock.try() else { return picked.map { _ in .failed("busy") } }
        defer { operationLock.unlock() }
        stopped.store(false, ordering: .sequentiallyConsistent)

        let trashRoot = home + "/.Trash"
        let canonicalApp = Scanner.canonicalFresh(trashedApp.appPath)
        guard canonicalApp == trashedApp.appPath,
              Self.verifyNoSymlinkAncestors(of: canonicalApp) == 0,
              (canonicalApp as NSString).deletingLastPathComponent == trashRoot,
              canonicalApp.lowercased().hasSuffix(".app"),
              let trashID = Identity(trashRoot),
              let appID = Identity(canonicalApp),
              !appID.isSymlink, appID.isDirectory, appID.device == trashID.device,
              trashedApp.inode != 0, appID.inode == trashedApp.inode,
              let bundle = AppsScanner.readBundle(canonicalApp, preferBundleDisplayName: true),
              bundle.app.bundleID == trashedApp.bundleID,
              !Self.isProtectedApp(bundle.app.bundleID) else {
            return picked.map { item in
                onEvent(.started(item))
                let reason: SkipReason = Identity(canonicalApp) == nil ? .missing : .changed
                let outcome = CleanOutcome.skipped(reason)
                onEvent(.finished(item, outcome))
                return outcome
            }
        }

        if Activity.current(runningAppsOverride: options.runningAppsOverride).isRunning(app: canonicalApp, bundleID: bundle.app.bundleID) {
            return picked.map { item in
                onEvent(.started(item))
                let outcome = CleanOutcome.skipped(.running)
                onEvent(.finished(item, outcome))
                return outcome
            }
        }

        let installed = AppsScanner.installed(options)
        if installed.contains(where: { $0.app.bundleID.lowercased() == bundle.app.bundleID.lowercased() }) {
            return picked.map { item in
                onEvent(.started(item))
                let outcome = CleanOutcome.skipped(.changed)
                onEvent(.finished(item, outcome))
                return outcome
            }
        }

        let matcher = AppsScanner.matcher([bundle] + installed)
        let batch = UUID()
        func move(_ item: Item) -> CleanOutcome {
            do {
                let record = try discard(item, source: .apps, batch: batch)
                if !History(support).append(record) { onEvent(.historyFailed) }
                return .done(record)
            } catch let error as CleanFailure {
                return .failed(error.message)
            } catch {
                return .failed(error.localizedDescription)
            }
        }

        var outcomes: [CleanOutcome] = []
        outcomes.reserveCapacity(picked.count)
        for item in picked {
            onEvent(.started(item))
            let fresh = approveExclusive(item, bundleID: bundle.app.bundleID, matcher: matcher, target: 0, strictTrashGuard: true)
            let outcome = isStopped || Task.isCancelled
                ? CleanOutcome.failed("cancelled")
                : fresh.map(move) ?? .skipped(Identity(item.path) == nil ? .missing : .notAllowed)
            onEvent(.finished(item, outcome))
            outcomes.append(outcome)
        }
        return outcomes
    }

    /// Nil when the app is still the one the user picked and nothing stands in the way.
    private func check(app: Item, installed: [InstalledApp]) -> SkipReason? {
        guard let identity = Identity(app.path) else { return .missing }
        guard app.kind == .app, let id = app.bundleID, !Self.isProtectedApp(id),
              identity.isDirectory, identity.owner == getuid(), Scanner.canonical(app.path) == app.path,
              !isOurs(app.path), !Self.hasMount(inside: app.path) else { return .notAllowed }
        guard app.inode != 0, identity.inode == app.inode,
              installed.contains(where: { $0.path == app.path && $0.bundleID == id }) else { return .changed }
        return Activity.current(runningAppsOverride: options.runningAppsOverride).isRunning(app: app.path, bundleID: id) ? .running : nil
    }

    /// Returns the item as it is on disk now, or nil unless this app is its only owner.
    ///
    /// Apps rewrite their settings when they quit, so contents may differ from the scan. Ownership is what counts here.
    private func approve(_ item: Item, for app: Item, matcher: AppMatcher, target: Int?) -> Item? {
        guard let bundleID = app.bundleID, let target else { return nil }
        return approveExclusive(item, bundleID: bundleID, matcher: matcher, target: target, strictTrashGuard: false)
    }

    private func approveExclusive(_ item: Item, bundleID: String, matcher: AppMatcher, target: Int, strictTrashGuard: Bool) -> Item? {
        guard item.kind == .appData, item.bundleID == bundleID,
              let entry = AppsScanner.entry(of: item.path, library: home + "/Library"),
              !strictTrashGuard || (!TrashResidualFinder.isProtectedLibraryEntry(entry.name) && !TrashResidualFinder.isSharedProfileEntry(entry.name)),
              matcher.owners(of: entry.name) == [target],
              let identity = Identity(item.path), !identity.isSymlink, identity.isDirectory || identity.isRegularFile,
              identity.owner == getuid(), identity.device == Identity(home)?.device,
              Scanner.canonicalFresh(item.path) == item.path, !isOurs(item.path), !Self.hasMount(inside: item.path) else { return nil }
        var fresh = item
        fresh.inode = identity.inode
        fresh.device = Int32(identity.device)
        return fresh
    }

    private func isOurs(_ path: String) -> Bool {
        [support.path, Bundle.main.bundlePath].map(Scanner.canonical).contains { $0 == path || $0.hasPrefix(path + "/") || path.hasPrefix($0 + "/") }
    }
}
