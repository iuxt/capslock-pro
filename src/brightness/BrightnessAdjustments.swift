import Foundation
import Darwin

let brightnessSettleDelay: Double = 1.0

struct BrightnessAdjustmentState: Codable {
    // A cleared cache can restart the revision counter while a DDC write is in flight.
    var generation = UUID()
    var confirmed: Brightness?
    var target: Brightness?
    // Preserve key order at the boundaries: up, down at 100% must end at 95%.
    var directions: [Int] = []
    var revision: UInt64 = 0
    var completedRevision: UInt64 = 0
    var updatedAt: Double = 0
    var failed = false

    var pending: Bool { revision != completedRevision }

    func includes(_ snapshot: Self) -> Bool {
        generation == snapshot.generation && completedRevision == snapshot.completedRevision
            && revision >= snapshot.revision && directions.starts(with: snapshot.directions)
    }

    mutating func rebase(on brightness: Brightness?) {
        confirmed = brightness
        target = directions.reduce(brightness) { value, direction in
            value.map { Brightness(current: $0.adjusted(direction: direction), maximum: $0.maximum) }
        }
    }
}

struct BrightnessAdjustmentPaths {
    private let cache: URL
    private let displayID: UInt32
    let hardwareLock: String
    let state: URL
    let gate: String
    let owner: String

    init(cache: URL, displayID: UInt32) {
        self.cache = cache
        self.displayID = displayID
        hardwareLock = cache.appendingPathComponent("brightness-\(displayID).lock").path
        let base = cache.appendingPathComponent("brightness-adjustment-\(displayID)").path
        state = URL(fileURLWithPath: base + ".json")
        gate = base + ".lock"
        owner = base + "-owner.lock"
    }

    func load() throws -> BrightnessAdjustmentState {
        let data: Data
        do { data = try Data(contentsOf: state) }
        catch CocoaError.fileReadNoSuchFile { return BrightnessAdjustmentState() }
        // A missing or malformed cache must not prevent the next key starting a fresh queue.
        guard let value = try? JSONDecoder().decode(BrightnessAdjustmentState.self, from: data),
              value.revision < UInt64.max, value.revision >= value.completedRevision,
              value.revision - value.completedRevision == UInt64(value.directions.count),
              value.directions.allSatisfy({ $0 == 1 || $0 == -1 })
        else { return BrightnessAdjustmentState() }
        return value
    }

    // Callers hold gate; DDC is always outside this short critical section.
    func save(_ value: BrightnessAdjustmentState) throws {
        try JSONEncoder().encode(value).write(to: state, options: .atomic)
        do {
            try showBrightnessToast(value.target, displayID: displayID, cache: cache,
                                    pending: value.pending, failed: value.failed)
        } catch { writeStderr("capslock-pro brightness: 无法显示亮度提示：\(error)") }
    }
}

/// Publish the preview before starting or waiting for any monitor I/O.
func enqueueBrightnessAdjustment(direction: Int, displayID: UInt32, cache: URL,
                                 now requestedTime: Double? = nil) throws -> BrightnessWorkerLease? {
    let paths = BrightnessAdjustmentPaths(cache: cache, displayID: displayID)
    let gate = try acquireBrightnessLock(at: paths.gate)
    defer { close(gate) }
    var state = try paths.load()
    // Sample after locking: concurrent processes may acquire the gate in a different order.
    let now = requestedTime ?? ProcessInfo.processInfo.systemUptime
    let lease = try BrightnessWorkerLease(claiming: paths.owner)
    if lease != nil && (state.pending || state.updatedAt > now) {
        // No surviving owner: a crashed or unlaunched worker must not replay old keys.
        state = BrightnessAdjustmentState()
    }
    if !state.pending && now - state.updatedAt > 60 { state.target = nil }
    state.directions.append(direction)
    if let target = state.target {
        state.target = Brightness(current: target.adjusted(direction: direction), maximum: target.maximum)
    }
    state.revision += 1
    state.updatedAt = now
    state.failed = false
    try paths.save(state)
    return lease
}

