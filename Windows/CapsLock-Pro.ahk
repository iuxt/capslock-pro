; | !  |   alt             |
; | #  |   windows键       |
; | <# |   左边的windows键 |
; | ># |   右边的windows键 |
; | ^  |   Ctrl            |
; | +  |   Shift           |

CapsLock::Return  ; 禁用 CapsLock 默认行为
#SingleInstance force
SetCapsLockState "AlwaysOff"

; 管理员权限运行
full_command_line := DllCall("GetCommandLine", "str")

if not (A_IsAdmin or RegExMatch(full_command_line, " /restart(?!\S)"))
{
    try
    {
        if A_IsCompiled
            Run '*RunAs "' A_ScriptFullPath '" /restart'
        else
            Run '*RunAs "' A_AhkPath '" /restart "' A_ScriptFullPath '"'
    }
    ExitApp
}


tip(message, time := 5000) { ; 默认显示 5 秒
    ToolTip message
    SetTimer () => ToolTip(), -time ; 确保 time 为负值，以执行一次性定时器
}


; f5 重载配置
CapsLock & F5:: {
    tip("重载配置中...")
    Sleep 1000
    reload
}

; 切换CapsLock状态
CapsLock & Esc:: {
    static Toggle := false  ; 静态变量，初始值为 false
    Toggle := !Toggle        ; 切换状态
    SetCapsLockState (Toggle ? "AlwaysOn" : "AlwaysOff")
    ; 保持当前热键线程，屏蔽 Esc 长按产生的重复触发。
    KeyWait "Esc"
}


; 使用windows terminal
CapsLock & t::
{
    if WinExist("ahk_exe WindowsTerminal.exe")
        WinActivate
    else
        Run "terminal.bat"
}

; 方向
CapsLock & h::Send("{Left}")
CapsLock & l::Send("{Right}")
CapsLock & j::Send("{Down}")
CapsLock & k::Send("{Up}")

CapsLock & u:: {
    Send "{Home}"
}

CapsLock & i:: {
    Send "{End}"
}

; 新建一行，光标移到下一行
CapsLock & o:: {
    Send "{End}"
    Send "{Enter}"
}

; 切换到另一个显示器
CapsLock & d:: {
    Send "#+{Left}"
}

; bing搜索博客
CapsLock & s:: Run "https://cn.bing.com/search?q=site:zahui.fan"

CapsLock & f::  ; 切换当前激活窗口的最大化状态
{
    activeWindow := WinGetID("A")  ; 获取当前激活窗口的句柄
    if (activeWindow)  ; 如果成功获取到窗口句柄
    {
        if (WinGetMinMax(activeWindow) = 1)
            WinRestore(activeWindow)
        else
            WinMaximize(activeWindow)
    }
    else
    {
        MsgBox("未找到当前激活的窗口。")
    }
}


; 在当前显示器工作区的 80% 和 50% 两档大小之间切换，并居中
CapsLock & r:: {
    activeWindow := WinGetID("A")
    if (activeWindow) {
        ; 先用窗口中心点确定它所在的显示器。
        WinGetPos(&winX, &winY, &winWidth, &winHeight, activeWindow)
        centerX := winX + winWidth / 2
        centerY := winY + winHeight / 2
        monitorIndex := MonitorGetPrimary()
        bestDistance := ""

        Loop MonitorGetCount() {
            MonitorGet(A_Index, &monitorLeft, &monitorTop, &monitorRight, &monitorBottom)
            if (centerX >= monitorLeft && centerX < monitorRight
                && centerY >= monitorTop && centerY < monitorBottom) {
                monitorIndex := A_Index
                break
            }

            nearestX := Min(Max(centerX, monitorLeft), monitorRight)
            nearestY := Min(Max(centerY, monitorTop), monitorBottom)
            distance := (centerX - nearestX) ** 2 + (centerY - nearestY) ** 2
            if (bestDistance = "" || distance < bestDistance) {
                bestDistance := distance
                monitorIndex := A_Index
            }
        }

        ; 使用工作区而不是显示器完整尺寸，避开任务栏。
        MonitorGetWorkArea(monitorIndex, &workLeft, &workTop, &workRight, &workBottom)
        workWidth := workRight - workLeft
        workHeight := workBottom - workTop
        widthRatio := winWidth / workWidth
        heightRatio := winHeight / workHeight
        distanceFromLarge := Abs(widthRatio - 0.80) + Abs(heightRatio - 0.80)
        distanceFromSmall := Abs(widthRatio - 0.50) + Abs(heightRatio - 0.50)
        targetRatio := distanceFromLarge <= distanceFromSmall ? 0.50 : 0.80

        ; 最大化窗口需要先恢复，之后才能指定尺寸和位置。
        WinRestore(activeWindow)
        Sleep 100

        targetWidth := Round(workWidth * targetRatio)
        targetHeight := Round(workHeight * targetRatio)
        newX := Round(workLeft + (workWidth - targetWidth) / 2)
        newY := Round(workTop + (workHeight - targetHeight) / 2)
        WinMove(newX, newY, targetWidth, targetHeight, activeWindow)
    } else {
        MsgBox("未找到当前激活的窗口。")
    }
}

