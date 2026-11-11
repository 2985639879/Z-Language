# Z IDE（`zide`）用户手册

> 状态：**M3-70 已实现并接入 `z` CLI**。IDE 是**一个 `z.exe`**：Win32 + GDI 原生窗口，
> 零外部依赖、零安装（不需要 Qt/Electron/WebView/Node）。语言服务与编译器**同源**，
> 因此 IDE 里看到的高亮/诊断/补全与 `z check` 完全一致。
>
> 架构与模块契约见 [`ide-architecture.md`](ide-architecture.md)；
> Windows 手工冒烟清单见 [`ide-windows-checklist.md`](ide-windows-checklist.md)。

![Z IDE 深色主题](images/ide-dark.png)

| 浅色主题 | 问题面板 + 诊断下划线 | 命令面板 | 任务面板（`z check` 子进程输出） | 补全弹窗 | 内嵌终端 | 代码折叠 |
|---|---|---|---|---|---|---|
| ![](images/ide-light.png) | ![](images/ide-problems.png) | ![](images/ide-palette.png) | ![](images/ide-output.png) | ![](images/ide-completion.png) | ![](images/ide-terminal.png) | ![](images/ide-fold.png) |

> 以上截图全部由 `zide --screenshot` 在**无窗口**的 Linux 上离屏渲染生成（同一套 UI 代码，
> 与 Windows 原生窗口逐像素一致），因此它们同时也是可复现的回归基线。

## 1. 构建

`zide` 是**独立程序**（不是 `z` 的子命令），`zig build` 一次产出两个可执行文件：

```bash
export PATH=/home/ZLanguage/.toolchain/bin:$PATH

# Windows：产物 zig-out/bin/z.exe 与 zig-out/bin/zide.exe（各自独立、自包含）
zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-windows-gnu

# 本机（Linux）：同一份代码 → zig-out/bin/z 与 zig-out/bin/zide
# （Linux 没有原生窗口后端，用 --screenshot / --selftest 跑同一套 UI）
zig build
```

两者的关系：`zide` 只共享**语言服务**（`compiler/src/langsrv/`，`z lsp` 用的也是同一份），
UI、编辑内核、工程/任务全部在自己的目录 `ide/src/`，`z` 的代码里没有任何 IDE 依赖。
`z ide` 子命令已移除（输入会得到 `unknown command 'ide'`）。

| 产物 | 职责 |
|---|---|
| `z` / `z.exe` | CLI：check/build/run/test/fmt/lint/doc/pkg/lsp/self/coverage… |
| `zide` / `zide.exe` | IDE：窗口、编辑器、语言服务前端、任务面板 |

## 2. 启动

```bash
./zig-out/bin/zide        # 打开当前目录为工程（Windows：zide.exe）
zide examples             # 打开某个目录
zide examples/hello.z     # 打开单个文件
zide path --theme light   # 浅色主题
```

| 选项 | 说明 |
|---|---|
| `--theme <dark\|light>` | 主题；缺省读 `settings.json`，再缺省 `dark` |
| `--size <WxH>` | 初始窗口尺寸，默认 `1280x800` |
| `--screenshot <out.png>` | **离屏**渲染一帧写 PNG 后退出（Windows/Linux 都可用） |
| `--selftest [--out-dir DIR]` | **脚本化 UI 冒烟**：喂事件 + 断言 + 出图（默认 `/tmp/ide-selftest`） |
| `--no-persist` | 不读写 `settings.json` / 会话文件（CI 用） |
| `--version` / `-V` | 打印 `zide <版本> (standalone IDE for the Z language)` |

在 Linux/macOS 上不带 `--screenshot/--selftest` 启动会提示"无窗口后端"并返回退出码 3；
这是诚实行为：原生窗口只有 Windows 后端。

## 3. 功能

