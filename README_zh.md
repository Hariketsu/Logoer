# 
<p align="center">
<img src="./Logoer/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="200" height="200" />
<h1 align="center">Logoer（修复版 Fork）</h1>
<h3 align="center">更换 macOS 菜单栏苹果 Logo 样式的小工具<br>基于 <a href="https://github.com/lihaoyun6/Logoer">lihaoyun6/Logoer</a> 的 macOS 14+/27 修复分支<br><a href="./README.md">[English Version]</a></h3>
</p>

## 运行截图
<p align="center">
<img alt="Logoer Screenshots" src="./img/preview.png" width="410"/>
<br>
<img alt="Logoer Screenshots2" src="./img/preview2.png" width="410"/>
</p>

## 安装与使用
### 系统版本要求:
- macOS 14.0 及更高版本

### 本 Fork 改动（v0.2.3）:
- 移除定时 `fork` `/usr/sbin/screencapture` 子进程，改为进程内 `ScreenCaptureKit`（`SCScreenshotManager`）事件驱动采样（唤醒、切 Space、切深浅色、屏幕变更与切应用防抖）。
- 移除每 0.5 秒 `CGWindowListCopyWindowInfo` 全屏轮询，改用 `CGSCopyManagedDisplaySpaces` 事件驱动检测。
- 修复 `InternalBattery.swift` 误调 `IOServiceClose` 导致的 `EXC_GUARD` 报错，且仅在电量指示器样式下通过 `IOPSNotificationCreateRunLoopSource` 监听电源状态。
- 复用每屏覆盖窗口并缓存前台 App 图标，使用 `sysctlbyname` 替代 `/usr/sbin/system_profiler`。

### 安装:
在 [Releases](../../releases/latest) 按架构下载 `arm64`（Apple Silicon）或 `x86_64`（Intel）压缩包，解压后拖入 `/Applications`。由于采用 ad-hoc 签名，首次打开若被 macOS Gatekeeper 拦截，执行以下命令即可：

```bash
xattr -cr /Applications/Logoer.app
```

## 赞助
<img src="./img/donate.png" width="350"/>