; 平铺当前屏幕，再按一次恢复。按住 G 时只执行一次。
CapsLock & g:: {
    Critical "On"
    try {
        ToggleWindowTiling()
    } catch as problem {
        tip(problem.Message, 2500)
    } finally {
        Critical "Off"
        KeyWait "g"
    }
}

ToggleWindowTiling() {
    static sessions := Map()
    focused := DllCall("GetForegroundWindow", "ptr")
    monitor := DllCall("MonitorFromWindow", "ptr", focused, "uint", 0, "ptr")
    if !monitor
        return

    ; DWM 的可见边框坐标是物理像素。让窗口和显示器 API 也使用物理像素。
    dpiContext := 0
    try dpiContext := DllCall("SetThreadDpiAwarenessContext", "ptr", -4, "ptr") ; PER_MONITOR_AWARE_V2
    try {
        info := Buffer(40, 0) ; MONITORINFO
        NumPut("uint", info.Size, info)
        if !DllCall("GetMonitorInfoW", "ptr", monitor, "ptr", info)
            return
        bounds := ReadTilingRect(info, 4)
        area := ReadTilingRect(info, 20)

        if sessions.Has(monitor) {
            session := sessions[monitor]
            restored := RestoreTilingSession(session, monitor, bounds, area)
            if !session.windows.Length
                sessions.Delete(monitor)
            if restored
                return
        }

        windows := []
        if main := ReadTilingWindow(focused, monitor, bounds)
            windows.Push(main)
        ; WinGetList 按窗口从前到后的顺序返回，同一应用的多个窗口也可参与。
        for hwnd in WinGetList() {
            if hwnd != focused && (candidate := ReadTilingWindow(hwnd, monitor, bounds))
                windows.Push(candidate)
            if windows.Length == 4
                break
        }
        if !windows.Length
            return

        if ApplyTilingLayout(windows, area, dpiContext != 0) {
            if !sessions.Has(monitor)
                sessions[monitor] := {windows: []}
            for window in windows {
                window.area := area
                sessions[monitor].windows.Push(window)
            }
        } else {
            tip("当前窗口无法适应平铺布局", 2500)
        }
    } finally {
        if dpiContext
            DllCall("SetThreadDpiAwarenessContext", "ptr", dpiContext, "ptr")
    }
}

ApplyTilingLayout(windows, area, physicalPixels) {
    touched := Map()
    while windows.Length {
        rejected := 1
        Loop 2 * windows.Length + 1 {
            frames := TilingFrames(windows, area)
            if !frames
                break
            rejected := 0
            learned := false
            for index, window in windows {
                touched[window.hwnd] := window
                window.tiled := PlaceTilingWindow(window, frames[index], physicalPixels, &learned)
                if !window.tiled {
                    rejected := index
                    break
                }
            }
            if !rejected
                return true
            if !learned
                break
        }

        ; 优先为第一个窗口腾出空间，其余窗口放不下时只撤回该窗口。
        dropped := windows.RemoveAt(rejected == 1 ? windows.Length : rejected)
        if touched.Has(dropped.hwnd) {
            touched.Delete(dropped.hwnd)
            if !RestoreTilingWindow(dropped) {
                for hwnd, window in touched
                    RestoreTilingWindow(window)
                throw Error("平铺失败，部分窗口无法恢复原位置或尺寸")
            }
        }
    }
    return false
}

TilingFrames(windows, area) {
    frames := TilingColumnFrames(windows, area)
    if frames
        return frames

    ; 如果左右分布放不下，交换横纵方向再试一次。
    transposed := []
    for window in windows
        transposed.Push({minWidth: window.minHeight, minHeight: window.minWidth})
    frames := TilingColumnFrames(transposed, [area[2], area[1], area[4], area[3]])
    if !frames
        return false
    for index, frame in frames
        frames[index] := [frame[2], frame[1], frame[4], frame[3]]
    return frames
}

