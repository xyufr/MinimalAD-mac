# MinimalAD for macOS — 轻量级原生性能监控与截图标注工具

[English](README.md) | **简体中文**

**MinimalAD for macOS** 是 [MinimalAD](https://github.com/xyufr/MinimalAD) 的原生 macOS 版本，基于 **Swift 6 + AppKit + SwiftUI + Darwin/Mach/IOKit/ScreenCaptureKit** 开发，聚焦于 **系统实时性能监控** 与 **截图、标注、取色和钉图** 两大核心能力。

- **零膨胀、原生轻量**：无 Electron、无 WebView、无第三方依赖、无广告，所有数据仅保留在本机。
- **菜单栏实时性能监控（Menu Bar / Floating HUD）**：
  - 原生调用 Mach `host_processor_info` / `host_statistics64`、IOKit (`IOAccelerator` / `IOBlockStorageDriver`)、`sysctl NET_RT_IFLIST2`（64 位物理网卡计数器）与 `libproc` (`proc_pid_rusage`)，**零子进程调用**、无需管理员权限。
  - 支持 **6 类真实系统指标**：`CPU`（总占用 + 各逻辑核心）、`RAM`（内存占用与 GB）、`GPU`（Apple Silicon / Intel 使用率与显存）、`SSD`（读写速率）、`NET`（上传/下载速率）、`APP`（MinimalAD 自身占用）。
  - 支持 **Compact（紧凑数字）** / **Standard（数字与进度条）** / **Graph（数字与实时微型曲线）** 三种显示模式，支持 **菜单栏实时条** / **桌面浮动 HUD 窗口（可拖动）** / **仅图标** 三种位置模式。
  - **点击展开详细面板**：展示 CPU 各核心进度条、CPU / RAM / GPU 实时历史曲线（支持 `60s` / `5m` / `30m` / `24h` 多级环形缓冲）、SSD/网络速率、Top 10 进程排名（CPU / RAM / Disk I/O，自动标注 `[DEV]` 开发工具进程）、固定面板（Pin）与活动监视器快捷入口。
  - 支持自定义刷新频率（`500ms`–`5000ms`）、指标显隐与顺序、字号与间距、四档阈值颜色、高 CPU 告警通知与日志记录、历史数据 CSV 导出及系统休眠/息屏自动暂停采样。
- **截图、标注、取色与钉图**：
  - 支持全局快捷键（默认 `⌥⌘A`，可在设置中自定义为 `F1`–`F20` 或 `⌘/⌥/⌃` 组合键），或通过菜单栏右键菜单 / 主窗口按钮触发。
  - 基于 **ScreenCaptureKit** 支持 Retina 原生分辨率与多显示器冻结截取。
  - 完整标注工具栏：**矩形/椭圆**（按 `Shift` 绘制正方形/正圆）、**箭头/直线/折线箭头**（按 `Shift` 45° 吸附）、**画笔**、**荧光笔**、**不可逆区块马赛克**、**文字**、**橡皮擦**（可撤销还原原图）以及 **取色器（15×15 像素放大镜，单击复制 `#RRGGBB`）**。
  - 支持 **撤销/重做（`⌘Z` / `⇧⌘Z`）**、**8 控制点选区缩放与拖动**、**复制（`Enter` / `⌘C` / 双击选区）**、**保存 PNG/JPEG/BMP（`⌘S`）** 以及 **钉在屏幕上（Pin）**（置顶浮动、拖动移动、滚轮以鼠标为中心缩放 `0.2x`–`5x`、双击或 `Esc` 关闭）。
- **三种界面主题 & 双语切换**：内置与 Windows 版一致的 **浅色（Light）** / **暖阳（Sunny）** / **深色（Dark）** 三种主题及 **简体中文 / English** 实时切换。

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

> **提示**：首次使用截图功能时，macOS 会请求「屏幕录制（Screen Recording）」权限，请在「系统设置 → 隐私与安全性 → 录屏与系统录音」中允许 `MinimalAD`。

## 命令行参数

- `--minimized`：启动后静默运行在菜单栏，不自动打开设置窗口。
