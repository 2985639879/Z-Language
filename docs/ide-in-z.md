# 用 Z 语言重写 IDE（`zide` in Z）—— 现状、阻塞链与阶段计划

> 当前状态：**规划 + 前置件已落地**（`z check --json` 与 Win32 FFI 探针）。
> 现有 `zide` 仍是 Zig 实现（`ide/src/`，约 15 300 行），可用、已交付；
> 本文件说明把它换成 Z 需要的依赖顺序与验收标准，**不声称已完成**。

## 0. 为什么现在还不能"直接用 Z 写"

用户要求 IDE 用 Z 语言编写。语言层其实够用——`examples/win32_probe.z` 已证明 Z 能声明
Win32 API 并通过前端（`z check` 通过、可编译运行）：

```z
extern fn CreateWindowExW(ex_style: u32, cls: str, title: str, style: u32,
                          x: i32, y: i32, w: i32, h: i32,
                          parent: *mut u8, menu: *mut u8, inst: *mut u8, param: *mut u8) -> *mut u8;
extern fn TextOutW(dc: *mut u8, x: i32, y: i32, text: str, len: i32) -> i32;
```

真正的阻塞是**工具链与运行时**，共三条：

| # | 阻塞 | 证据 | 影响 |
|---|---|---|---|
| B1 | Z 不支持 Windows 目标 | `z build --target x86_64-windows-gnu` → `unknown target ...`（只认 3 个 Linux/aarch64 三元组，见 `compiler/src/pipeline.zig`） | Z 版 IDE 编译不出 `zide.exe` |
| B2 | 运行时 `runtime/zrt.c`（6 552 行）深度依赖 POSIX | `zig cc -target x86_64-windows-gnu -c runtime/zrt.c` → `arpa/inet.h: file not found`；含 `sys/epoll.h`、`pthread.h`、`pwd.h`、`sys/socket.h` 等 20+ 头 | 即使放开 B1，链接也过不了 |
| B3 | 语言服务是 Zig 实现，Z 无法 import | `compiler/src/langsrv/lang.zig` 依赖 lexer/parser/checker | Z 版 IDE 的补全/诊断/跳转需要跨进程通道 |

## 1. 已落地的前置件（本轮）

### 1.1 `z check --json`（解决 B3 的一半）

```bash
$ ./z check --json tests/negative/E0301_assign_to_let.z
{"diagnostics":[{"file":"tests/negative/E0301_assign_to_let.z","severity":"error","code":"E0301",
"line":5,"col":5,"len":5,"message":"cannot assign to immutable binding 'x'; declare it with `var`"}]}
# exit=1

$ ./z check --json tests/cases/enums.z
{"diagnostics":[]}
# exit=0
```

* 实现在 `compiler/src/pipeline.zig` 的 `checkJson()`：走 `parse → check`（**不**调 `zig cc`），
  诊断在原有渲染点同时序列化为 JSON，退出码 0/1 与 `z check` 一致。
* 单测：`main.zig` 的 `z check --json emits parseable diagnostics`（解析 JSON、断言 `E0301`）。
* 这是**任何**外部编辑器接 Z 的标准通道，与 IDE 用什么语言写无关。

### 1.2 Win32 FFI 探针（解决 B1 的语言侧疑虑）

`examples/win32_probe.z`：`extern fn` + `*mut u8` 句柄 + `str`，覆盖 `CreateWindowExW` /
`GetMessageW` / `TextOutW` / `CreateFontW` 等窗口与 GDI 声明。当前可达能力：
`z check` ✅、`z run`（Linux 上只打印，不调用 Win32）✅、`z fmt --check` ✅。

## 2. 阶段计划（依赖顺序不可跳过）