TilingColumnFrames(windows, area) {
    count := windows.Length
    left := area[1], top := area[2], right := area[3], bottom := area[4]
    width := right - left, height := bottom - top
    first := windows[1]
    if count == 1
        return first.minWidth <= width && first.minHeight <= height ? [area] : false

    second := windows[2]
    leftBottom := count == 4 ? windows[3] : {minWidth: 0, minHeight: 0}
    rightBottom := count >= 3 ? windows[count] : {minWidth: 0, minHeight: 0}
    leftWidth := Max(first.minWidth, leftBottom.minWidth)
    rightWidth := Max(second.minWidth, rightBottom.minWidth)
    if leftWidth + rightWidth > width || first.minHeight + leftBottom.minHeight > height
        || second.minHeight + rightBottom.minHeight > height
        return false

    splitX := left + Min(Max(Round(width * (count == 3 ? 0.60 : 0.50)), leftWidth), width - rightWidth)
    if count == 2
        return [[left, top, splitX, bottom], [splitX, top, right, bottom]]

    rightSplit := top + Min(Max(Round(height / 2), second.minHeight), height - rightBottom.minHeight)
    upperRight := [splitX, top, right, rightSplit]
    lowerRight := [splitX, rightSplit, right, bottom]
    if count == 3
        return [[left, top, splitX, bottom], upperRight, lowerRight]

    leftSplit := top + Min(Max(Round(height / 2), first.minHeight), height - leftBottom.minHeight)
    return [[left, top, splitX, leftSplit], upperRight, [left, leftSplit, splitX, bottom], lowerRight]
}

ReadTilingRect(buffer, offset := 0) {
    return [NumGet(buffer, offset, "int"), NumGet(buffer, offset + 4, "int"),
        NumGet(buffer, offset + 8, "int"), NumGet(buffer, offset + 12, "int")]
}

TilingWindowFrame(hwnd) {
    rect := Buffer(16)
    return DllCall("GetWindowRect", "ptr", hwnd, "ptr", rect) ? ReadTilingRect(rect) : false
}

TilingWindowPID(hwnd) {
    pid := 0
    DllCall("GetWindowThreadProcessId", "ptr", hwnd, "uint*", &pid)
    return pid
}

TilingFramesMatch(first, second, tolerance := 2) {
    if !first || !second
        return false
    loop 4 {
        if Abs(first[A_Index] - second[A_Index]) > tolerance
            return false
    }
    return true
}

ReadTilingWindow(hwnd, monitor, bounds) {
    if DllCall("MonitorFromWindow", "ptr", hwnd, "uint", 0, "ptr") != monitor
        || !DllCall("IsWindowVisible", "ptr", hwnd) || DllCall("IsIconic", "ptr", hwnd)
        || DllCall("IsHungAppWindow", "ptr", hwnd) || DllCall("GetWindow", "ptr", hwnd, "uint", 4, "ptr") ; GW_OWNER
        return false

    cloaked := 0 ; DWMWA_CLOAKED，过滤其他虚拟桌面上的窗口。
    DllCall("Dwmapi\DwmGetWindowAttribute", "ptr", hwnd, "uint", 14, "uint*", &cloaked, "uint", 4)
    if cloaked
        return false

    try {
        style := WinGetStyle(hwnd)
        exStyle := WinGetExStyle(hwnd)
    } catch TargetError {
        return false
    }
    ; WS_THICKFRAME、WS_DISABLED、WS_EX_TOOLWINDOW、WS_EX_NOACTIVATE。
    if !(style & 0x00040000) || (style & 0x08000000) || (exStyle & 0x08000080)
        return false

    pid := TilingWindowPID(hwnd)
    frame := TilingWindowFrame(hwnd)
    if !pid || !frame
        return false
    maximized := DllCall("IsZoomed", "ptr", hwnd)
    if !maximized && (style & 0x00C00000) != 0x00C00000 && TilingFramesMatch(frame, bounds)
        return false ; 无标题栏、覆盖整屏的全屏窗口。

    placement := false
    if maximized {
        placement := Buffer(44, 0) ; WINDOWPLACEMENT
        NumPut("uint", placement.Size, placement)
        if !DllCall("GetWindowPlacement", "ptr", hwnd, "ptr", placement)
            return false
    }
    return {hwnd: hwnd, pid: pid, frame: frame, placement: placement, minWidth: 1, minHeight: 1}
}

SetTilingWindowFrame(hwnd, frame) {
    if DllCall("IsZoomed", "ptr", hwnd) {
        DllCall("ShowWindow", "ptr", hwnd, "int", 4) ; SW_SHOWNOACTIVATE
        if DllCall("IsZoomed", "ptr", hwnd)
            return false
    }
    ; SWP_NOZORDER | SWP_NOACTIVATE | SWP_NOOWNERZORDER。
    return DllCall("SetWindowPos", "ptr", hwnd, "ptr", 0, "int", frame[1], "int", frame[2],
        "int", frame[3] - frame[1], "int", frame[4] - frame[2], "uint", 0x214)
}

