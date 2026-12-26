import AppKit

struct ScreenGeometry {
    let frame: CGRect
    let visibleFrame: CGRect
}

func axRect(_ cocoaRect: CGRect, primaryTop: CGFloat) -> CGRect {
    CGRect(
        x: cocoaRect.minX,
        y: primaryTop - cocoaRect.maxY,
        width: cocoaRect.width,
        height: cocoaRect.height
    )
}

func screenGeometries(_ screens: [NSScreen]) -> [ScreenGeometry] {
    guard let primary = screens.first else { return [] }
    // AppKit 是左下原点，AX 是主屏幕左上原点。
    return screens.map {
        ScreenGeometry(frame: axRect($0.frame, primaryTop: primary.frame.maxY),
                       visibleFrame: axRect($0.visibleFrame, primaryTop: primary.frame.maxY))
    }
}

func screenIndex(containing point: CGPoint, screens: [ScreenGeometry]) -> Int? {
    if let index = screens.firstIndex(where: { $0.frame.contains(point) }) { return index }

    // 屏幕之间有间隙或窗口中心落在桌面外时，取到矩形边缘距离最近的屏幕。
    return screens.indices.min { lhs, rhs in
        func squaredDistance(to rect: CGRect) -> CGFloat {
            let dx = max(rect.minX - point.x, 0, point.x - rect.maxX)
            let dy = max(rect.minY - point.y, 0, point.y - rect.maxY)
            return dx * dx + dy * dy
        }
        return squaredDistance(to: screens[lhs].frame) < squaredDistance(to: screens[rhs].frame)
    }
}

func nearlyEqual(_ lhs: CGSize, _ rhs: CGSize, tolerance: CGFloat = 2) -> Bool {
    abs(lhs.width - rhs.width) <= tolerance && abs(lhs.height - rhs.height) <= tolerance
}

func nearlyEqual(_ lhs: CGPoint, _ rhs: CGPoint, tolerance: CGFloat = 2) -> Bool {
    abs(lhs.x - rhs.x) <= tolerance && abs(lhs.y - rhs.y) <= tolerance
}

func clamp(_ value: CGFloat, _ lower: CGFloat, _ upper: CGFloat) -> CGFloat {
    min(max(value, lower), upper)
}

/// 用窗口在可移动范围内的比例表示位置；贴边窗口跨屏后仍贴边。
func relativeOrigin(_ origin: CGFloat, length: CGFloat, in bounds: ClosedRange<CGFloat>) -> CGFloat {
    let available = bounds.upperBound - bounds.lowerBound - length
    guard available > 1 else { return 0.5 }
    return clamp((origin - bounds.lowerBound) / available, 0, 1)
}

func mappedOrigin(in rect: CGRect, size: CGSize, xRatio: CGFloat, yRatio: CGFloat) -> CGPoint {
    let availableWidth = max(0, rect.width - size.width)
    let availableHeight = max(0, rect.height - size.height)
    return CGPoint(
        x: (rect.minX + xRatio * availableWidth).rounded(),
        y: (rect.minY + yRatio * availableHeight).rounded()
    )
}

func fittedSize(_ size: CGSize, in destination: CGRect) -> CGSize {
    guard size.width > 0, size.height > 0,
          destination.width > 0, destination.height > 0 else {
        return size
    }

    // 跨屏时保持原尺寸；只有目标屏幕放不下时才等比缩小。
    let scale = min(
        1,
        destination.width / size.width,
        destination.height / size.height
    )

    return CGSize(
        width: max(1, (size.width * scale).rounded()),
        height: max(1, (size.height * scale).rounded())
    )
}

/// AppKit 没有可读写的 AXZoomed。按四边判断是否铺满可用区域，容忍终端字符网格留白。
func fillsVisibleFrame(_ window: CGRect, in visibleFrame: CGRect, tolerance: CGFloat = 24) -> Bool {
    abs(window.minX - visibleFrame.minX) <= tolerance
        && abs(window.minY - visibleFrame.minY) <= tolerance
        && abs(window.maxX - visibleFrame.maxX) <= tolerance
        && abs(window.maxY - visibleFrame.maxY) <= tolerance
}

func movedSize(_ size: CGSize, maximized: Bool, in destination: CGRect) -> CGSize {
    maximized ? destination.size : fittedSize(size, in: destination)
}
