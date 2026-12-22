# ScreenCoreSwipe

屏幕底部上滑 → 把当前全屏 App 交给 ScreenCore 的「全屏转分屏」入口，由 **ScreenCoreDock** 把它收成侧贴浮窗。

本插件**只做手势触发器**：不 dock、不改布局、不碰 ScreenCore 的浮窗管理。

---

## 调用的是哪个方法

ScreenCore 2.0.5（arm64e 切片）：

| 地址 | 方法 |
|---|---|
| `0x48eb8` | `-[SCFloatingSceneManager sc_openFrontmostApplicationAsSplitFromSourceRect:]`（本插件调用它） |
| `0x113a4` | `_SCFullscreenToSplitToolPerform`（ARC 里「全屏转ScreenCore分屏」的系统工具，内部也走同一个方法） |

`0x48eb8` 的实现很短：`isMainThread` → 取 `sceneDriver.sc_frontmostApplicationBundleIdentifier` → 有值就继续建窗口。

ScreenCoreDock 把 hook 挂在这个方法上，所以**只要调用它，落地就自动是侧贴**，本插件不需要知道 dock 的任何细节。

## 实现方式（照抄 gracesplit）

`Voring/gracesplit` 的底部上滑做法是"借系统 Home 手势、在收尾时改掉去向"，本插件原样照搬：

| Hook 目标 | 本插件的行为 |
|---|---|
| `SBFluidSwitcherGestureManager` `-_shouldBeginBottomEdgePanGesture:` | 透传，只记录系统是否接受这次手势 |
| `-_handleSwitcherPanGestureBegan:` | 记录起点、屏高；判定是否介入 |
| `-_handleSwitcherPanGestureChanged:` | 用 `translation.y` 算上滑距离，越阈值给触感 |
| `-_handleSwitcherPanGestureEnded:` | 先跑原实现收尾，再触发 |
| `SBHomeGestureSwitcherModifier` `-_inMultitaskingForLocation:translation:` | 接管中返回 `NO`，不让系统进多任务 |
| `-_responseForSBEventGestureEndWithEvent:finalDestination:` | 透传（gracesplit 也是透传） |
| `-_responseForActivatingFinalDestination:` | 接管中 `destination == 3` 改成 `4`，不让 App 抢回全屏 |

与 gracesplit 的两点差异（都是有意的）：

1. **动作换成 ScreenCore 的开窗入口**，不是自己建浮窗；
2. **上滑距离用 `translation.y`**，不换算 `fixedCoordinateSpace` 再乘宿主逆矩阵。底部边缘 pan 的起点本来就在屏幕底边，`translation.y` 与"离底边的绝对抬升"等价，但横竖屏都成立，少一层变换就少一类坐标 bug。

## 触发条件

全部满足才动作：

- `Enabled` = YES，且 ScreenCore 已加载（`SCFloatingSceneManager` 存在）
- `IgnoreWhenFloatExists` = YES 时，当前没有 `activeSession`（已有浮窗就放行给系统）
- 上滑距离 ≥ `max(MinLiftPercent × 屏高, MinLiftPoints)`
- 横向漂移 ≤ `MaxDriftPoints`
- 松手时仍 ≥ 阈值的 85%（回弹宽容），否则取消

越过阈值：一次触感（`AudioServicesPlaySystemSound(1519)`）。松手：调 `sc_openFrontmostApplicationAsSplitFromSourceRect:`，源矩形取触点 ±2pt。

## 可调参数

`/var/mobile/Library/Preferences/com.voring.screencoreswipe.plist`，**改完立即生效，不用 respring**（每次手势都重新读）。