PlaceTilingWindow(window, target, physicalPixels, &learned) {
    hwnd := window.hwnd
    if TilingWindowPID(hwnd) != window.pid
        return false
    if DllCall("IsZoomed", "ptr", hwnd) {
        DllCall("ShowWindow", "ptr", hwnd, "int", 4) ; SW_SHOWNOACTIVATE
        if DllCall("IsZoomed", "ptr", hwnd)
            return false
    }
    frame := target.Clone()
    outer := TilingWindowFrame(hwnd)
    visible := Buffer(16)
    ; 扣除不可见的缩放边框，让可见窗口贴合分区。
    if physicalPixels && outer
        && !DllCall("Dwmapi\DwmGetWindowAttribute", "ptr", hwnd, "uint", 9, "ptr", visible, "uint", visible.Size) {
        inner := ReadTilingRect(visible)
        ; 退出最大化后，DWM 有时仍返回上一帧的边界。
        if inner[3] > inner[1] && inner[4] > inner[2] && TilingFramesMatch(inner, outer, 32) {
            loop 4
                frame[A_Index] += outer[A_Index] - inner[A_Index]
        }
    }
    if !SetTilingWindowFrame(hwnd, frame)
        return false
    actual := TilingWindowFrame(hwnd)
    if !actual
        return false
    if actual[1] >= frame[1] - 2 && actual[2] >= frame[2] - 2
        && actual[3] <= frame[3] + 2 && actual[4] <= frame[4] + 2
        return actual

    ; 比较外框尺寸，把窗口的最小尺寸换算成平铺分区尺寸。
    extraWidth := (actual[3] - actual[1]) - (frame[3] - frame[1])
    extraHeight := (actual[4] - actual[2]) - (frame[4] - frame[2])
    minWidth := extraWidth > 2 ? Max(window.minWidth, target[3] - target[1] + extraWidth) : window.minWidth
    minHeight := extraHeight > 2 ? Max(window.minHeight, target[4] - target[2] + extraHeight) : window.minHeight
    learned := minWidth > window.minWidth || minHeight > window.minHeight
    window.minWidth := minWidth
    window.minHeight := minHeight
    return false
}

RestoreTilingWindow(window, frame := false) {
    hwnd := window.hwnd
    if TilingWindowPID(hwnd) != window.pid
        return false
    if !window.placement {
        if !frame
            frame := window.frame
        return SetTilingWindowFrame(hwnd, frame) && TilingFramesMatch(TilingWindowFrame(hwnd), frame)
    }

    focused := DllCall("GetForegroundWindow", "ptr")
    restored := DllCall("SetWindowPlacement", "ptr", hwnd, "ptr", window.placement)
    if focused && focused != hwnd && DllCall("GetForegroundWindow", "ptr") == hwnd
        DllCall("SetForegroundWindow", "ptr", focused)
    return restored && DllCall("IsZoomed", "ptr", hwnd)
}

RestoreTilingFrame(frame, previousArea, area) {
    if TilingFramesMatch(previousArea, area, 0)
        return frame
    width := Min(frame[3] - frame[1], area[3] - area[1])
    height := Min(frame[4] - frame[2], area[4] - area[2])
    left := Min(Max(frame[1], area[1]), area[3] - width)
    top := Min(Max(frame[2], area[2]), area[4] - height)
    return [left, top, left + width, top + height]
}

RestoreTilingSession(session, monitor, bounds, area) {
    matched := false
    failed := false
    pending := []
    for window in session.windows {
        if TilingWindowPID(window.hwnd) != window.pid
            continue
        current := ReadTilingWindow(window.hwnd, monitor, bounds)
        if !current {
            ; 保留其他虚拟桌面或暂时不可调整的窗口。
            pending.Push(window)
            continue
        }
        if current.pid != window.pid
            continue
        matched := true
        if current.placement || !TilingFramesMatch(current.frame, window.tiled)
            continue
        if !RestoreTilingWindow(window, RestoreTilingFrame(window.frame, window.area, area)) {
            failed := true
            if TilingWindowPID(window.hwnd) == window.pid && SetTilingWindowFrame(window.hwnd, window.tiled)
                && TilingFramesMatch(TilingWindowFrame(window.hwnd), window.tiled)
                pending.Push(window)
        }
    }
    session.windows := pending
    if failed
        tip("部分窗口无法恢复原位置或尺寸", 2500)
    return matched
}
