import CleanCore
import Foundation
import ModaAppCore
import ModaDiagnostics
import Observation

@MainActor @Observable
final class CleanupProgress {
    enum Phase: String { case preparing, checking, processing, erasing, verifying, recovering }

    private(set) var phase: Phase
    private(set) var total: Int
    private(set) var finished = 0
    private(set) var checked = 0
    private(set) var current = ""
    private(set) var pending = 0
    private(set) var removed = 0
    private(set) var remaining: Int?
    private(set) var elapsed = 0
    private(set) var speed = 0
    private(set) var eta: Int?
    private(set) var trashed = 0
    private(set) var skipped = 0
    private(set) var failed = 0
    var stopping = false
    var stage: RescueStage?

    @ObservationIgnored var report = Report()
    @ObservationIgnored private var active: [String: RemovalCounter] = [:]
    @ObservationIgnored private var queued: [String: Item] = [:]
    @ObservationIgnored private var closedFiles = 0
    @ObservationIgnored private var closedEntries = 0
    @ObservationIgnored private var drifted = false
    @ObservationIgnored private var sampleTime: TimeInterval?
    @ObservationIgnored private var sampleFiles = 0
    @ObservationIgnored private var samples = 0
    @ObservationIgnored private var lastActivity = 0
    @ObservationIgnored private var lastChange: TimeInterval
    @ObservationIgnored private var lastLog: TimeInterval
    @ObservationIgnored private var phaseStart: TimeInterval
    @ObservationIgnored private var peak = 0
    @ObservationIgnored private var failure = "none"
    private let start: TimeInterval
    private let log: DiagnosticCenter

    init(total: Int, recovering: Bool = false, log: DiagnosticCenter = .shared) {
        self.total = total
        self.log = log
        let now = ProcessInfo.processInfo.systemUptime
        start = now
        phaseStart = now
        lastChange = now
        lastLog = now
        phase = recovering ? .recovering : .preparing
        record("started", now)
    }

    var stoppingDetail: String {
        if queued.values.contains(where: \.isPermanentTrashDelete) {
            return tr("完成当前废纸篓项目后停止。", "Stopping after the current Trash item.")
        }
        return tr("正在安全停止，保留未完成的内容。", "Stopping safely and keeping unfinished items.")
    }

    var title: String {
        if stopping { return tr("正在停止", "Stopping") }
        switch phase {
        case .preparing: return tr("正在准备", "Preparing")
        case .checking: return tr("正在重新检查", "Rechecking selection")
        case .processing: return pending > 0 ? tr("正在处理和删除", "Processing and deleting") : tr("正在处理项目", "Processing items")
        case .erasing: return tr("正在删除文件", "Deleting files")
        case .verifying: return tr("正在核对结果", "Verifying results")
        case .recovering: return tr("正在处理上次暂存的内容", "Resuming interrupted cleanup")
        }
    }

    var detail: String {
        switch phase {
        case .checking: return tr("已检查 \(checked) 个文件", "\(checked) files checked")
        case .verifying: return tr("正在更新清理记录和可用空间", "Updating History and available space")
        default: return pending > 0 ? tr("\(current) · 待删 \(pending) 项", "\(current) · \(pending) pending") : current
        }
    }

    var files: String {
        let count = tr("已删除 \(removed) 个文件", "\(removed) files deleted")
        if let remaining { return count + tr(" · 约剩 \(remaining) 个", " · about \(remaining) left") }
        return count
    }

    func handle(_ event: CleanEvent) {
        switch event {
        case .preflight(let items, let files):
            transition(.checking)
            total = items
            checked = files
        case .started(let item):
            transition(.processing)
            current = Wording.customTitle(item)
        case .staged(let item):
            queued[item.path] = item
            pending = queued.count
            peak = max(peak, pending)
        case .deleting(let item, let counter):
            current = Wording.customTitle(item)
            active[item.path] = counter
            if sampleTime == nil { sampleTime = ProcessInfo.processInfo.systemUptime }
        case .finished(let item, let outcome):
            if let counter = active.removeValue(forKey: item.path) {
                closedFiles += counter.removed
                closedEntries += counter.processed
                if counter.removed != queued[item.path]?.files { drifted = true }
            }
            queued[item.path] = nil
            pending = queued.count
            finished += 1
            switch outcome {
            case .done(let record):
                report.done.append(record)
                if record.method == .trashed { trashed += 1 }
            case .partial(let record):
                report.partial.append(record)
                failure = record.eraseProgress?.issue?.rawValue ?? "trashPartial"
                failed += 1
            case .skipped(let reason):
                skipped += 1
                let why = reason == .changed && item.isPermanentTrashDelete
                    ? tr("项目有变化、被锁定或权限不足。", "Item changed, is locked, or lacks permissions.")
                    : Wording.skip(reason)
                report.skipped.append((item, why))
            case .failed(let message):
                if message == "cancelled" {
                    report.cancelled += 1
                } else {
                    failed += 1
                    report.failed += 1
                    failure = ["changed", "denied", "history", "trashHistory", "trashBlocked", "noTrash", "verify"].contains(message) ? message : "other"
                }
                report.skipped.append((item, Wording.failure(message)))
            }
        case .erasing:
            transition(.erasing)
            sample()
        case .historyFailed: report.historyFailed = true
        case .recoveredTrash: report.recoveredTrash = true
        }
    }

