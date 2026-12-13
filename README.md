你还在苦于线上网课培训审查严格，每十几分钟就要拍自己的大头，一天被硬控在电脑前吗？
不妨来试试这款船新的二合一网课自动套件，解放你的时间！

# PhotoCam-AutoSuite

> **Windows 10 / 11 二合一桌面自动化套件**：**OBS 虚拟摄像头切图服务（PhotoCam）** + **3 特征点弹窗监测与自动点击器（Watcher）**

![Platform](https://img.shields.io/badge/Platform-Windows%2010%2F11%20x64-0078D6?style=flat-square)
![Runtime](https://img.shields.io/badge/Runtime-Python%203.12%20%2B%20PowerShell%205.1-3776AB?style=flat-square)
![License](https://img.shields.io/badge/License-MIT-10B981?style=flat-square)

PhotoCam-AutoSuite 由两个可独立使用的模块组成，也可以通过同一个控制台联动：

### PhotoCam：把本地照片变成摄像头画面

通过 **OBS Virtual Camera** 输出本地图库。可以在控制台选图库、手动切图，也可以用本机 HTTP、UDP 或串口触发切图。只想展示照片时，不必启动窗口监测。

### AutoSuite：监测桌面窗口并执行预设操作

窗口监测模块在代码中叫 **Watcher**。它通过三个取色点识别指定弹窗，可以执行预设命令或点击步骤。只想用监测时，可以取消「启动监测时联动摄像头」，并关闭切图动作；需要联动时，再让 Watcher 在检测到弹窗后通知 PhotoCam 切图。

---

## 核心特性

- **开箱即用，无命令行闪窗**：图形入口 `PhotoCam-AutoSuite.exe` 直接拉起二合一控制台，不弹出黑色 PowerShell 窗口，不修改系统执行策略；发布包内自带独立打包的 `PhotoCam.exe`，终端用户无需安装 Python。
- **OBS 虚拟摄像头平滑推流（`photocam/`）**：
  - 支持.jpg/.jpeg/.png/.bmp/.webp，自然排序、顺序/无放回随机洗牌、可选 `110%～130%` 中心随机缩放。
  - **秒级就绪与有界内存**：先打开虚拟摄像头驱动与控制接口，后台异步加载图库；超过 `cache_size`（默认 16 张）的图库自动启用有界 LRU 缓存与后台预取，切图不黑屏、不卡顿。
  - 支持本机 **HTTP（`127.0.0.1:8765`）**、**UDP** 与 **硬件串口（文本 / 单字节 / 引脚边沿）** 多源触发。
- **防误触、防空点的监测点击引擎（`watcher/`）**：
  - **三层窗口绑定**：支持 `F8` 鼠标拾取与「列表选窗」双击绑定，自动记录录制时窗口尺寸并在尺寸变化时预警、支持一键还原。
  - **含容差3 特征点取色**：支持单点 / `1→2→3` 连续 `F8` 拾取、实时 RGB 色块预览与「立即测试取色」验证是否成功检测弹窗。
  - **闭环防空点状态机**：初次命中 → `1s` 二次确认防闪烁 → 同进程快速执行 PowerShell 动作 → **点击前临门复检**（弹窗已关闭则中止点击）→ 按序点击并可选**鼠标自动归位** → 点击后复检重试。
- **导播台级交互体验**：
  - 记住最近使用的 10 个图库目录（存储在本地 `local_state.json`，不污染仓库配置）。
  - 实时 16:9 原图缩略图预览、四态生命周期指示、已有外部实例自动接管与优雅释放。
  - 点击步骤列表支持双击可视化编辑与「测试定位（仅移鼠标不点击）」。

---

## 工作原理

```text
┌──────────────────────────────┐        HTTP POST /random         ┌──────────────────────────────┐
│   目标窗口 / 网页弹窗出现      │ ──────────────────────────────►  │       PhotoCam.exe           │
│  (3 点相对坐标 GetPixel 命中) │     1s 二次确认 → 触发切图指令     │  (LRU 缓存 + 110~130% 缩放)   │
└──────────────┬───────────────┘                                  └──────────────┬───────────────┘
               │ 临门复检（弹窗仍在才点）                                           │ 1080p @ 30fps
               ▼                                                                 ▼
      依次点击预设按钮坐标                                              OBS Virtual Camera 驱动
  (点击后复检，仍在则闭环重试)                                               (会议/推流软件选用)
```

---

## 快速上手（普通用户）

> 如果你只是想直接使用软件，**不需要下载源码，也无需安装 Python**。

### 1. 准备环境
- **系统**：Windows 10 / 11（64 位）
- **驱动**：本机安装过一次 **[OBS Studio](https://obsproject.com/)**（用于向系统注册 OBS Virtual Camera 驱动；使用时无需保持 OBS 主界面开启，若 OBS 正在推流请先在 OBS 中点击“停止虚拟摄像机”）。

### 2. 下载与运行
1. 前往本仓库右侧的 **[Releases](../../releases)** 页面，下载最新的 PhotoCam-AutoSuite-v*-windows-x64.zip。
2. **完整解压**压缩包到一个纯英文或中文路径文件夹（**不要在压缩包里直接双击，也不要只复制单个 EXE**）。
3. 双击根目录下的 **PhotoCam-AutoSuite.exe** 打开控制台。

### 3. 三分钟配置流程
<img width="1635" height="1517" alt="image" src="https://github.com/user-attachments/assets/0083d3d8-91e9-4c06-bd00-43b6a2d6b958" />

1. **选图库**：把至少 2 张照片放入 photocam/photos/，或在控制台第 **0 区**点「浏览图库…」、从下拉历史框选择其他目录。
2. **开摄像头**：点「启动虚拟摄像头」，看到状态变为「推流中」后，在目标软件的视频设备里选择 **OBS Virtual Camera**。（右侧缩略图为原图预览，不含随机放大/裁切效果，最终画面以接收端为准。）
3. **绑窗口**：在第 **1 区**点「列表选窗」，双击选中你要监测的目标窗口。
4. **采特征点**：当目标弹窗展开时，在第 **2 区**点「一键连续拾取 1→2→3 (F8)」，悬停在弹窗的 3 个特征位置按三次**F8**，点「立即测试取色」确认 3 点均命中。
5. **配点击与切图**：在第 **4 区**用**F8**拾取需要依次点击的按钮位置（可双击列表条目微调坐标与延迟，支持仅移鼠标定位测试）；第 **3 区**可直接使用快捷按钮填入切图指令。
6. **开始监测**：勾选顶部「启动监测时联动摄像头」，点击右上角 **「启动弹窗监测」** 即可自动运行；关闭控制台时仅会停止本控制台托管的子进程，不会强行关掉外部已运行的实例。

---
## 更多用法
本质上——
PhotoCam：把本地图库输出到 OBS 虚拟摄像头，所以你可以拆出来用于作品展示、演示或音视频测试。
AutoSuite：监测自己有权限操作的桌面窗口，所以你可以拆出来用本地测试弹窗演示取色和预设操作。
更多用法敬请期待。

## 目录结构

```text
PhotoCam-AutoSuite/
├── PhotoCam-AutoSuite.exe       # Windows 图形入口（构建生成；双击无控制台黑框）
├── launcher/                    # 图形入口 C# 源码
├── scripts/                     # Windows 发布构建脚本与依赖清单
├── .github/workflows/           # Windows CI：单测与发布包构建工作流
├── Start-PhotoCam.cmd           # 独立命令行启动 PhotoCam 虚拟摄像头服务
├── Start-Watcher-CLI.cmd        # 独立命令行启动弹窗监测服务（无界面）
├── Start-Suite.bat              # 兼容入口（调用 PhotoCam-AutoSuite.exe）
├── photocam/                    # OBS 虚拟摄像头切图模块（源码 + 28 项单测）
│   ├── main.py / settings.py / cam_backend.py / image_store.py / signal_bus.py
│   ├── config.example.json      # 示例配置（本地运行配置为 config.json）
│   ├── photos/                  # 默认图库目录（.gitignore 自动忽略个人图片）
│   ├── triggers/                # HTTP / UDP / 串口触发器实现
│   └── tests/                   # 单元测试套件
├── watcher/                     # 弹窗监测与自动点击模块（PowerShell + 内联 Win32 C#）
│   ├── gui_app.ps1              # 二合一可视化控制台主程序
│   ├── watch_and_click.ps1      # 核心监测、临门复检与闭环重试引擎
│   ├── Win32Helper.ps1          # Win32 API 封装（三层选窗、GetPixel、SendInput、DPI 感知）
│   ├── pick_coords.ps1          # 命令行备用 F8 拾取工具
│   ├── test_popup.ps1           # 本地测试弹窗（2 轮点击关闭，便于离线调试）
│   └── config.example.json      # 示例配置
├── docs/
│   ├── PHOTOCAM_SPEC.md         # PhotoCam 详细触发协议、串口规范与源码重编说明
│   └── ARCHITECTURE.md          # 二合一架构、防空点时间线与排错手册
├── CONTRIBUTING.md              # 开发者调试、单测与发布打包指南
├── THIRD-PARTY-NOTICES.txt      # 随包第三方开源许可声明
└── LICENSE                      # MIT License
```

> **隐私与协作说明**：仓库默认仅跟踪 `config.example.json` 示例配置，`.gitignore` 已自动排除个人照片（`photocam/photos/*`）、个人配置（`config.json`）、本机历史（`local_state.json`）、构建缓存及打包产物，防止误上传隐私数据。

---

## PhotoCam 常用 HTTP 接口（默认 `http://127.0.0.1:8765`）

| 方法与路径 | 说明 |
| --- | --- |
| `GET /status` | 查询当前照片、图片数、缩放倍率及实测 FPS；`loading` 表示首次加载中，`running` 表示已送帧 |
| `POST /shutdown` | 本机服务正常退出并释放驱动（仅限本机同源 `POST`，拒绝 GET / 跨站 / UDP） |
| `POST /random` | 立即随机切一张（默认与弹窗监测联动） |
| `POST /next` / `POST /prev` | 按模式切下一张 / 按排序回上一张 |
| `POST /set` | 精确切换：`{"index":0}` 或 `{"name":"02.png"}` |
| `POST /reload` | 重新扫描当前图库（重载期间不黑屏不断帧） |
| `POST /folder` | 运行时切换图库：`{"path":"D:/Photos"}` |

更多 UDP、串口硬件按钮与协议细节见 [docs/PHOTOCAM_SPEC.md](docs/PHOTOCAM_SPEC.md)，排错与内部机制见 [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)。

---

## 从源码运行与构建（开发者）

仓库内包含完整的源码、28 项 Python 单元测试以及一键发布脚本 `scripts/Build-Release.ps1`，具体本地环境搭建、离线弹窗调试与 Windows Release 打包流程请见 **[CONTRIBUTING.md](CONTRIBUTING.md)**。

下载发布包后，可使用同目录 `.sha256` 文件校验压缩包完整性：

```powershell
Get-FileHash -Algorithm SHA256 .\PhotoCam-AutoSuite-v0.1.0-windows-x64.zip
```

---

## 开源协议与致谢

- 本项目源码基于 **[MIT License](LICENSE)** 开源。
- 随发布包封装的第三方开源组件许可声明见 **[THIRD-PARTY-NOTICES.txt](THIRD-PARTY-NOTICES.txt)**。