/// One worker per screen. Closures allow regression tests without touching a real monitor.
func applyBrightnessAdjustments(displayID: UInt32, cache: URL, lease: BrightnessWorkerLease,
                                read: () throws -> Brightness, write: (UInt16) throws -> Void,
                                now: () -> Double = { ProcessInfo.processInfo.systemUptime },
                                wait: () -> Void = { usleep(10_000) }) throws {
    let paths = BrightnessAdjustmentPaths(cache: cache, displayID: displayID)
    let owner = lease.fd
    defer { withExtendedLifetime(lease) {} }

    // Called under gate. A replaced owner file belongs to a different worker.
    func pendingState() throws -> BrightnessAdjustmentState? {
        guard BrightnessWorkerLease.matches(owner, path: paths.owner) else { return nil }
        let state = try paths.load()
        if state.pending { return state }
        flock(owner, LOCK_UN)
        return nil
    }

    var needsPreview = true
    while true {
        let snapshot: BrightnessAdjustmentState
        do {
            let gate = try acquireBrightnessLock(at: paths.gate)
            defer { close(gate) }
            guard let state = try pendingState() else { return }
            snapshot = state
        }
        let preview = needsPreview || snapshot.target == nil
        if !preview && now() - snapshot.updatedAt < brightnessSettleDelay { wait(); continue }

        // Read again at commit time: the user may have changed brightness on the monitor.
        // Hold the DDC lock through read/modify/write, but never block input on monitor I/O.
        var ddc: Int32?
        defer { if let ddc { close(ddc) } }
        var actual: Brightness?
        var failure: Error?
        do {
            ddc = try acquireBrightnessLock(at: paths.hardwareLock)
            actual = try read()
        } catch { failure = error }
        if let measured = actual {
            let target: Brightness
            do {
                let gate = try acquireBrightnessLock(at: paths.gate)
                defer { close(gate) }
                guard var state = try pendingState() else { return }
                guard state.includes(snapshot) else { needsPreview = true; continue }
                let refresh = preview || state.confirmed != measured
                state.rebase(on: measured)
                if refresh { try paths.save(state) }
                needsPreview = false
                // Only claim a settled revision here. A key during the read postpones the write.
                guard !preview, state.revision == snapshot.revision,
                      now() - state.updatedAt >= brightnessSettleDelay,
                      let value = state.target else { continue }
                target = value
            }
            if target != measured {
                do {
                    try write(target.current)
                    actual = target
                } catch {
                    failure = error
                    actual = try? read()
                    writeStderr("capslock-pro brightness: \(error)")
                }
            }
        }
        do {
            let gate = try acquireBrightnessLock(at: paths.gate)
            defer { close(gate) }
            guard var state = try pendingState() else { return }
            guard state.includes(snapshot) else { needsPreview = true; continue }
            state.directions.removeFirst(snapshot.directions.count)
            state.completedRevision = snapshot.revision
            // Recompute remaining keys after failures or monitor-side clamping.
            state.rebase(on: actual)
            state.failed = failure != nil && !state.pending
            try paths.save(state)
            if !state.pending {
                flock(owner, LOCK_UN)
                if let failure { throw failure }
                return
            }
        }
    }
}

func runBrightnessAdjustmentWorker(displayID: UInt32, cache: URL, lease: BrightnessWorkerLease) throws {
    var cached: DDCDisplay?
    func display() throws -> DDCDisplay {
        if let cached { return cached }
        let value = try DDCDisplay(displayID: displayID, api: DisplayAPI())
        cached = value
        return value
    }
    try applyBrightnessAdjustments(displayID: displayID, cache: cache, lease: lease,
                                   read: { try display().brightness() },
                                   write: { value in try display().setBrightness(value) })
}