### 3.1 编辑
多标签 · 多光标（`Ctrl+Click` 加光标、`Ctrl+D` 选下一个相同词）· 选区/双击选词/三击选行 ·
撤销重做（全文快照，200 步）· 自动缩进 · 括号自动配对 · 行注释切换 · 行上下移动 · 复制行 · 删行 ·
智能 Home/End · Tab/Shift+Tab 多行缩进 · 行号槽 · 当前行高亮 · 缩进参考线 · 折叠标记（`▾` 三角）·
查找/替换（字面子串，大小写可选，命中高亮 + 当前命中强调）· 括号外拖动选择 · 鼠标滚轮 ·
**代码折叠**（点击行号槽的三角、`Ctrl+Shift+[` 或命令面板 Fold All/Unfold All；折叠后行号连续跳过，
行尾显示 `... N lines folded`，光标上下移动自动跳过折叠区）。

### 3.2 语言服务（与编译器同源）
* **语法高亮**：关键字/类型/函数/字段/字符串/数字/注释/文档注释/内置 `@xxx`/属性 `#xxx`/标点；
  `.z`、`.zui`、`.ztheme`、`z.pkg` 都支持。
* **实时诊断**：`lexer → parser → checker` 同一条前端流水线（**不**调 `zig cc`），
  诊断码原样保留（`E0104`、`E0301`、`L0003` …），编辑器内画波浪下划线，Problems 面板可点击跳转。
* **补全**：关键字、本文件顶层符号、作用域内局部变量/参数、`std.` 模块名、`@` 内置名、常用类型。
* **悬停**：鼠标停在符号上即显示签名/说明（`Ctrl+Shift+Space` 也可）。
  弹出内容会被裁剪成 ASCII 单行/多行文本（内嵌位图字体只覆盖 ASCII），因此中文描述会退化为空格。
* **跳转定义**（F12）、**查找引用**（Shift+F12，工程内按词搜索，结果以 `绝对路径:行:列` 写进 OUTPUT 面板；
  注意这是**文本级**引用检索，不做符号消解，同名不同义也会列出）、
  **文档符号**（Ctrl+Shift+O）、**快速打开文件**（Ctrl+P，工程内模糊匹配）。
* **格式化**（Shift+Alt+F / 保存时可选）：调用 `z fmt` 同一实现（`fmt.formatSource`），
  幂等；`.zui` 走 `formatUiSource`。

#### 3.2.1 端到端验证过的行为（离屏脚本，可复现）

| 行为 | 触发 | 断言结果 |
|---|---|---|
| 多标签 | 同时打开 3 个文件 | 3 个标签，切到最后一个 |
| 补全 | 光标处 `Ctrl+Space` | 114 个候选，弹窗绘制（截图） |
| 悬停 | 鼠标移到 `eval` 上 | 弹出 `fn eval(op: Op, a: i32, b: i32) -> i32` |
| 跳转定义 | 光标在 `Op` 上按 `F12` | 11:13 → 4:5（`enum Op {`） |
| 格式化 | `Shift+Alt+F` | `fn   add(a:i32,b:i32)->i32{...}` → 规范 4 空格多行 |
| 全局搜索 | `Ctrl+Shift+F` 输入 `struct` | `comptime_Params.z:11  struct Buf<T, comptime N: usize> {` 等命中 |
| 运行 | `F5` | OUTPUT 面板出现 `z run …` 与程序真实输出（`add=22` `sub=12` …） |
| 检查 | `Ctrl+Shift+C` | `z check …` 输出 + `[E0301] cannot assign to immutable binding` 进 Problems |
| 引用 | 光标在 `Op` 上按 `Shift+F12` | OUTPUT 面板列出 7 处 `…/enums.z:行:列` |
| 测试 | `Ctrl+Shift+T` | OUTPUT 面板出现 `z test …` 与 `test: 1 passed`，任务状态 ok |

## 3.3 工程与任务
* **资源管理器**：目录树（跳过 `.git/.zig-cache/zig-out/build/.cache/.tmp`）、展开/折叠、
  文件类型图标、**git 状态字母**（M/A/U/D/!）。
* **全局搜索**（Ctrl+Shift+F）：工程内子串搜索，命中列表可回车跳转。
* **任务面板**：`Ctrl+Shift+B` 构建、`F5` 运行、`Ctrl+Shift+T` 测试、`Ctrl+Shift+C` 检查、
  Lint、停止任务、清空输出。任务用 `std.process.Child` 起 `z` 子进程，
  输出进 OUTPUT 面板，其中 `path:line:col: error[E0301]: …` 会被解析成可点击的 Problems 条目。
