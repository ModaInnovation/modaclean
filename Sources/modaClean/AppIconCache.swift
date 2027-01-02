import AppKit
import Foundation
import UniformTypeIdentifiers

/// Path-keyed app icon cache with a hard capacity so scrolling a long Apps list
/// does not keep asking Launch Services or grow without bound.
@MainActor
final class AppIconCache {
    static let shared = AppIconCache()
    nonisolated static let defaultCapacity = 256

    typealias Loader = @Sendable (String) -> NSImage

    private let capacity: Int
    private let loader: Loader
    private var images: [String: NSImage] = [:]
    private var order: [String] = []
    private var inflight: [String: Task<NSImage, Never>] = [:]
    private(set) var hits = 0
    private(set) var misses = 0

    init(capacity: Int = AppIconCache.defaultCapacity, loader: Loader? = nil) {
        self.capacity = max(1, capacity)
        self.loader = loader ?? { path in
            if !FileManager.default.fileExists(atPath: path), path.lowercased().hasSuffix(".app") {
                return NSWorkspace.shared.icon(for: .applicationBundle)
            }
            return NSWorkspace.shared.icon(forFile: path)
        }
    }

    var count: Int { images.count }

    /// Read-only lookup for view bodies. Does not mutate LRU order or hit counts.
    func peek(_ path: String) -> NSImage? { images[path] }

    func cachedImage(for path: String) -> NSImage? {
        guard let image = images[path] else { return nil }
        hits += 1
        touch(path)
        return image
    }

    func contains(_ path: String) -> Bool { images[path] != nil }

    /// Returns a cached icon immediately when present; otherwise loads off the main thread.
    func image(for path: String) async -> NSImage {
        if let cached = images[path] {
            hits += 1
            touch(path)
            return cached
        }
        if let task = inflight[path] {
            return await task.value
        }
        misses += 1
        let loader = loader
        let task = Task.detached(priority: .utility) { loader(path) }
        inflight[path] = task
        let image = await task.value
        inflight[path] = nil
        store(path, image)
        return image
    }

    /// Warm the cache for paths that are about to appear, without blocking the main thread.
    func prefetch(_ paths: [String]) {
        for path in paths where images[path] == nil && inflight[path] == nil {
            misses += 1
            let loader = loader
            let task = Task.detached(priority: .utility) { loader(path) }
            inflight[path] = task
            Task { @MainActor in
                let image = await task.value
                self.inflight[path] = nil
                self.store(path, image)
            }
        }
    }

    func resetCounts() {
        hits = 0
        misses = 0
    }

    private func store(_ path: String, _ image: NSImage) {
        if images[path] == nil {
            order.append(path)
        }
        images[path] = image
        touch(path)
        evictIfNeeded()
    }

    private func touch(_ path: String) {
        if let index = order.firstIndex(of: path) {
            order.remove(at: index)
        }
        order.append(path)
    }

    private func evictIfNeeded() {
        while images.count > capacity, let oldest = order.first {
            order.removeFirst()
            images.removeValue(forKey: oldest)
        }
    }
}
