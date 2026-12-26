import Foundation

struct TileRecord: Codable {
    let identity: WindowIdentity
    let launchedAt: Date
    let original: CGRect
    let tiled: CGRect

    func matches(launchedAt: Date, frame: CGRect) -> Bool {
        self.launchedAt == launchedAt && nearlyEqual(tiled.origin, frame.origin)
            && nearlyEqual(tiled.size, frame.size)
    }
}

struct TileSnapshot: Codable {
    let workArea: CGRect
    let windows: [TileRecord]

    static func load(from url: URL) throws -> [Self] {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
        return (try? JSONDecoder().decode([Self].self, from: data)) ?? []
    }
}

func tileRestorationFrame(_ original: CGRect, previousArea: CGRect, area: CGRect) -> CGRect {
    guard previousArea != area else { return original }
    let width = min(original.width, area.width)
    let height = min(original.height, area.height)
    return CGRect(x: clamp(original.minX, area.minX, area.maxX - width),
                  y: clamp(original.minY, area.minY, area.maxY - height), width: width, height: height)
}

// Re-selecting an unchanged tile should still restore its pre-tiling frame.
func saveTileRecords(_ records: [TileRecord], in area: CGRect, snapshots: inout [TileSnapshot]) {
    var updated = records
    snapshots = snapshots.compactMap { snapshot in
        let remaining = snapshot.windows.filter { old in
            guard let index = updated.firstIndex(where: { $0.identity == old.identity }) else { return true }
            let new = updated[index]
            if old.matches(launchedAt: new.launchedAt, frame: new.original) {
                let original = tileRestorationFrame(old.original, previousArea: snapshot.workArea, area: area)
                updated[index] = TileRecord(identity: new.identity, launchedAt: new.launchedAt,
                                            original: original, tiled: new.tiled)
            }
            return false
        }
        return remaining.isEmpty ? nil : TileSnapshot(workArea: snapshot.workArea, windows: remaining)
    }
    snapshots.append(TileSnapshot(workArea: area, windows: updated))
}

enum TileRestoreResult {
    case unavailable
    case obsolete
    case skipped
    case restored
    case failed(retry: Bool)
}

/// Keep windows from other Spaces until that Space is visible again.
func restoreTileSnapshots(_ snapshots: inout [TileSnapshot], in area: CGRect,
                          allWindows: () -> Set<WindowIdentity>? = { nil },
                          restore: (TileRecord, CGRect) -> TileRestoreResult) -> (matched: Bool, failed: Bool) {
    var matched = false
    var failed = false
    lazy var openWindows = allWindows()
    snapshots = snapshots.compactMap { snapshot in
        let pending = snapshot.windows.filter { record in
            let target = tileRestorationFrame(record.original, previousArea: snapshot.workArea, area: area)
            switch restore(record, target) {
            case .unavailable:
                return openWindows?.contains(record.identity) ?? true
            case .obsolete, .skipped:
                return false
            case .restored:
                matched = true
                return false
            case .failed(let retry):
                matched = true
                failed = true
                return retry
            }
        }
        return pending.isEmpty ? nil : TileSnapshot(workArea: snapshot.workArea, windows: pending)
    }
    return (matched, failed)
}
