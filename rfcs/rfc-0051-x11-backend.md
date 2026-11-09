# RFC-0051: UI X11 真窗口后端（协议级 + python mock e2e）

- 状态：**已实现（M3-34，2026-11-08；协议级，经 python mock X server 验证；无真实 X server/SHM/IME M4）**
- 关联规范：§11.1（UI 运行时真实窗口后端）
- 前置：RFC-0048（headless UI + std.gui）

## 1. 后端选择

- `zrt_ui_open`：`DISPLAY` 设置且 `ZRT_UI_HEADLESS` 未设置时优先 X11；连接/auth/setup 失败 → 回退
  headless，`zrt_ui_error()` = `ZRT_ERR_UI_X11`（-4035）。
- `zrt_ui_mode()`：线程本地最近一次 open 的模式（1=X11，0=headless）。

## 2. X11 协议（runtime/zrt.c）

- **连接/认证**：解析 `DISPLAY=:N`（本地 Unix socket `/tmp/.X11-unix/XN`）；读取 `~/.Xauthority`
  二进制格式取 MIT-MAGIC-COOKIE-1；发送 little-endian connection setup（auth name/data + padding）；
  解析 setup reply（success/fail、vendor、screen/visual/depth 最小字段）。
- **窗口**：CreateWindow（root、尺寸、背景）、InternAtom、CreateGC、ChangeProperty WM_NAME/WM_PROTOCOLS、
  ChangeWindowAttributes（SelectInput：Expose/ConfigureNotify/KeyPress|Release/ButtonPress|Release/
  StructureNotify）、MapWindow；WM_DELETE_WINDOW ClientMessage。
- **present**：PutImage（ZPixmap，匹配 server 24/32bpp visual，0xAARRGGBB 转换）。
- **poll**：Expose/ConfigureNotify/KeyPress/ButtonPress/ClientMessage 映射到现有 zrt_ui_event
  （kind 1 key / 2 mouse / 3 close / 4 resize，鼠标坐标窗口内）；`inject_*` 仍本地入队（测试）。
- **close**：DestroyWindow + socket 关闭。
- 错误码新增 -4035 UiX11（段内，与 -4030..-4034 同段，`zrt_error_name` 映射）。

## 3. e2e（无真实 X server）

- `runtime/x11_mock.py`：python Unix socket mock X server——读取 setup（cookie 校验）→ success reply
  （自洽 24-bit TrueColor visual/format）；处理 CreateWindow/InternAtom/CreateGC/ChangeProperty
  （WM_NAME/WM_PROTOCOLS）/ChangeWindowAttributes（event mask）/MapWindow/PutImage（**校验中心像素**
  0xFF112233）/DestroyWindow；首个 PutImage 后发送 Expose/ConfigureNotify/KeyPress/ButtonPress/
  ClientMessage（WM_DELETE_WINDOW）；断言请求序列与关闭。
- `runtime/test_x11.sh`：DISPLAY=:99 + 临时 XAUTHORITY；运行 C probe（open→present→inject/poll→
  close）；3 次运行输出一致；headless 回退（DISPLAY unset / ZRT_UI_HEADLESS=1 / 死 DISPLAY →
  headless + UiX11）。
- 证据：**x11 tests: 58 passed, 0 failed**（含 3 次 mock 交互 + headless 回退断言）。

## 4. 门禁

- `zig build test` rc=0（1674）；run.sh **38/38 + 65/65**；专项 e2e 全绿（ui 12/12、http2 17/17、
  otlp 24/24、registry 30/30、security 12、stdlib_extra 93 等）；fmt **225 文件**；
  docs_check PASS；coverage gate PASS；code_size PASS；lint gate 47 文件 0 error/23 warning；
  headless ui 60/0。
- 限制（M4）：无真实 X server 验证（协议级 mock 已覆盖）；无 SHM/合成器/字体服务/输入法/多屏/DPI；
  Xauthority 仅 MIT-MAGIC-COOKIE-1 本地；视觉仅 24/32bpp TrueColor；Windows 后端 M4。