    func sample(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let interval = now - start
        guard interval.isFinite, interval >= 0, interval * 1000 < Double(Int.max) else { return }
        elapsed = Int(interval)
        removed = closedFiles + active.values.reduce(0) { $0 + $1.removed }
        let activity = checked + finished + pending + closedEntries + active.values.reduce(0) { $0 + $1.processed }
        if activity != lastActivity { lastActivity = activity; lastChange = now }
        if let time = sampleTime, now - time >= 1 {
            let rate = Double(removed - sampleFiles) / (now - time)
            let stable = speed > 0 && (0.6...1.6).contains(rate / Double(speed))
            let smoothed = stable ? Double(speed) * 0.65 + rate * 0.35 : rate
            speed = rate >= 1 && smoothed.isFinite ? Int(exactly: smoothed.rounded(.down)) ?? 0 : 0
            samples = speed == 0 ? 0 : (stable ? min(3, samples + 1) : 1)
            sampleFiles = removed
            sampleTime = now
        }
        if let item = active.keys.compactMap({ queued[$0] }).max(by: { $0.files < $1.files }) {
            current = Wording.customTitle(item)
        }
        // The denominator only settles once every target has a known disposition.
        let expected = queued.values.reduce(0) { $0 + $1.files }
        let left = expected - (removed - closedFiles)
        let settled = phase == .erasing || (total > 0 && finished + pending == total)
        let known = settled && !drifted && left > 0 && queued.values.allSatisfy { $0.files > 0 }
            && active.allSatisfy { $0.value.removed <= (queued[$0.key]?.files ?? 0) }
        remaining = known ? left : nil
        eta = nil
        if known, samples >= 3, !stopping, speed > 0, left > speed {
            let seconds = ceil(Double(left) / Double(speed))
            if seconds.isFinite && seconds > 0 { eta = Int(exactly: seconds) }
        }
        let stalled = now - lastChange >= 30
        if now - lastLog >= (stalled ? 30 : 10) { record(stalled ? "stalled" : "progress", now) }
    }

    func stop() {
        guard !stopping else { return }
        stopping = true
        record("stop", ProcessInfo.processInfo.systemUptime)
    }

    func transition(_ next: Phase) {
        guard next != phase else { return }
        let now = ProcessInfo.processInfo.systemUptime
        sample(now: now)
        record("phase_end", now)
        phaseStart = now
        lastChange = now
        phase = next
    }

    func finish() {
        sample()
        report.removed = removed
        report.stopped = stopping
        record("finished", ProcessInfo.processInfo.systemUptime)
    }

    // Use only fixed categories and numeric aggregates. Never forward filesystem errors or item text.
    private func record(_ event: String, _ now: TimeInterval) {
        lastLog = now
        log.record(level: event == "stalled" || failed > 0 || report.historyFailed ? .warning : .info,
                   category: "cleanup", event: event, fields: [
                    "phase": phase.rawValue, "phase_ms": String(Int((now - phaseStart) * 1000)),
                    "elapsed_ms": String(Int((now - start) * 1000)), "idle_s": String(Int(now - lastChange)),
                    "checked": String(checked), "total": String(total), "finished": String(finished),
                    "cancelled": String(report.cancelled), "partial": String(report.partial.count),
                    "queued": String(pending), "peak": String(peak), "active": String(active.count),
                    "removed": String(removed), "trashed": String(trashed), "skipped": String(skipped),
                    "failed": String(failed), "reason": report.historyFailed ? "history" : failure,
                    "stopped": String(stopping), "recovered_trash": String(report.recoveredTrash),
                   ])
    }
}
