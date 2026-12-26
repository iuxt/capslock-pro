import AppKit
import ApplicationServices

enum Destination: Equatable {
    case next
    case previous
    case index(Int)
}

extension WindowPlacement {
    func move(to destination: Destination) {
        guard screens.count >= 2 else {
            dbg("less than two screens")
            return
        }

        let targetIndex: Int
        switch destination {
        case .next:
            targetIndex = (currentIndex + 1) % screens.count
        case .previous:
            targetIndex = (currentIndex - 1 + screens.count) % screens.count
        case .index(let index):
            guard screens.indices.contains(index) else {
                writeStderr("capslock-pro window: 显示器 \(index + 1) 不存在（当前共 \(screens.count) 个）")
                exit(2)
            }
            targetIndex = index
        }
        guard targetIndex != currentIndex else { return }

        // 原生全屏会拦截位置/尺寸写入：先退出，移动完成后在目标显示器恢复全屏。
        let wasFullScreen = boolValue(copyAttribute(window, "AXFullScreen")) == true
        let wasMaximized = !wasFullScreen && fillsVisibleFrame(initialFrame, in: screens[currentIndex].visibleFrame)
        let rollbackFrame = prepareWindowFrame(window, initial: initialFrame, fullScreen: wasFullScreen)
        let originalPosition = rollbackFrame.origin
        let originalSize = rollbackFrame.size

        let source = screens[currentIndex].visibleFrame
        let target = screens[targetIndex].visibleFrame
        let xRatio = relativeOrigin(
            originalPosition.x,
            length: originalSize.width,
            in: source.minX...source.maxX
        )
        let yRatio = relativeOrigin(
            originalPosition.y,
            length: originalSize.height,
            in: source.minY...source.maxY
        )
        let desiredSize = movedSize(originalSize, maximized: wasMaximized, in: target)

        dbg(
            "window pos=\(originalPosition) size=\(originalSize) "
                + "screen=\(currentIndex + 1)->\(targetIndex + 1) ratio=(\(xRatio), \(yRatio)) "
                + "desiredSize=\(desiredSize)"
        )

        guard isAttributeSettable(window, kAXPositionAttribute as String) else {
            failMove(
                "capslock-pro window: 当前窗口不允许移动",
                window: window,
                restoreFrame: rollbackFrame,
                restoreFullScreen: wasFullScreen
            )
        }

        // 先把窗口交给目标屏幕管理。若先在小屏上放大，macOS/应用会把尺寸限制在原屏幕内。
        let transferOrigin = mappedOrigin(
            in: target,
            size: originalSize,
            xRatio: xRatio,
            yRatio: yRatio
        )
        setPoint(window, kAXPositionAttribute as String, transferOrigin)
        let transferredPosition = waitForPosition(window, expected: transferOrigin) ?? transferOrigin
        dbg("transfer position \(transferOrigin) -> \(transferredPosition)")

        var actualSize = sizeValue(copyAttribute(window, kAXSizeAttribute as String)) ?? originalSize
        if !nearlyEqual(actualSize, desiredSize) {
            if setSize(window, kAXSizeAttribute as String, desiredSize) == .success {
                actualSize = waitForSize(window, previous: actualSize, expected: desiredSize) ?? actualSize
                // 刚跨屏时窗口管理器偶尔只接受一个维度；稳定后补写一次即可。
                if !nearlyEqual(actualSize, desiredSize),
                   setSize(window, kAXSizeAttribute as String, desiredSize) == .success {
                    actualSize = waitForSize(window, previous: actualSize, expected: desiredSize) ?? actualSize
                }
                dbg("size \(desiredSize) -> \(actualSize)")
            } else {
                dbg("window rejected size change; moving without resizing")
            }
        }

        let finalOrigin = mappedOrigin(
            in: target,
            size: actualSize,
            xRatio: xRatio,
            yRatio: yRatio
        )
        setPoint(window, kAXPositionAttribute as String, finalOrigin)
        guard let actualPosition = waitForPosition(window, expected: finalOrigin) else {
            failMove(
                "capslock-pro window: 无法确认窗口移动结果",
                window: window,
                restoreFrame: rollbackFrame,
                restoreFullScreen: wasFullScreen
            )
        }
        dbg("final position \(finalOrigin) -> \(actualPosition)")

        // 应用可能因标题栏安全区或自身最小尺寸修正几像素；只要窗口中心进入目标屏幕就算成功。
        let verifiedSize = sizeValue(copyAttribute(window, kAXSizeAttribute as String)) ?? actualSize
        let finalCenter = CGPoint(
            x: actualPosition.x + verifiedSize.width / 2,
            y: actualPosition.y + verifiedSize.height / 2
        )
        if !screens[targetIndex].frame.contains(finalCenter) {
            failMove(
                "capslock-pro window: 窗口移动失败",
                window: window,
                restoreFrame: rollbackFrame,
                restoreFullScreen: wasFullScreen
            )
        }

        if wasMaximized && !fillsVisibleFrame(CGRect(origin: actualPosition, size: verifiedSize), in: target) {
            // 已确认窗口进入目标屏幕；应用限制尺寸时保留实际大小，不撤销跨屏移动。
            dbg("window cannot fill target visible frame; keeping it on target display")
        }

        if wasFullScreen {
            dbg("restoring full screen on display \(targetIndex + 1)")
            guard setBoolean(window, "AXFullScreen", true) == .success,
                  waitForBoolean(window, "AXFullScreen", expected: true, timeoutMs: 2_500) else {
                writeStderr("capslock-pro window: 窗口已移动，但无法恢复全屏状态")
                NSSound.beep()
                exit(1)
            }

            // 等待全屏 Space 的切换动画结束，再确认全屏窗口确实落在目标显示器。
            usleep(650_000)
            guard let fullScreenPosition = pointValue(
                copyAttribute(window, kAXPositionAttribute as String)
            ), let fullScreenSize = sizeValue(
                copyAttribute(window, kAXSizeAttribute as String)
            ) else {
                writeStderr("capslock-pro window: 无法确认全屏窗口的位置")
                NSSound.beep()
                exit(1)
            }
            let fullScreenCenter = CGPoint(
                x: fullScreenPosition.x + fullScreenSize.width / 2,
                y: fullScreenPosition.y + fullScreenSize.height / 2
            )
            guard screens[targetIndex].frame.contains(fullScreenCenter) else {
                writeStderr("capslock-pro window: 全屏窗口未进入目标显示器")
                NSSound.beep()
                exit(1)
            }
            dbg("full screen restored at \(fullScreenPosition) size=\(fullScreenSize)")
        }

        dbg("moved successfully")
    }
}
