# PhotoCam 成品协作打包提示词

你是负责 Windows 软件交付的协作 agent。请使用我提供的 `PhotoCam-Windows-x64.zip` 或现有工程目录，打包、核验并交付我已经验收的 PhotoCam。默认直接复用现有 EXE、配置和源码。只有我明确要求重新编译，或现有 EXE 缺失、损坏时，才走文末的源码构建流程。功能细节以随包源码和 `config.json` 为准，保留现有命令行、触发协议和默认行为。

## 1. 先理解用户实际在用什么

PhotoCam 把一个本地图库变成会议软件能选择的摄像头。数据流是 **图片文件夹 → 预先解码和缩放 → 当前照片帧 → OBS Virtual Camera → 会议软件**。另一个脚本、串口按钮或脚踏板负责通知程序何时换图。这里的“添加图片”是把文件放入图库，再发送 `reload`。

- **运行环境。** Windows 10/11 x64，系统已安装并注册 OBS Virtual Camera 驱动。成品 EXE 自带 Python 运行库。运行时通过 pyvirtualcam 的 `obs` 后端直接送帧，OBS Studio 界面可关闭。虚拟摄像头同一时间只能有一个发送端。
- **图库与输出。** 默认 1920 × 1080、30 fps。支持 JPG、JPEG、PNG、BMP、WebP，按含数字的路径自然排序。默认只扫描一层，`photos.recursive=true` 可包含子目录。空目录输出文字占位图，损坏图片跳过。重载或更换图库期间继续发送旧缓存，待新缓存就绪再切换。
- **画面与随机放大。** `photos.fit` 默认 `letterbox`（等比适配，留黑边），可选 `cover`（铺满裁剪）。默认 `photos.random_zoom=true`，每张图载入时独立抽取 **110%～130% 的整数倍率**，围绕中心放大，裁掉越界部分，保持摄像头分辨率。处理只作用于缓存。反复显示、切走再切回、刷新同一图库中的未变图片都沿用该倍率。新增或替换图片会重新抽取，换图库或重启也会重新抽取。关闭该选项后使用 100%。
- **随机选图。** `photos.switch_mode` 默认 `sequential`。设为 `random` 后，`next` 和映射到 `next` 的按钮随机切图。`random` 在两种模式下均可单独调用。`photos.shuffle_no_repeat=true` 默认每轮抽全后再洗牌，有两张以上时跨轮也避免连续同图。`prev` 始终按排序回到上一张。

## 2. 写给使用者的快速教程

1. 解压完整 ZIP，进入含 `PhotoCam.exe`、`config.json`、`photos` 的那一层。把两张容易区分的照片放入 `photos`。当 OBS Studio 正在使用“虚拟摄像机”输出时，等当前画面可以切换，再在 OBS 中点击“停止虚拟摄像机”。
2. 双击 **启动切图服务.cmd**。看到“正在向 OBS Virtual Camera 输出”后，在会议软件的视频预览中选择 **OBS Virtual Camera**，即可看到第一张图。
3. 想用其他图库，可把 `config.json` 内 `photos.ask_folder_on_start` 改为 `true`，下次双击时直接点选。也可以在**任意位置**打开 PowerShell，填入两个实际路径运行下面的命令。有效的 `--dir` 优先于配置和弹窗。也支持 `--config <配置文件路径>`。

~~~powershell
& "D:\工具\PhotoCam\PhotoCam.exe" --dir "D:\活动照片"
~~~

4. 在第二个 PowerShell 窗口执行下面几行，并观察预览。第一条切下一张，第二条随机切一张，第三条查询输出。添加图片后执行最后一条。退出时在服务窗口按 **Ctrl+C**。

~~~powershell
$api = 'http://127.0.0.1:8765'
Invoke-RestMethod -Method Post "$api/next"
Invoke-RestMethod -Method Post "$api/random"
Invoke-RestMethod "$api/status" | Select-Object name, last_sent_name, count, zoom_percent, measured_fps
Invoke-RestMethod -Method Post "$api/reload"
~~~

## 3. 与其他 agent 对接的触发接口

**HTTP 默认启用，监听本机 `127.0.0.1:8765`。** 每次成功调用都返回 JSON 状态。下表中的 JSON 直接作为请求体发送。

| 方法与路径 | 参数 | 行为 |
| --- | --- | --- |
| `GET /status` 或 `POST /status` | 无 | 读取状态 |
| `POST /next` | 无 | 按当前模式切下一张 |
| `POST /prev` | 无 | 按排序循环切上一张 |
| `GET /random` 或 `POST /random` | 无 | 立即随机切一张 |
| `POST /set` | `{"index":0}` 或 `{"name":"活动/02.png"}` | 精确切换，两种参数任选一种，索引从 0 开始；也支持 `/set?index=0` 和 URL 编码后的 `name` |
| `POST /reload` | 无 | 重新读取当前图库，缓存准备好后返回 |
| `POST /folder` | `{"path":"D:/活动照片/下半场"}` | 本次运行切换图库并重载。有效空目录显示占位图，路径无效时保留原图库 |

中文目录可用下列调用，兼容 Windows PowerShell 5.1 和 PowerShell 7。

~~~powershell
$api = 'http://127.0.0.1:8765'
$body = @{ path = 'D:\活动照片\下半场' } | ConvertTo-Json -Compress
Invoke-RestMethod -Method Post "$api/folder" -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body))
~~~

