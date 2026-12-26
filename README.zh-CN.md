# MinimalAD for macOS — 轻量级原生性能监控、截图标注与录屏工具 (v1.1)

[English](README.md) | **简体中文**

**MinimalAD for macOS** 是 [MinimalAD](https://github.com/xyufr/MinimalAD)（**v1.0.11**）的原生 macOS 版本，基于 **Rust + AppKit + Core Graphics + Mach/IOKit/ScreenCaptureKit/AVFoundation/Vision/Security** 开发，聚焦于 **系统实时性能监控**、**截图标注与滚动长截屏**、**系统录屏**、**开机启动项管理**、**系统垃圾安全清理** 与 **硬盘空间分析**。

![MinimalAD for macOS 界面预览](docs/images/performance.png)

- **零膨胀、原生轻量**：无 Electron、无 WebView、无第三方依赖、无广告，所有数据仅保留在本机。
- **菜单栏实时性能监控（Menu Bar / Floating HUD）**：
  - 原生调用 Mach `host_processor_info` / `host_statistics64`、IOKit (`IOAccelerator` / `IOBlockStorageDriver`)、`sysctl NET_RT_IFLIST2`（64 位网卡计数器）与 `libproc`（`proc_pid_rusage`），**零子进程调用**、无需管理员权限。
  - 支持 **6 类真实系统指标**：`CPU`（总占用 + 各核心）、`RAM`、`GPU`、`SSD`（读写速率）、`NET`（上传/下载速率）、`APP`（自身占用）。
  - 支持 **Compact / Standard / Graph** 三种显示模式与 **菜单栏实时条 / 可拖动浮动 HUD / 仅图标** 三种位置模式；点击展开详细面板（带旋转图钉固定按钮与关闭按钮）查看多级历史曲线（`60s` / `5m` / `30m` / `24h`）、各核心进度条、Top 10 进程排名（CPU / RAM / Disk I/O，自动标注 `[DEV]`）、高 CPU 告警与 CSV 导出。
- **截图、标注、遮挡、OCR 与滚动长截屏**：
  - 全局快捷键（默认 `⌥⌘A`，可自定义为 `F1`–`F20` 或 `⌘/⌥/⌃` 组合键），支持**按快捷键时自动预选当前活动窗口（可在「截图和录屏」中开关）**、自定义**保存目录（默认桌面）**、**自动记住上次标注工具选项**，以及 `ScreenCaptureKit` 多屏 Retina 截取。
  - **标注与隐私遮挡**：矩形/椭圆（`Shift` 正方形/正圆）、箭头/直线/折线箭头（`Shift` 45° 吸附）、画笔、荧光笔、**7 种马赛克/模糊/实心遮挡模式（画笔马赛克、矩形/椭圆马赛克、实心黑块、柔化模糊、纯色矩形/椭圆，3 档细/中/粗强度）**、行内文字、可撤销橡皮擦、**取色器（15×15 放大镜，单击复制 `#RRGGBB`）**。
  - **识别文字（OCR，`⌘T`）**：基于 Apple **Vision** 框架本地高精度识别多语言文字，支持中/英/法/日/韩等语言与 CJK 空格自动清理，结果可直接编辑并一键复制。
  - **滚动长截屏（Scrolling Screenshot）**：选中可滚动区域后自动/手动向下滚动实时拼接长图（支持固定顶栏/底栏、**悬浮横幅与内容变化识别**、下边缘手柄拖动微调、预览与导出为 **PNG / JPEG / BMP / 无损多页 A4 PDF**）。
  - **钉在屏幕上（Pin）**：置顶浮动、拖动移动、滚轮以鼠标为中心缩放（`0.2x`–`5x`）、`⌘C`/`⌘S`、双击或 `Esc` 关闭。
- **录屏（MP4）**：
  - 按 `⌥⌘R`（可在「截图和录屏」中修改，提供 `⌃F1` 预设），点击主界面“截图”旁的“录屏”，或通过菜单栏右键菜单，拖动选择录制区域或单击选择整个显示器。
  - 点击“开始”前可拖动蓝色边框的边/角调整大小、拖动中央圆形手柄移动区域，窗口下方程序仍可正常操作；点击“开始”（或再按 `⌥⌘R`）开始录制，录制中可暂停/继续、静音或停止（再按 `⌥⌘R`），控制条与红框不会出现在视频中。
  - 基于原生 **ScreenCaptureKit + AVFoundation** 录制 **H.264 + AAC** MP4（最高 30 fps，包含系统音频与鼠标指针、不含麦克风），直接保存到所选目录（默认桌面）并在访达中选中；点击“取消”或按 `Esc` 会结束录制并将视频移入**废纸篓**。
  - 内置可切换鼠标演示特效（跨次记忆）：**彩色光圈与点击波纹**（左键红、右键蓝）、**点击位置平滑局部放大镜**（无彩色），或关闭特效；超过 4096 × 2304 像素的区域会按比例缩小。
- **开机启动项 & 系统垃圾清理**：
  - **启动项**：扫描用户与系统 `LaunchAgents` / `LaunchDaemons`，原生通过 `Security.framework` 验证代码签名、标注提示事实、一键在访达中显示，并可安全启用/禁用当前用户启动项（不删除 plist）；所有用户共用的启动项每次都由 macOS 要求输入管理员密码。
  - **垃圾清理**：只读扫描用户临时文件、应用缓存、旧日志、崩溃报告、Xcode DerivedData 与废纸篓；严格保留 24 小时内文件、整体保留活跃目录、不跟随符号链接，确认后再清理。
  - **硬盘空间**：参考 DuckDisk 的双栏原生硬盘空间分析器，基于 POSIX 多线程扫描（兼容 APFS、自动排除重复挂载卷与硬链接去重），提供磁盘容量条、可排序可展开目录树、大文件列表与文件详情页（带返回列表与目录树定位）、文件类型占比统计，矩形树图，以及单条/批量移到废纸篓或永久删除。
- **三种主题、三语界面 & 内置更新检查**：支持 **浅色（Light） / 暖阳（Sunny） / 深色（Dark）** 主题，**English / 简体中文 / Français** 三语即时切换，以及 GitHub Releases 版本检查。

---

## 安装与首次打开

从 [GitHub Releases](https://github.com/xyufr/MinimalAD-mac/releases) 下载 `MinimalAD-mac-arm64.dmg`（仅支持 Apple 芯片，macOS 14 或更高版本） 并打开，将 **MinimalAD.app** 拖入 **应用程序（Applications）** 文件夹。

### 下载的应用首次打开

第一次打开时，macOS 会提示“Apple 无法验证“MinimalAD”是否包含恶意软件”。这是因为应用仅做了 ad-hoc 签名、未经 Apple 公证，并非应用有问题。请点 **完成**（不要点“移到废纸篓”），然后：

1. 打开 **系统设置 › 隐私与安全性**，向下滚动到 **安全性**。
2. 在“已阻止使用“MinimalAD”，以保护 Mac”一行点 **仍要打开**。
3. 输入密码（或使用触控 ID），在随后的对话框中点 **打开**。之后即可正常双击启动。

> 也可以在终端执行 `xattr -dr com.apple.quarantine /Applications/MinimalAD.app` 移除下载隔离标记。

### 截图与权限提示

- 首次使用截图功能时，需要在 **系统设置 › 隐私与安全性 › 录屏与系统录音** 中开启 **MinimalAD**，然后重启 MinimalAD 生效（自动滚动长截屏还需可选开启 **辅助功能** 权限）。
- 由于发布包采用 ad-hoc 签名，升级覆盖新版本后若截图再次提示权限，请在 **录屏与系统录音** 中选中旧的 **MinimalAD** 点左下角 `−` 移除后重新开启（或在终端执行 `tccutil reset ScreenCapture com.xyufr.MinimalAD` 后重新授权），并确保只从 `/Applications/MinimalAD.app` 启动。

---

## 构建与运行

1.1 版使用 Rust 编写。需要 **Apple 芯片的 Mac**、**macOS 14 或更高版本**、最新稳定版 Rust 以及 Xcode 命令行工具。

```bash
cargo test --workspace                 # 全部测试；各页面的截图会生成在 target/ui
./scripts/build.sh                     # 为本机生成 target/package/<架构>/MinimalAD.app
./scripts/package.sh                   # 生成 Apple 芯片版的 DMG 与 ZIP 及 SHA-256
./scripts/benchmark.sh                 # 性能测量；若有 Swift 版则同时对比
```

设置 `SIGN_IDENTITY="Developer ID Application: …"` 可正式签名，再设置 `NOTARY_PROFILE=…` 会提交 Apple 公证。
否则应用仅为 ad-hoc 签名、**未经公证**，首次打开方式见上文。

更多文档：[架构](ARCHITECTURE.md) · [性能](PERFORMANCE.md) · [迁移](MIGRATION.md) · [更新日志](CHANGELOG.md) ·
[安全审计](docs/SECURITY.md) · [测试报告](docs/TESTING.md)

Swift 版（1.0.11）仍保留在 `Sources/`，用 `./scripts/build-app.sh` 构建。