* **状态栏**：光标行列、错误/警告计数（可点开面板）、EOL（LF/CRLF）、语言、主题、版本。

### 3.4 视图与交互
菜单栏（File/Edit/Search/View/Build/Help，含快捷键提示、hover、**禁用态**（Undo/Redo/Save 按状态）、
**勾选态**（View 里的 Sidebar/Panel））· 命令面板（`Ctrl+Shift+P`）·
**编辑器面包屑**（`工程路径 > 文件 > 当前符号`，路径过深自动折叠成 `...`）·
底部面板（PROBLEMS / OUTPUT / **TERMINAL**，头部标签可点）· **内嵌终端**（`Ctrl+\`` 打开/聚焦：
管道式 shell，输入行 `$ ` 提示，回车执行，输出实时流入面板）· 侧栏与底部面板之间**可拖动分隔条** ·
**资源管理器头部刷新按钮**（`R`）与条目计数 · **标签条溢出横向滚动**（滚轮在标签条上滚动，切换标签自动滚入视野）·
**状态栏分段可点**（错误/警告数 → PROBLEMS、主题名 → 切换主题）·
**右键上下文菜单**（编辑器：剪切/复制/粘贴/全选/格式化/跳转定义/查找引用/注释；文件树；PROBLEMS；OUTPUT）·
Toast 提示 · `F1` 快捷键一览 · About · 深浅两套主题（`Ctrl+K T`）· 缩放（`Ctrl+=` / `Ctrl+-` / `Ctrl+0`）。

### 3.5 视觉对齐（统一度量）

所有界面尺寸来自一个文件：`ide/src/metrics.zig`。

| 度量 | 值 | 说明 |
|---|---|---|
| 栅格 `grid` | 4px | 所有留白、行高、栏高都是它的整数倍（有单测强制） |
| 栏高 `bar_h` | 24px | 菜单栏 / 标签条 / 侧栏头 / 面板头 / 状态栏**同一高度** |
| 行高 `row_h` | 20px | 树 / 问题 / 输出 / 面板行；文字由 `textTop()` 垂直居中，禁止手写 `y+5` |
| 面包屑 `breadcrumb_h` | 20px | 编辑器顶部路径条 |
| 内边距 | 8 / 4px | `pad` / `pad_sm`；树缩进 12px/级；图标盒 12px |
| 滚动条 | 8px | 轨道贴右边界，不压字 |
| 文本基线 | `metrics.textTop(top, box_h, text_h)` | 一处规则，全部同高 |

编辑器：行号列右对齐、与代码间留 6px、行号基线同样居中；gutter 分隔线 1px。

### 3.6 Windows 渲染：真字体 + DPI

Windows 后端不再用内嵌位图字体，而是：

* **GDI 文本**：`CreateFontW("Consolas", 11px * dpi/96)` + `TextOutW`/`ExtTextOutW`，
  字形由系统提供，因此 **CJK/emoji 正常显示**，中文注释不再是方框；
* **测量与像素同源**：布局用的 `Canvas.textWidth` 走 `GetTextExtentPoint32W`，
  所以面板/按钮宽度会随真实字体自适应，不会出现"文字超框"；
* **绘制顺序**：`fill`/`text` 记录成有序指令（`Recorder`），整帧在内存 DC 上按序回放后
  `BitBlt` 上屏 —— 这样后画的遮罩能盖住先画的文字，且仍零闪烁；
* **DPI**：启动读取 `GetDpiForWindow`（动态解析，旧系统回退 `LOGPIXELSY`），
  `WM_DPICHANGED` 时重建字体并按系统建议矩形重设窗口；
* **回退**：`CreateFontW` 失败则退回内嵌位图字体 + 软件光栅（与 Linux 截图同一路径）。

> Linux 的离屏截图后端仍用内嵌 ASCII 位图字体（无 GDI），所以 CI 截图里的中文会显示为方框——
> 这*只是验证后端的字形*，不是 Windows 交付物的行为。

## 4. 快捷键