| 键 | 类型 | 默认 | 说明 |
|---|---|---|---|
| `Enabled` | BOOL | YES | 总开关 |
| `ProbeOnly` | BOOL | NO | 只打日志，不调用 ScreenCore（探针模式） |
| `MinLiftPercent` | Real | 0.70 | 触发所需上滑比例（占当前屏高） |
| `EndTolerance` | Real | 1.00 | 松手复核比例，1.0 = 松手时仍须达到完整阈值 |
| `MinLiftPoints` | REAL | 200 | 触发所需上滑 pt，与上例取较大者 |
| `MaxDriftPoints` | Real | 60 | 允许的横向漂移 |
| `TriggerOnCross` | BOOL | NO | YES = 越阈值立刻触发，不等松手（用来对比手感） |
| `IgnoreWhenFloatExists` | BOOL | YES | 已有浮窗时不介入 |
| `HapticEnabled` | BOOL | YES | 越阈值触感 |
| `LogVerbose` | BOOL | YES | 记录每次手势的原始数值 |

改法：

```bash
# 设备上
plutil -replace ProbeOnly -bool YES /var/mobile/Library/Preferences/com.voring.screencoreswipe.plist
```

## 日志

`/var/mobile/Library/Logs/ScreenCoreSwipe.log`（不可写时退到 `/tmp/ScreenCoreSwipe.log`）。

启动时先看三行探针结果：

```
v0.1.1 loaded in SpringBoard (enabled=1 probeOnly=0)
probe SBFluidSwitcherGestureManager: began=1 changed=1 ended=1 shouldBegin=1
probe SBHomeGestureSwitcherModifier: inMultitasking=1 eventEnd=1 activating=1
hooks installed: pan(3) shouldBegin=1 modifier(inMT=1 end=1 activating=1)
```

任何一行 `=0`，就说明该系统版本的选择子对不上，此时插件**不装 hook，系统上滑完全不受影响**（fail-closed）。

一次成功的上滑应该长这样：

```
pan began point=196,842 hostH=852
tracking lift=88/255 drift=3
crossed: lift=257 need=255 (30.2% of hostH) drift=4
fire(onRelease): hostH=852 need=255 drift=4 duration=0.412s probeOnly=0
open attempt=0 ok=1 source={{194, 300}, {4, 4}}
```

`ok=0` 说明那一刻 `sc_frontmostApplicationBundleIdentifier` 取不到（App 已被提成卡片）。这时改 `TriggerOnCross=YES` 试"越阈值即触发"（此时 App 还是前台），两版都不用重新编译。

## 构建

与 ScreenCoreDock 完全一致的配置（`Makefile` 里 `TARGET = iphone:clang:16.5:15.0`、`ARCHS = arm64 arm64e`、`INSTALL_TARGET_PROCESSES = SpringBoard`）：

```bash
export THEOS=/opt/theos
export THEOS_PACKAGE_SCHEME=roothide
make clean && make package FINALPACKAGE=1
```

CI（`.github/workflows/build.yml`）与 ScreenCoreDock 同构：`macos-15` runner、克隆 roothide theos、装 `iPhoneOS16.5.sdk`、`make package`、上传 artifact，并在 `main`/`v*` 上自动发 Release。

## 依赖

- `mobilesubstrate`
- `com.susudear.screencore`（提供 `SCFloatingSceneManager`）
- `com.voring.screencoredock`（负责把新 session 贴边；缺它时只会得到居中浮窗）

## 已知限制

1. **松手时前台 App 可能已取不到**：`sc_openFrontmost...` 内部靠 `sc_frontmostApplicationBundleIdentifier`，上滑收尾阶段 App 正在变成卡片。已内置 3 次重试（间隔 120ms）与 `TriggerOnCross` 备选时机，但最终要看真机日志。
2. **按 bundleId 开窗的接口没用**：`sc_openSplitForBundleIdentifier:presentationSourceRect:` 这段反汇编显示它实际还吃 `x3`/`x4` 两个参数（不止两个），ABI 不确定，不敢传；等真机日志证明有必要再逆准确。
3. **横屏**：`translation.y` 在横屏同样成立，但系统在横屏的上滑手势行为本身和竖屏不同，未验证。
4. **不处理"上滑关闭浮窗"**：那是 ScreenCore 原生 `splitBottomSwipeUpCloseEnabled` 的地盘，本插件在 `activeSession` 非空时直接放行。
