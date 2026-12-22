# ScreenCoreSwipe v0.1.0

## 版本号

- 包名：`com.voring.screencoreswipe`
- 版本：`0.1.0`
- 依赖：`mobilesubstrate, com.susudear.screencore, com.voring.screencoredock`
- 架构：`iphoneos-arm64`（编译 arm64 + arm64e）
- 打包方案：`roothide`

## 本版：底部上滑 → ScreenCore 侧贴

新增一个手势触发器：屏幕底边上滑，松手后调用 ScreenCore 的「全屏转分屏」入口，由 ScreenCoreDock 把它收成侧贴浮窗。

### 实现

照抄 gracesplit（`Voring/gracesplit`）的底部上滑做法——借系统 Home 手势，在收尾时改掉去向，不自己造识别器：

- `SBFluidSwitcherGestureManager`：`-_shouldBeginBottomEdgePanGesture:`、`-_handleSwitcherPanGestureBegan:`、`Changed:`、`Ended:`
- `SBHomeGestureSwitcherModifier`：`-_inMultitaskingForLocation:translation:`（接管中返回 NO）、`-_responseForSBEventGestureEndWithEvent:finalDestination:`（透传）、`-_responseForActivatingFinalDestination:`（接管中 3 → 4）

唯一的动作差异：不建自己的浮窗，改成调用

```
-[SCFloatingSceneManager sc_openFrontmostApplicationAsSplitFromSourceRect:]
```

（ScreenCore 2.0.5 arm64e `0x48eb8`；ARC 的系统工具 `_SCFullscreenToSplitToolPerform` 也是走它。）

### 触发条件

`Enabled` + ScreenCore 已加载 + 无 `activeSession` + 上滑 ≥ `max(30% 屏高, 200pt)` + 横向漂移 ≤ 60pt，松手时仍 ≥ 阈值 85%。

越阈值给一次触感，回落取消。源矩形取触点 ±2pt。

### 可调参数

`/var/mobile/Library/Preferences/com.voring.screencoreswipe.plist`，改完立即生效。

`Enabled` / `ProbeOnly` / `MinLiftPercent`(0.30) / `MinLiftPoints`(200) / `MaxDriftPoints`(60) / `TriggerOnCross`(NO) / `IgnoreWhenFloatExists`(YES) / `HapticEnabled`(YES) / `LogVerbose`(YES)

### 探针与失败保护

启动时把 7 个选择子的探测结果写进 `/var/mobile/Library/Logs/ScreenCoreSwipe.log`；关键方法缺失就**一个 hook 都不装**，系统上滑保持原样（fail-closed）。

### 待真机确认

1. 松手时 `sc_frontmostApplicationBundleIdentifier` 是否还有值（日志里 `open attempt=0 ok=?`）。取不到就改 `TriggerOnCross=YES`。
2. `SBHomeGestureSwitcherModifier` 的三个方法在 16.4.1 是否都存在。
3. 触发瞬间是否会先闪一下桌面。