| 阶段 | 内容 | 验收标准 | 估计 |
|---|---|---|---|
| **M4-1 Windows 运行时**（B2） | `zrt.c` 拆出平台层：`zrt_posix.c` / `zrt_win32.c`；Windows 侧用 Win32 API 实现内存（HeapAlloc）、文件（CreateFileW）、线程（CreateThread）、时间（QueryPerformanceCounter）、panic；网络/并发/epoll 模块在 Windows 下编译为桩（返回 `zrt_err_unsupported`，-4001 段） | `zig cc -target x86_64-windows-gnu -c runtime/zrt_win32.c` 零错误；`tests/` 里 alloc/string/fs 子集在 wine 或真机上通过 | 3–5 天 |
| **M4-2 Windows 目标**（B1） | `pipeline.zig` 的 target 白名单 + `zig cc` 参数（`-target`、链接 `user32`/`gdi32`/`shell32`、`-ladvapi32` 按需）；`z build --target x86_64-windows-gnu` 产出 `z.exe` 自身（自举第一步） | `z build --target x86_64-windows-gnu examples/hello.z -o hello.exe` 产出自包含 exe 且能运行 | 1–2 天 |
| **M4-3 Z 版窗口层** | `std/gui` 增加 Win32 后端（`zrt_ui_win32.c`：CreateWindowExW + GDI 文本/矩形 + 消息泵），Z 侧保持现有 `Node/Prop/Render` API | Z 程序能开窗、画 label/button、收到鼠标键盘事件 | 3–4 天 |
| **M4-4 Z 版 IDE 外壳** | 把 `ide/src/` 的 UI 逻辑移植成 Z：度量（`metrics`）、布局、标签条、树、问题面板、状态栏、命令面板；渲染走 M4-3 的 GUI 层；诊断/补全通过 `z check --json` + `z lsp` 子进程 | 打开工程、显示高亮与诊断、编辑/保存/格式化、跑 `z build`；与现 `zide` 功能对表 | 2–3 周 |
| **M4-5 切换默认实现** | `zide` 构建目标改为 Z 源码；Zig 版保留为 `zide-legacy`（或直接删除），文档/CI 全量切换 | 全部门禁在 Z 版上通过；`docs/ide.md` 重写为 Z 版 | 3–5 天 |

合计约 **5–7 周**（单人节奏），其中 M4-1/M4-2 是纯后端工作，M4-3 是 C 与 Z 的 FFI 桥梁，
M4-4 才是"用 Z 写 IDE"的主体。

## 3. 为什么不能先写 Z 版 IDE、后补运行时

Z 版 IDE 需要：窗口（M4-3）→ 需要 Windows 目标（M4-2）→ 需要运行时（M4-1）。三者顺序不能倒，
否则代码写了也无法编译、无法运行、无法验证。**所以本轮先把 B3 的通道与 B1 的语言侧验证做掉**，
把它们变成后续阶段可以直接依赖的地基。

## 4. 过渡期的选择（三者不互斥）

| 方案 | 现在可用 | 代价 |
|---|---|---|
| A. 保持 Zig 版 `zide`（现状） | ✅ 已交付，功能完整 | 不是 Z 写的，与用户期望不符 |
| B. Z 版 IDE 先在 **Linux headless** 跑通（`std/gui` 内存 framebuffer + `z check --json`），出 PNG 验证 UI，等 M4-2 完成后再上 Windows | 1–2 周可见成果，**能在本机验证** | 需要写一套 Z 的 UI/编辑器代码（M4-4 的提前部分） |
| C. 等 M4-1/M4-2 完成再动 IDE | 无风险 | 用户看不到"Z 写 IDE"的任何东西 |

**建议顺序：B → M4-1 → M4-2 →（M4-3 若 B 已用 gui 抽象则只换后端）→ 收尾**。
B 阶段的代码在 M4-3 之后可原样复用到 Windows，因为渲染层换成 Win32 后端即可。

## 5. 需要决策的点

1. 是否授权先做 **M4-1（Windows 运行时移植）**？它是 Z 版 IDE 上 Windows 的硬前提，
   且无法在本机 Windows 上验证（只有交叉编译 + wine/真机人工验收）。
2. 还是先走 **B（Linux headless 的 Z 版 IDE）**，先看到 Z 写的界面与语言服务闭环？
3. 现有 Zig 版 `zide` 保留为过渡产品（推荐），还是 M4-5 时移除？

## 6. 相关文件

| 路径 | 作用 |
|---|---|
| `compiler/src/pipeline.zig` | `checkJson()`（JSON 诊断通道） |
| `compiler/src/main.zig` | `z check --json`、`zide`/`z` 两个入口 |
| `examples/win32_probe.z` | Win32 FFI 声明探针（语言侧可行性） |
| `runtime/zrt.c` | 需拆分的运行时（B2） |
| `std/gui.z`、`runtime/zrt_ui_*` | UI 节点树 + headless framebuffer（B 阶段复用） |
| `ide/src/` | 现有 Zig 版 IDE（M4-4 的移植来源与功能对表基准） |
