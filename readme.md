这是一个快捷键工具， 在Windows上是利用了autohotkey，在macOS上是用了[Karabiner-Elements](https://karabiner-elements.pqrs.org/)
在任务计划程序中导入使用。可以以管理员身份开机自启动，不弹窗。

Windows 更新 `.ahk` 后按 `CapsLock + F5` 重载。若已导入旧版计划任务，
还需在任务的“条件”中取消“如果计算机改用电池电源则停止”，或重新导入更新后的 XML。

macOS 参考 https://github.com/lianginx/capslock-yes


macOS 导入， 浏览器打开：

karabiner://karabiner/assets/complex_modifications/import?url=https://raw.githubusercontent.com/iuxt/capslock-pro/refs/heads/master/macOS/Karabiner-Elements.json

更新后需要重新导入一次（先在 Complex Modifications 里 Remove 旧的规则，再点上面的链接导入）。

也可以在仓库目录运行更新脚本，一次完成 Swift 编译和当前 Karabiner profile 的规则更新：

```bash
./macOS/update.sh
```

脚本按原位置更新已有规则，保留其他规则的优先级和配置注释；同名资源文件被占用时另选文件名。
只有当前 profile 确实需要修改时，才将修改前的配置备份为
`~/.config/karabiner/karabiner.json.capslock-pro.backup`。首次使用前请先启动一次
Karabiner-Elements，让它生成配置文件。源码没有变化时脚本会保留现有可执行文件，避免
反复覆盖导致 macOS 辅助功能授权失效；如需强制重新编译，可执行
`./macOS/update.sh --force`。
两个 Swift 可执行文件默认安装到 `~/OneDrive/bin/`，直接导入仓库中的 JSON 也使用此目录。
如需安装到其他目录，可运行 `CAPSLOCK_PRO_BIN_DIR="$HOME/bin" ./macOS/update.sh`。
脚本会将实际安装路径同步到当前 profile 和 Karabiner 规则资源。

Windows 和 macOS 均可按 `CapsLock + r`，将当前窗口居中，并在当前屏幕可用区域
80% 和 50% 的宽高之间切换。

## 窗口平铺

macOS 按 `⌘G` 可以从当前显示器的所有可平铺窗口里选 1 到 4 个。点击窗口或按左侧数字键（1–9）勾选，再按一次取消勾选。也可以用 `↑` / `↓` 移动，按空格勾选。右侧圆圈里的数字表示平铺顺序。

按回车或点「平铺」立即排列选中的窗口，按 `Esc` 取消。再次按 `⌘G` 可以重新选择，未选中的窗口保持原位。`CapsLock + G` 可恢复平铺前的位置和尺寸。新规则会占用部分应用的「查找下一个」快捷键，可在 Karabiner 中单独禁用 `Command + g` 规则。

Windows 和 macOS 均可按 `CapsLock + g`，整理当前窗口所在显示器的可用区域。当前窗口可调整时排在第一位，其余按从前到后的顺序选取，最多四个：

| 窗口数 | 布局 |
| --- | --- |
| 1 | 铺满可用区域 |
| 2 | 左右各一半 |
| 3 | 第一个窗口占左侧 60%，其余两个在右侧上下平分 |
| 4 个及以上 | 选前四个排成 2 × 2，第一个窗口在左上 |

再按一次，会恢复仍在平铺位置的窗口。手动移动或缩放过的窗口保留你调整后的位置和尺寸。
切换虚拟桌面后，原桌面上暂时不可见的窗口会保留恢复记录。工作区变化时，恢复的位置和尺寸会限制在新的工作区内。
macOS 上没有窗口焦点时（例如点击桌面后），会平铺或恢复鼠标所在显示器上的窗口。
平铺会略过最小化、隐藏、全屏和不可调整的窗口，并避开任务栏或菜单栏与 Dock。
窗口尺寸受限时会先调整分割线或尝试其他布局，再减少参与窗口的数量，优先保留第一个窗口。
退出布局的窗口会回到原位。支持的最大尺寸小于分区时，窗口可以在分区内保留留白。
macOS 自动平铺时先尝试前四个窗口，也可用第五个窗口替补。手动选择时只使用勾选的窗口。被遮挡的平铺窗口会尝试提到前面。
如果 macOS 仍在处理窗口操作，再按 `CapsLock + g` 会短暂显示「窗口操作进行中」。

## macOS 快捷键

单独按下或长按 CapsLock 不再切换大写锁定，避免组合键未按完整时误开大写。
需要切换大写锁定时使用 `CapsLock + Esc`（与 Windows 一致）。如果更新前大写已经开启，
更新后按一次 `CapsLock + Esc` 关闭即可。此规则修改需要运行 `./macOS/update.sh`
或删除旧规则后重新导入才能生效。

macOS 防误触：同一次按住 CapsLock 期间，使用过方向、行首行尾或窗口快捷键后，
再按 Esc 会正常发送 Esc，不切换大写。需要切换时，先松开 CapsLock 和 Esc，
再重新按住 CapsLock 并按 Esc；每轮按住 CapsLock 最多切换一次。
切换请求的时间记录在 `~/Library/Logs/CapsLock-Pro/caps-lock-toggle.log`，不记录输入内容。
若异常发生时没有对应记录，需继续排查系统或其他程序设置大写状态的路径。

| 快捷键 | 功能 |
| --- | --- |
| CapsLock + Esc | 切换大写锁定 |
| CapsLock + h / j / k / l | 左 / 下 / 上 / 右 |
| CapsLock + u / i | 行首 / 行尾（Mac 风格） |
| CapsLock + o | 在下方新起一行 |
| CapsLock + F1 / F2 | 外接显示器硬件亮度降低 / 提高 5 个百分点（Apple Silicon、DDC/CI） |
| CapsLock + f | 切换当前窗口的原生全屏状态 |
| CapsLock + r | 将当前窗口居中，并在屏幕 80% 和 50% 两档大小之间切换 |
| CapsLock + g | 平铺当前显示器上的窗口，再按一次恢复 |
| ⌘ + G | 选择当前显示器上的窗口，按回车平铺 |
| CapsLock + n | 把当前窗口移动到下一个屏幕 |
| CapsLock + p | 把当前窗口移动到上一个屏幕 |
| CapsLock + 1 / 2 / 3 | 把当前窗口移动到第 1 / 2 / 3 个屏幕 |

## macOS 外接显示器亮度

运行 `./macOS/update.sh` 后，`CapsLock + F1` 降低亮度，`CapsLock + F2` 提高亮度。
该组合键会在 Karabiner 的功能键转换前处理，通常无需额外按 Fn；未按 CapsLock 时，
F1/F2 保持原有行为。若外接键盘在固件层将 F1/F2 转为多媒体键，可能需要按 Fn
或切换键盘的功能键模式。旧的 `CapsLock + [` / `CapsLock + ]` 不再用于调节亮度。
每次调整显示器亮度范围的 5%（四舍五入，至少一个硬件单位），到达边界后停止。
按键后先在目标显示器底部中央更新目标亮度百分比和进度条，显示“调节中”。
连续点按只修改预览；最后一次按键后 1 秒没有新输入，再合并提交最终目标亮度，
显示器实际亮度此时才改变。每轮开始会读取一次硬件亮度校准预览，提交后再读回确认；
首次使用或缓存超过 60 秒时，会先显示“…”直到初次读取完成。
写入期间的新按键仍会立即更新预览，并在下一次停止输入后提交，不被旧结果覆盖。
读写失败时浮层显示“失败”，能读回时显示实际亮度，不能读回时显示“…”；错误同时写入日志。
最后一次调节完成约 1.3 秒后浮层消失，浮层进程随即退出；调节进程在硬件读写完成后退出。
浮层不抢焦点，也不阻挡鼠标操作。
这是 DDC/CI 硬件亮度调节，需要显示器开启 DDC/CI，且当前连接支持该协议。
只接一个外接屏时直接控制它；多个外接屏时控制鼠标所在外接屏，鼠标位于内置屏时不执行。
不需要运行第三方显示器管理软件，也不需要额外的辅助功能权限。

手动调节按需启动，没有登录常驻服务。运行更新脚本会移除旧版自动恢复服务及其保存的亮度记录；
登录、唤醒或重连显示器时不会自动改写亮度。

当前实现支持 Apple Silicon，通过私有 IOKit/CoreDisplay 接口工作；系统升级和不同
显示器/转接器可能影响兼容性。已实测 M1 Pro 的机身 HDMI 连接 F27G10U，支持亮度读写。
包含 MCDP29xx HDMI 桥接芯片的特殊寻址处理，不能据此保证所有 HDMI 显示器均可用。
暂不支持 Intel Mac，不提供软件遮罩降亮度。

```bash
# 查看外接屏 ID（ID 可能随重新连接变化）
~/OneDrive/bin/display-brightness list
# 读取当前亮度，或调高/调低
~/OneDrive/bin/display-brightness get
~/OneDrive/bin/display-brightness up
~/OneDrive/bin/display-brightness down
# 可在命令末尾指定 list 输出的显示器 ID
~/OneDrive/bin/display-brightness get 3
```

快捷键先将输入写入每个屏幕独立的目标状态，由一个后台进程合并调节，硬件读写串行进行。
等待硬件锁超过 3 秒的操作报错退出。支持反复点按；目前不提供按住 F1/F2 自动连调。
后台错误记录在 `~/Library/Logs/CapsLock-Pro/brightness.log`。
若读取失败，检查显示器的 DDC/CI 设置、HDR/预设模式和连接方式。
代码来源及 MIT 许可见 [第三方声明](macOS/THIRD_PARTY_NOTICES.md)。

## Swift 跨屏工具的使用方法

`move-window-display.swift` 是窗口跨屏功能的 Swift 版本，启动速度比 AppleScript 版本快。需要先在 macOS 上编译一次：

```bash
mkdir -p "$HOME/OneDrive/bin"
swiftc -O macOS/src/move-window-display.swift -o "$HOME/OneDrive/bin/move-window-display"
```

如果系统提示找不到 `swiftc`，先安装 Xcode Command Line Tools：

```bash
xcode-select --install
```

编译后可以直接运行：

```bash
# 移到下一个屏幕（不传参数时也是 next）
~/OneDrive/bin/move-window-display next

# 移到上一个屏幕
~/OneDrive/bin/move-window-display prev

# 移到指定屏幕，序号范围为 1 到 9
~/OneDrive/bin/move-window-display 1
~/OneDrive/bin/move-window-display 2

# 切换当前窗口的原生全屏状态
~/OneDrive/bin/move-window-display fullscreen

# 将当前窗口居中，并在当前屏幕 80% 和 50% 两档大小之间切换
~/OneDrive/bin/move-window-display resize

# 平铺当前屏幕上的窗口，再执行一次恢复
~/OneDrive/bin/move-window-display tile

# 选择窗口后平铺
~/OneDrive/bin/move-window-display tile-select

# 查看帮助
~/OneDrive/bin/move-window-display --help
```

首次运行前，需要打开 **系统设置 → 隐私与安全性 → 辅助功能**：

- 从终端运行时，允许所使用的终端程序控制电脑；
- 从 Karabiner-Elements 调用时，允许 `karabiner_grabber` 控制电脑；
- 如果仍然提示“缺少辅助功能权限”，点击列表下方的 `+`，添加 `~/OneDrive/bin/move-window-display`。

遇到移动或缩放问题时，可以打开调试日志：

```bash
MWD_DEBUG=1 ~/OneDrive/bin/move-window-display next
```

更新源码后，重新执行编译命令即可覆盖旧版本。

### 在 Karabiner-Elements 中调用 Swift 版本

仓库提供的 `Karabiner-Elements.json` 默认调用编译后的 Swift 程序：

```text
"$HOME/OneDrive/bin/move-window-display" --background next
"$HOME/OneDrive/bin/move-window-display" --background prev
"$HOME/OneDrive/bin/move-window-display" --background resize
"$HOME/OneDrive/bin/move-window-display" --background tile
"$HOME/OneDrive/bin/move-window-display" --background tile-select
"$HOME/OneDrive/bin/move-window-display" --background 1
"$HOME/OneDrive/bin/move-window-display" --background 2
"$HOME/OneDrive/bin/move-window-display" --background 3
```

导入规则前需要先完成上面的编译安装。更新 Swift 源码后，重新编译即可，无需再次导入规则。

窗口快捷键通过独立后台进程执行，避免后续快捷键终止尚未完成的全屏切换。
窗口操作期间的新窗口命令会被忽略，请在动画结束后再次按键。
后台错误信息写入 `~/Library/Logs/CapsLock-Pro/window.log`。
本次升级同时修改了调用参数，需要运行 `./macOS/update.sh`，或编译后重新导入规则。

### 跨屏行为

默认使用的 Swift 版本见 `macOS/src/move-window-display.swift`，主要行为如下。
旧的 `macOS/move-window-to-display.applescript` 保留供参考，不包含本次 Swift 修复。

- 跨屏时保持窗口原尺寸；只有目标屏幕放不下时才会等比缩小，不会主动放大小窗口；
- 尽量保持窗口在屏幕中的相对位置，并自动校正到菜单栏和 Dock 之外的可视区域；
- 已铺满当前屏幕可用区域的窗口，跨屏后会尝试重新铺满目标屏幕；如果应用限制尺寸而无法铺满，只要窗口中心已进入目标屏幕，就保留实际大小，不会移回原屏幕；
- 最大化按窗口几何尺寸识别。应用自身仅放大到内容大小、没有铺满屏幕的 Zoom 窗口，按普通窗口处理；
- 只会使用屏幕的可视区域，不会压到菜单栏和 Dock；
- Karabiner 规则调用 `~/OneDrive/bin/move-window-display`，该文件需要由 Swift 源码预先编译；
- 首次使用需要授权：**系统设置 → 隐私与安全性 → 辅助功能**，打开 `karabiner_grabber`（必要时也添加 `~/OneDrive/bin/move-window-display`）；
- Swift 版本遇到原生全屏窗口时，会自动退出全屏、移动到目标显示器，然后在目标显示器恢复全屏；如果应用或 macOS 拒绝切换，会响一声提示音。
- 启动器会记录当时的进程 ID 和窗口 ID；后台接手前焦点已变化则忽略这次按键。若无法取得窗口 ID，会停止操作。接手后始终操作同一窗口，原生全屏退出后的普通窗口位置和尺寸用于失败回滚。

### macOS 回归检查

在 macOS 上运行 `python3 macOS/tests/test_macos.py`，检查编译、跨屏尺寸计算、
后台进程隔离、操作互斥、手动亮度调节与浮层、自定义目录安装及旧服务清理。
测试仅操作临时文件和测试进程，不修改现用 Karabiner 配置、不注册真实后台服务，
也不移动真实窗口或修改真实显示器亮度。