| 快捷键 | 命令 | 快捷键 | 命令 |
|---|---|---|---|
| `Ctrl+N` / `Ctrl+O` | 新建 / 打开文件 | `Ctrl+S` / `Ctrl+Shift+S` | 保存 / 另存为 |
| `Ctrl+W` | 关闭标签 | `Ctrl+Tab` / `Ctrl+Shift+Tab` | 下一个 / 上一个标签 |
| `Ctrl+Z` / `Ctrl+Y` / `Ctrl+Shift+Z` | 撤销 / 重做 | `Ctrl+A` `Ctrl+C` `Ctrl+X` `Ctrl+V` | 全选/复制/剪切/粘贴 |
| `Ctrl+/` | 切换行注释 | `Ctrl+Shift+K` | 删除当前行 |
| `Alt+↑` / `Alt+↓` | 上移 / 下移行 | `Shift+Alt+↓` | 复制当前行 |
| `Ctrl+F` / `Ctrl+H` | 查找 / 替换 | `F3` / `Shift+F3` | 下一个 / 上一个命中 |
| `Ctrl+Shift+F` | 工程内搜索 | `Ctrl+G` | 跳到行 |
| `F12` / `Shift+F12` | 跳转定义 / 查找引用 | `F2` | 重命名符号（符号列表） |
| `Ctrl+Shift+O` | 文档符号 | `Ctrl+P` | 快速打开文件 |
| `Ctrl+Shift+P` | 命令面板 | `F1` | 快捷键一览 |
| `Ctrl+B` / `Ctrl+J` | 侧栏 / 底部面板 | `Ctrl+Shift+M` | 显示 Problems |
| `Ctrl+Shift+B` / `F5` | 构建 / 运行 | `Ctrl+Shift+T` / `Ctrl+Shift+C` | 测试 / 检查 |
| `Shift+Alt+F` | 格式化文档 | `Ctrl+K T` | 切换主题 |
| `Ctrl+Shift+[` | 折叠/展开当前块 | `Ctrl+\`` | 打开/聚焦终端 |

（默认键位表在 `ide/src/commands.zig`，是唯一权威；菜单/面板/`F1` 都读同一张表。）

## 5. 配置与会话

| 文件 | 位置 | 内容 |
|---|---|---|
| `settings.json` | Windows `%APPDATA%\zide\`；其它 `$XDG_CONFIG_HOME/zide` 或 `~/.config/zide` | 主题、字号、自动换行、行号、保存时格式化、自动保存、实时诊断、侧栏/面板宽高与显隐、最近工程（≤10） |
| `session.json` | `<工程根>/.zide/` | 打开的标签、当前标签、各标签光标位置 |

两个文件都**可缺失、可损坏**：读失败静默回落默认值，IDE 绝不因为配置坏了而起不来。
`--no-persist`（以及所有 headless 模式）完全不碰这两个文件。

## 6. 无窗口验证（CI 与 Linux 开发）

IDE 的 UI 全部走 `gfx.Canvas` 抽象，因此同一套界面代码可以渲染到内存 framebuffer：

```bash
./zide --screenshot /tmp/ide.png                    # 一帧 PNG
./zide --selftest --out-dir /tmp/ide-selftest       # 脚本化冒烟：喂事件 + 断言 + 3 张 PNG
bash tests/ide/smoke.sh                              # 门禁脚本：--selftest + 深浅主题 + 尺寸/魔数断言
```

真实输出（本仓库、Linux、无 X/wine）：

```text
$ ./zig-out/bin/zide --selftest --out-dir /tmp/ide-st
  PASS cold start renders a frame
  PASS cold start frame is not blank
  PASS cold start draws text
  PASS typing + commands keep the app alive
  PASS edited frame is not blank
  PASS edited frame draws text
  info: 77 frames drawn, 336 bytes of text in the last frame
  PASS idle ticks do not blank the frame
  PASS no unexpected crash state
