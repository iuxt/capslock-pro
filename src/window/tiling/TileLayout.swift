import Foundation

private indirect enum TileDivision {
    case window(Int)
    case split(columns: Bool, share: CGFloat, first: TileDivision, second: TileDivision)

    static func preferred(for group: [Int]) -> Self {
        func rows(_ top: Int, _ bottom: Int) -> Self {
            .split(columns: false, share: 0.5, first: .window(top), second: .window(bottom))
        }
        switch group.count {
        case 1: return .window(group[0])
        case 2: return .split(columns: true, share: 0.5, first: .window(group[0]), second: .window(group[1]))
        case 3: return .split(columns: true, share: 0.6, first: .window(group[0]), second: rows(group[1], group[2]))
        default: return .split(columns: true, share: 0.5, first: rows(group[0], group[2]), second: rows(group[1], group[3]))
        }
    }

    /// Enumerate splits with the first window in the top or left branch. Swapping
    /// the branches does not change the total size needed to fit their windows.
    static func alternatives(for group: [Int]) -> [Self] {
        guard group.count > 1 else { return [.window(group[0])] }
        var divisions: [Self] = []
        for mask in 1..<((1 << group.count) - 1) where mask & 1 != 0 {
            let first = group.indices.filter { mask & (1 << $0) != 0 }.map { group[$0] }
            let second = group.indices.filter { mask & (1 << $0) == 0 }.map { group[$0] }
            for left in alternatives(for: first) {
                for right in alternatives(for: second) {
                    divisions.append(.split(columns: true, share: 0.5, first: left, second: right))
                    divisions.append(.split(columns: false, share: 0.5, first: left, second: right))
                }
            }
        }
        return divisions
    }

    func minimumSize(_ limits: [CGSize]) -> CGSize {
        switch self {
        case .window(let index): return limits[index]
        case let .split(columns, _, first, second):
            let a = first.minimumSize(limits)
            let b = second.minimumSize(limits)
            if columns { return CGSize(width: a.width + b.width, height: max(a.height, b.height)) }
            return CGSize(width: max(a.width, b.width), height: a.height + b.height)
        }
    }

    func frames(in area: CGRect, limits: [CGSize]) -> [Int: CGRect] {
        switch self {
        case .window(let index): return [index: area]
        case let .split(columns, share, first, second):
            let a = first.minimumSize(limits)
            let b = second.minimumSize(limits)
            let length = columns ? area.width : area.height
            let divider = clamp((length * share).rounded(), columns ? a.width : a.height,
                                length - (columns ? b.width : b.height))
            let (head, tail) = area.divided(atDistance: divider, from: columns ? .minXEdge : .minYEdge)
            return first.frames(in: head, limits: limits).merging(second.frames(in: tail, limits: limits)) { frame, _ in frame }
        }
    }
}

func tileFrames(for group: [Int], in area: CGRect, limits: [CGSize],
                avoiding rejected: [Int: [CGRect]] = [:]) -> [CGRect]? {
    func usableFrames(_ division: TileDivision) -> [CGRect]? {
        let size = division.minimumSize(limits)
        guard size.width <= area.width, size.height <= area.height else { return nil }
        let frames = division.frames(in: area, limits: limits)
        guard !group.contains(where: { index in
            frames[index].map { rejected[index]?.contains($0) == true } ?? false
        }) else { return nil }
        return group.compactMap { frames[$0] }
    }
    if let preferred = usableFrames(TileDivision.preferred(for: group)) { return preferred }

    var best: [CGRect]?
    var bestShortestSide: CGFloat = 0
    for division in TileDivision.alternatives(for: group) {
        guard let ordered = usableFrames(division) else { continue }
        // Leave room for windows whose minimum dimensions are still unknown.
        let shortestSide = ordered.map { min($0.width, $0.height) }.min() ?? 0
        if shortestSide > bestShortestSide {
            best = ordered
            bestShortestSide = shortestSide
        }
    }
    return best
}

/// Some apps round the requested size up to a row or column boundary.
func correctedTileSize(_ actual: CGSize, target: CGSize) -> CGSize? {
    func correctedLength(_ actual: CGFloat, _ target: CGFloat) -> CGFloat {
        let excess = actual - target
        guard excess > 2 && excess <= 24 else { return target }
        return max(1, target - max(12, excess * 2))
    }
    let size = CGSize(width: correctedLength(actual.width, target.width),
                      height: correctedLength(actual.height, target.height))
    return size == target ? nil : size
}

enum TilePlacement {
    case placed(CGRect)
    case limited(CGSize)
    case rejected
}

/// Try the most windows first. Learn size limits from an application's response
/// before changing the window set, and keep the frontmost window in the layout.
func applyTileLayout<Window>(_ windows: [Window], in area: CGRect,
                             place: (Window, CGRect) -> TilePlacement,
                             restore: (Window) -> Bool) -> [(Window, CGRect)]? {
    guard !windows.isEmpty else { return nil }
    var groups: [[Int]] = []
    // Odd masks always include the frontmost window at index zero.
    for mask in stride(from: 1, to: 1 << windows.count, by: 2) where mask.nonzeroBitCount <= 4 {
        groups.append(windows.indices.filter { mask & (1 << $0) != 0 })
    }
    groups.sort {
        $0.count == $1.count ? $0.lexicographicallyPrecedes($1) : $0.count > $1.count
    }
    var limits = windows.map { _ in CGSize(width: 1, height: 1) }
    var rejected: [Int: [CGRect]] = [:]
    var touched: Set<Int> = []
    func restoreRemoved(keeping: [Int]) -> Bool {
        var restored = true
        for index in windows.indices.reversed() where touched.contains(index) && !keeping.contains(index) {
            if restore(windows[index]) { touched.remove(index) } else { restored = false }
        }
        return restored
    }

    for group in groups {
        // Bound retries for apps whose constraints keep changing.
        for _ in 0...(2 * group.count) {
            guard let frames = tileFrames(for: group, in: area, limits: limits, avoiding: rejected) else { break }
            guard restoreRemoved(keeping: group) else {
                _ = restoreRemoved(keeping: [])
                return nil
            }
            var placed: [(Window, CGRect)] = []
            placement: for (index, target) in zip(group, frames) {
                touched.insert(index)
                switch place(windows[index], target) {
                case .placed(let actual):
                    placed.append((windows[index], actual))
                case .limited(let size):
                    limits[index] = CGSize(
                        width: size.width > target.width + 2 ? max(limits[index].width, size.width.rounded(.up)) : limits[index].width,
                        height: size.height > target.height + 2 ? max(limits[index].height, size.height.rounded(.up)) : limits[index].height
                    )
                    rejected[index, default: []].append(target)
                    break placement
                case .rejected:
                    rejected[index, default: []].append(target)
                    break placement
                }
            }
            if placed.count == group.count { return placed }
        }
    }
    _ = restoreRemoved(keeping: [])
    return nil
}

// Earlier AX writes can finish while other windows are being placed. Snapshot
// the final frames and reject the layout if a window no longer fits its slot.
func verifiedTileFrames<Window>(_ slots: [(Window, CGRect)],
                                read: (Window) -> CGRect?) -> [(Window, CGRect)]? {
    var frames: [(Window, CGRect)] = []
    for (window, slot) in slots {
        guard let actual = read(window), slot.insetBy(dx: -2, dy: -2).contains(actual) else { return nil }
        frames.append((window, actual))
    }
    return frames
}
