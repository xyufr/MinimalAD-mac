# MinimalAD for macOS — 轻量级原生性能监控与截图标注工具 (v1.0.5)

[English](README.md) | **简体中文**

**MinimalAD for macOS** 是 [MinimalAD](https://github.com/xyufr/MinimalAD)（已对齐至 **v1.0.5**）的原生 macOS 版本，基于 **Swift 6 + AppKit + SwiftUI + Darwin/Mach/IOKit/ScreenCaptureKit/Vision** 开发，聚焦于 **系统实时性能监控** 与 **截图、标注、马赛克/模糊/遮挡、OCR 识别文字、滚动长截屏与钉图**。

- **零膨胀、原生轻量**：无 Electron、无 WebView、无第三方依赖、无广告，所有数据仅保留在本机。
- **菜单栏实时性能监控（Menu Bar / Floating HUD）**：
  - 原生调用 Mach `host_processor_info` / `host_statistics64`、IOKit (`IOAccelerator` / `IOBlockStorageDriver`)、`sysctl NET_RT_IFLIST2`（64 位网卡计数器）与 `libproc`（`proc_pid_rusage`），**零子进程调用**、无需管理员权限。
  - 支持 **6 类真实系统指标**：`CPU`（总占用 + 各核心）、`RAM`、`GPU`、`SSD`（读写速率）、`NET`（上传/下载速率）、`APP`（自身占用）。
  - 支持 **Compact / Standard / Graph** 三种显示模式与 **菜单栏实时条 / 可拖动浮动 HUD / 仅图标** 三种位置模式；点击展开详细面板查看多级历史曲线（`60s` / `5m` / `30m` / `24h`）、各核心进度条、Top 10 进程排名（CPU / RAM / Disk I/O，自动标注 `[DEV]`）、高 CPU 告警与 CSV 导出。
- **截图、标注、遮挡、OCR 与滚动长截屏**：
  - 全局快捷键（默认 `⌥⌘A`，可自定义为 `F1`–`F20` 或 `⌘/⌥/⌃` 组合键）+ `ScreenCaptureKit` 多屏 Retina 截取。
  - **标注与隐私遮挡**：矩形/椭圆（`Shift` 正方形/正圆）、箭头/直线/折线箭头（`Shift` 45° 吸附）、画笔、荧光笔、**7 种马赛克/模糊/实心遮挡模式（画笔马赛克、矩形/椭圆马赛克、实心黑块、柔化模糊、纯色矩形/椭圆，3 档细/中/粗强度）**、行内文字、可撤销橡皮擦、**取色器（15×15 放大镜，单击复制 `#RRGGBB`）**。
  - **识别文字（OCR，`⌘T`）**：基于 Apple **Vision** 框架本地高精度识别多语言文字，支持中/英/法/日/韩等语言与 CJK 空格自动清理，结果可直接编辑并一键复制。
  - **滚动长截屏（Scrolling Screenshot）**：选中可滚动区域后自动/手动向下滚动实时拼接长图（支持固定顶栏/底栏检测、下边缘手柄拖动微调、预览与导出为 **PNG / JPEG / BMP / 无损多页 A4 PDF**）。
  - **钉在屏幕上（Pin）**：置顶浮动、拖动移动、滚轮以鼠标为中心缩放（`0.2x`–`5x`）、`⌘C`/`⌘S`、双击或 `Esc` 关闭。
- **三种主题、三语界面 & 内置更新检查**：支持 **浅色（Light） / 暖阳（Sunny） / 深色（Dark）** 主题，**English / 简体中文 / Français** 三语即时切换，以及 GitHub Releases 版本检查。

---

## 构建与运行

系统要求：**macOS 14 (Sonoma) 或更高版本**，Xcode 16+ / Swift 6。

```bash
# 运行单元测试
swift test

# 一键构建并打包 dist/MinimalAD.app
chmod +x scripts/build-app.sh
./scripts/build-app.sh

# 打开应用
open dist/MinimalAD.app
```
