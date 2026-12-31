import CleanCore
import Foundation
import Observation

/// Manages strictly read-only Docker & APFS local snapshot inventory state.
@MainActor
@Observable
final class SystemInventoryModel {
    private(set) var inventory: SystemInventory?
    private(set) var loading = false
    let autoInspectEnabled: Bool

    @ObservationIgnored private let scannerFactory: @Sendable (Bool?) -> SystemInventoryScanner
    @ObservationIgnored private var generation = 0

    init(
        autoInspectEnabled: Bool = false,
        scannerFactory: @escaping @Sendable (Bool?) -> SystemInventoryScanner
    ) {
        self.autoInspectEnabled = autoInspectEnabled
        self.scannerFactory = scannerFactory
    }

    func refreshIfNeeded(fullDiskAccess: Bool?) {
        guard autoInspectEnabled, inventory == nil, !loading else { return }
        refresh(fullDiskAccess: fullDiskAccess)
    }

    func refresh(fullDiskAccess: Bool?) {
        generation += 1
        let current = generation
        loading = true
        let scanner = scannerFactory(fullDiskAccess)
        Task { [weak self] in
            let result = await Task.detached(priority: .utility) { scanner.inspect() }.value
            guard let self, self.generation == current else { return }
            self.inventory = result
            self.loading = false
        }
    }

    func show(_ inventory: SystemInventory) {
        generation += 1
        self.inventory = inventory
        loading = false
    }
}
