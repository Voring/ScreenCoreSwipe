# ScreenCoreSwipe v0.1.3

## 版本号

- 包名：`com.voring.screencoreswipe`
- 版本：`0.1.3`

## 本版：触发高度回到 50% 屏高

- `MinLiftPercent` 默认 `0.70` → `0.50`：iPhone 14 Pro 竖屏阈值从约 596pt 降到约 426pt，手指滑到屏幕中部即触发。
- 判定逻辑与 0.1.2 完全一致（阈值、漂移、松手复核都未改动），只换默认值；仍可用 plist 覆盖。

# ScreenCoreSwipe v0.1.2

## 版本号

- 包名：`com.voring.screencoreswipe`
- 版本：`0.1.2`

## 本版：触发高度改为 70% 屏高

- `MinLiftPercent` 默认从 `0.30` 改为 `0.70`：从屏幕底边上滑到 **屏高的 70%**（iPhone 14 Pro 竖屏约 596pt）才判定触发。
- 新增 `EndTolerance`，默认 `1.00`：松手复核不再打 25% 折扣，松手瞬间仍须达到完整阈值，否则视为回落取消。
- 越阈值时的那次触感（`HapticEnabled`）相应移到 70% 处。

## 判定顺序

1. Began 记起点、屏高；已有浮窗且 `IgnoreWhenFloatExists=YES` 时完全不介入。
2. Changed 时 `lift = 屏高 - 触点 y`，达到 `max(0.70×屏高, 200pt)` 且横向漂移 ≤ `MaxDriftPoints`(60) → 记 crossed 并给一次触感。
3. Ended 时复核 `lift >= 阈值 × EndTolerance`（默认 1.0）且漂移 ≤ 120 → 调 ScreenCore，`FireBeforeEnd=YES` 时在系统收尾前触发。

# ScreenCoreSwipe v0.1.1

## 版本号

- 包名：`com.voring.screencoreswipe`
- 版本：`0.1.1`
- 依赖：`mobilesubstrate, com.susudear.screencore, com.voring.screencoredock`
- 架构：`iphoneos-arm64`（编译 arm64 + arm64e）
- 打包方案：`roothide`

## 0.1.1 修什么

0.1.0 真机现象：上滑到阈值有一次触感（手势 hook、阈值判定都正常），但**什么都没发生**。失败点只在最后那一次调用。改了三处：

### 1. 换主路径：直接调 ScreenCore 导出的 C 入口

```
void _SCFullscreenToSplitToolPerform(CGRect rect)     // 导出符号，arm64e 实际入口 0x11c88
```

这是 ARC 菜单「全屏转 ScreenCore 分屏」点下去走的那条函数，`dlsym(RTLD_DEFAULT, ...)` 直接拿到，**不需要任何单例**。原来的写法必须先 `+[SCFloatingSceneManager sc_sharedManager]` 取到 manager 才调，而这个类方法我从未静态验证过存在——取不到就静默放弃了。

现在：`tool` 优先，取不到才退回 `-[SCFloatingSceneManager sc_openFrontmostApplicationAsSplitFromSourceRect:]`；四个常见单例选择子（`sc_sharedManager` / `sharedManager` / `sharedInstance` / `defaultManager`）轮询，命中哪个写日志。

### 2. 时序改到系统收尾之前

`FireBeforeEnd`（默认 YES）：在 `orig_panEnded` **之前**触发。

原因：`sc_openFrontmost...` 的实现第一步就是取 `sceneDriver.sc_frontmostApplicationBundleIdentifier`，有值才建窗。系统收尾之后前台已经变成卡片 / 桌面，这里就取到 nil，必然不建窗。

### 3. 松手宽容从 85% 放到 75%，并加结果校验

调用后 0.4s 复查 `activeSession`，没有就重试（最多 3 次），日志写明每次的 `tool/manager/session/frontmost` 四要素和源矩形。

## 触发条件

`Enabled` + ScreenCore 已加载 + 无 `activeSession` + 上滑 ≥ `max(30% 屏高, 200pt)` + 横向漂移 ≤ 60pt，松手时仍 ≥ 阈值 75%。

越阈值给一次触感，回落取消。源矩形取触点 ±2pt。

## 可调参数

`/var/mobile/Library/Preferences/com.voring.screencoreswipe.plist`，改完立即生效、不用重装。

| 键 | 默认 | 说明 |
| --- | --- | --- |
| `Enabled` | YES | 总开关 |
| `MinLiftPercent` | 0.30 | 上滑距离占当前屏高比例 |
| `MinLiftPoints` | 200 | 上滑距离 pt 下限，与上例取大者 |
| `MaxDriftPoints` | 60 | 横向漂移上限 |
| `TriggerOnCross` | NO | YES = 越阈值立刻触发，不等松手 |
| `FireBeforeEnd` | YES | 系统收尾前调用（App 仍是前台） |
| `ProbeOnly` | NO | 只打日志不调用 |
| `IgnoreWhenFloatExists` | YES | 已有浮窗时不介入 |
| `HapticEnabled` | YES | 越阈值触感 |
| `LogVerbose` | YES | 记录每次手势原始数值 |

## 探针与失败保护

启动时把选择子探测结果写进 `/var/mobile/Library/Logs/ScreenCoreSwipe.log`（不可写退 `/tmp/`）；关键方法缺失就**一个 hook 都不装**，系统上滑保持原样。

## 若仍不生效

日志里看这两行就够定位：

- `open attempt=0: tool=? manager=? session=? frontmost=?` —— `frontmost=(nil)` 说明时序还是晚，把 `TriggerOnCross` 改 YES（越过阈值即触发，手势还在进行中）。
- `verify: 三次都没有 session` —— 入口都在，但 ScreenCore 在这个场景拒绝建窗（例如它认为当前不该开分屏）。
