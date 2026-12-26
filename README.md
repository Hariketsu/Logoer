# 
<p align="center">
<img src="./Logoer/Assets.xcassets/AppIcon.appiconset/icon_128x128@2x.png" width="200" height="200" />
<h1 align="center">Logoer (Maintained Fork)</h1>
<h3 align="center">Change the style of the Apple logo in macOS menu bar<br>Fork of <a href="https://github.com/lihaoyun6/Logoer">lihaoyun6/Logoer</a> with macOS 14+/27 fixes<br><a href="./README_zh.md">[中文版本]</a></h3> 
</p>

## Screenshots
<p align="center">
<img alt="Logoer Screenshots" src="./img/preview.png" width="410"/>
<br>
<img alt="Logoer Screenshots2" src="./img/preview2.png" width="410"/>
</p>

## Installation and Usage
### System Requirements:
- macOS 14.0 and Later

### Fork Changes (v0.2.3):
- Replaced periodic `/usr/sbin/screencapture` subprocess polling with in-process `ScreenCaptureKit` (`SCScreenshotManager`) triggered on workspace, display, appearance, and app-switch events.
- Replaced 0.5s `CGWindowListCopyWindowInfo` polling with event-driven `CGSCopyManagedDisplaySpaces` full-screen detection.
- Fixed `IOServiceClose` `EXC_GUARD` errors in `InternalBattery.swift` and switched battery updates to `IOPSNotificationCreateRunLoopSource` only when battery style is active.
- Reused per-display overlay windows across app switches, cached frontmost app icons, and replaced `/usr/sbin/system_profiler` with `sysctlbyname`.

### Installation:
Download the `arm64` or `x86_64` archive from [Releases](../../releases/latest), move `Logoer.app` into `/Applications`, and clear the quarantine attribute if macOS Gatekeeper blocks launch (ad-hoc signed):

```bash
xattr -cr /Applications/Logoer.app
```

## Donate
<img src="./img/donate.png" width="350"/>