selftest: 8 passed, 0 failed
ide selftest: PASS (artifacts in /tmp/ide-st)
```

## 7. 已知限制（诚实清单）

1. **原生窗口只有 Windows 后端**。Linux/macOS 只能用 `--screenshot` / `--selftest` 跑同一套 UI。
2. **终端没有 PTY**：`/bin/sh` / `cmd.exe` 以管道方式运行，`vim`/`less` 这类全屏程序、
   作业控制、ANSI 颜色与依赖终端的交互提示不工作；`z build`、`git status`、`ls` 正常。
3. **离屏截图后端仍用内嵌 ASCII 位图字体**：CI 截图里中文显示为方框；Windows 交付物用 GDI 真字体，
   中文正常（见 §3.6）。二者布局规则一致（同一套 `metrics.zig`），但字形不同。
4. **正则查找未实现**：`FindState.use_regex` 字段保留但被忽略，只做字面子串匹配。
6. **重命名符号 = 打开符号列表**，不做工程级批量重写（避免无预览的破坏性编辑）。
7. **调试器（DAP）与 LSP 服务端未实现**：断点/单步/变量视图属于 M4。
8. 菜单项只有一级（含右键菜单）；`▸` 子菜单标记已画出，但没有二级弹层。
9. `Ctrl`+标点类快捷键在非 US 键盘布局下按 US 表解释（字母/数字不受影响）。
10. 断点调试（DAP）与 LSP 服务端不在 IDE 进程内：`z lsp` 是独立命令，IDE 暂不连接它。

## 8. 源码地图

| 文件 | 职责 | 行数量级 |
|---|---|---|
| `ide/src/metrics.zig` | **统一度量**（栅格/栏高/行高/内边距/基线 `textTop`），单测强制 4px 栅格 |
| `ide/src/gfx.zig` | 颜色/矩形/`Canvas` 抽象/离屏 RGBA + PNG 编码 | ~700 |
| `ide/src/font.zig` | 内嵌 5x7 位图字体（ASCII） | ~300 |
| `ide/src/theme.zig` | 语义色槽 + dark/light | ~190 |
| `ide/src/platform.zig` | 输入事件 / 宿主服务接口 | ~180 |
| `ide/src/widgets.zig` | 控件库（菜单/标签/树/列表/问题/输出/输入框/面板/模态/状态栏/toast/tooltip/分隔条） | ~2700 |
| `ide/src/buffer.zig` | 文本缓冲区 + 撤销栈 + 文件读写 | ~950 |
| `ide/src/editor.zig` | 编辑器视图（多光标/选区/补全/悬停/查找/绘制） | ~2350 |
| `ide/src/lang.zig` | 语言服务（高亮/诊断/补全/悬停/定义/引用/格式化） | 复用编译器前端 |
| `ide/src/project.zig` | 工程扫描/搜索/git 状态 | — |
| `ide/src/tasks.zig` | 任务子进程 + 输出/问题解析 | — |
| `ide/src/terminal.zig` | 内嵌终端（管道 shell，非阻塞读、256 KB 回滚） | ~300 |
| `ide/src/commands.zig` | 命令表 + 默认键位 + 模糊匹配 | ~320 |
| `ide/src/session.zig` | settings/会话持久化 | ~380 |
| `ide/src/app.zig` | 应用外壳：布局/焦点/命令分派/面板/overlay | ~2100 |
| `ide/src/win32.zig` | Win32 窗口 + GDI 呈现 + 剪贴板/对话框/输入 | ~1470 |
| `ide/src/offscreen.zig` | 离屏后端：截图/脚本事件/自测 | ~760 |
| `ide/src/cli.zig` | `zide` 参数与平台分派 | ~260 |

## 9. 测试与门禁

```bash
zig build test                                   # 编译器单测 + IDE 自有套件（ide/src/test_root.zig）
zig build -Dtarget=x86_64-windows-gnu -Doptimize=ReleaseSafe   # z.exe + zide.exe
bash tests/ide/smoke.sh                          # IDE 冒烟（截图 + 自测 + 主题/尺寸断言）
bash tools/docs_check.sh                         # 文档一致性
```

> 注意：IDE 是独立模块根，前端只能通过 `langsrv` 模块导入，所以 IDE 单测必须带模块参数：
> `zig test --dep langsrv -Mroot=ide/src/test_root.zig -Mlangsrv=compiler/src/langsrv.zig`
> （`zig build test` 已包含这一步）。直接 `zig test ide/src/app.zig` 会报 `no module named 'langsrv'`。