**读返回值。** `ok` 表示指令是否成功。`name` 和 `index` 是选中的照片，`last_sent_name` 是最近成功送给驱动的照片，刚切换时两者可能短暂不同。`count`、`folder`、`switch_mode`、`recursive`、`shuffle_no_repeat` 描述图库。`zoom_percent` 是当前倍率，例如 123 表示 123%。`resolution`、`fps`、`measured_fps`、`frames_sent`、`running` 描述输出。空图库的 `name`、`index`、`zoom_percent` 为 null。参数错误通常返回 HTTP 400 和 `{"ok":false,"error":"原因"}`。可用 `set` 指定目标图，让外部工作流重试后仍落在同一张图上。

**UDP 默认关闭。** 把 `udp.enabled` 改为 `true` 并重启后，向 `127.0.0.1:8766` 发送一个 UTF-8 数据报。简单动作可直接发 `next`、`prev`、`random`、`reload` 或 `status`。带参数时发 JSON，例如 `{"action":"set","index":2}` 或 `{"action":"folder","path":"D:/活动照片"}`。服务向发送端口回传 JSON。随包的 `test_signal_sender.py` 只依赖 Python 标准库，在成品目录可运行 `py test_signal_sender.py --protocol udp random`；交互式 HTTP 测试用 `py test_signal_sender.py`，每按一次回车切下一张。

**串口默认关闭。** 按设备填写 `serial.port` 并开启 `serial.enabled`，默认 115200、8N1。三种模式如下。

| 模式 | 实际输入 | 默认或可选行为 |
| --- | --- | --- |
| `text` | ASCII 指令加真实换行，兼容 CRLF。例如 Arduino 的 `Serial.println("RANDOM")` | 默认识别 NEXT、PREV、RANDOM |
| `byte` | 单个原始字节 | 默认 `0x01` 下一张、`0x02` 上一张，通过 `byte_commands` 可映射到 random |
| `pin` | CTS、DSR 或 CD 状态变化 | 可选 rising、falling、both；默认 CTS 上升沿触发 next，轮询 10 ms、消抖 100 ms |

串口断开后默认每 2 秒尝试重连。硬件验收时，单边沿模式下按住按钮应只切一次。

## 4. 打包与交付

**优先复用已验收的 ZIP。** 在临时目录解压，核对下列内容，再从解压后的包做启动检查。压缩包只有一个顶层 `PhotoCam/`，其中包含：

~~~text
PhotoCam/
  PhotoCam.exe             启动切图服务.cmd
  config.json              photos/（空目录）
  README.md                THIRD-PARTY-NOTICES.txt
  requirements.txt         test_signal_sender.py
  main.py                  settings.py
  cam_backend.py           image_store.py            signal_bus.py
  triggers/                tests/
~~~

让配置、启动脚本和空图库位于 EXE 旁边。用文件清单打包，保留第三方许可，排除个人图库、虚拟环境和构建缓存。原包参考 SHA-256 如下，可用 `Get-FileHash -Algorithm SHA256` 核对。重新压缩可能改变 ZIP 哈希，复用同一个 EXE 时可直接校验 EXE 哈希。

~~~text
PhotoCam.exe             56EC391CFC78530D6125A266C1151F89C04D3AE535F9EB8D24214385525EE42F
PhotoCam-Windows-x64.zip EF10BE634A4C6F3AD116E6B4CED3604154A29B6895A1C48D4D18011077AE2D77
~~~

**需要从源码构建时**，使用 Windows x64 和带 Tk 的 64 位 CPython。参考成品使用 CPython 3.12.16、PyInstaller 6.22.3、NumPy 2.5.5、Pillow 13.0.0、pyvirtualcam 0.15.0、pyserial 3.5。在工程副本根目录执行以下 PowerShell 命令；任一步报错先处理，再继续。

~~~powershell
py -3.12 -m venv .venv
$py = '.\.venv\Scripts\python.exe'
& $py -m pip install --only-binary=:all: -r requirements.txt 'numpy==2.5.5' 'Pillow==13.0.0' 'pyinstaller==6.22.3'
& $py -c "import tkinter as tk; r=tk.Tk(); r.withdraw(); print(r.tk.call('info','patchlevel')); r.destroy()"
& $py -m unittest discover -s tests -v
& $py -m PyInstaller --clean --noconfirm --onefile --console --name PhotoCam --collect-all pyvirtualcam main.py
~~~

取 `dist/PhotoCam.exe` 放入新建的发布目录，按上方清单补齐其余文件，再制成 ZIP。若 Tk 自检报找不到 `init.tcl`，先修复构建解释器配套的 Tcl/Tk 库，再执行打包。验收时还要用打包后的 EXE 实际打开文件夹选择框。

## 5. 怎么判断可以交付

- **包完整。** 从新解压目录运行 `.\PhotoCam.exe --help`，应能看到 `--dir` 和 `--config`。源码基线有 22 项自动测试，重建时记录实际结果。
- **画面正确。** 使用临时的两张明显不同的图片，从 OBS Virtual Camera 的接收端或会议软件预览观察。验证 next、prev、random、set、reload、folder。检查重载时持续有帧、无效目录请求后仍显示旧图库。原生文件夹选择框要能确认和取消。
- **缩放稳定。** 选择带中心标记的照片，核对 `zoom_percent` 在 110～130 之间；切走再切回、在原图未变时 reload，倍率应一致。关闭 random_zoom 并重启后应为 100%。
- **交付说明。** 给我 ZIP、SHA-256、从解压到看到画面的最短步骤，以及本次实际做过的验证。已有版本曾验证 Windows DirectShow 接收 1080p/30 fps；具体会议软件和实体串口按钮按本次实测情况填写。若机器正在直播，先完成离线检查，把需要占用摄像头的测试安排在可停流时段。
