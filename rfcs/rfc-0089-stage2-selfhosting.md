# RFC-0089：阶段 2 自举（stage-2）——把词法/语法/检查/驱动换成 Z 的可测计划

- 状态：**已接受（计划）**。阶段 2 本身**未开始**；本文只定义里程碑、门禁与不可退化基线。
- 前作：[RFC-0085](rfc-0085-self-hosting.md)（阶段 A–D1 的路线与判据）、
  [docs/self-hosting.md](../docs/self-hosting.md)（M3-193 现状快照）、
  [docs/m1-language.md](../docs/m1-language.md)（语言子集）、
  [docs/diagnostics.md](../docs/diagnostics.md)（诊断码表）。
- 编号说明：本文编号 **0089**（0086 已被 [rfc-0086-windows-gui.md](rfc-0086-windows-gui.md) 使用，0087/0088 亦已占用），
  [rfcs/README.md](README.md) 的索引行已同步。
- 测量环境：Zig 0.14.1（`/home/ZLanguage/.toolchain/bin/zig`），HEAD `fc066bb`（M3-193），
  2026-11-13。**所有数字都是本轮命令的实测输出**，命令逐条列在 §0。
  注意：`std/selfexpr.z` 在测量期间被另一路并发编辑（`git status --short` 里已有
  ` M std/selfexpr.z`，非本 RFC 所为），其行数取 11-13 02:48 的快照。

## 0. 这些数字从哪来

| 结论 | 命令 |
|---|---|
| 各 Zig 模块总行数 / 实现行数 / 测试数 | `wc -l compiler/src/*.zig`；用脚本按首行 `test "` 切分（§1.2 给出脚本） |
| Z 侧四个库与 CLI 行数、函数个数 | `wc -l std/selflex.z std/selfparse.z std/selfcheck.z std/selfexpr.z std/selfelf.z std/selfpe.z`；`grep -c '^fn '` |
| 语料规模 | `ls std/*.z std/algorithms/*.z examples/*.z tests/cases/*.z tests/negative/*.z \| wc -l` → 199；去掉 `tests/negative` → 120；`examples/*.z tests/cases/*.z` → 62 |
| 自举门禁全部判据 | `bash tests/selfhost/run.sh` → `selfhost tests: 50 passed, 0 failed` |
| 端到端 | `bash tests/run.sh` → `positive: 53/53 passed`、`negative: 79/79 passed`、`z test std: 58 passed`、`RESULT: PASS` |
| 单测 | `zig build test` → exit 0；19 段 `All N tests passed`，求和 1795（`build.zig` 的 `test_modules` 18 个模块 + IDE 1 个） |
| 格式化 / lint / 文档门禁 | `bash tools/fmt_check.sh` → `OK (315 files, ...)`；`bash tools/lint_gate.sh` → `files=67 errors=0 warnings=67`；`bash tools/docs_check.sh` → `RESULT: PASS` |
| Z 后端对真实程序的覆盖率 | `for f in tests/cases/*.z; do ./zig-out/bin/z build --cc=self "$f" -o /tmp/x.bin; done` → **0/53** |
| Z 后端能否编译自举源码 | `for f in std/selflex.z std/selfparse.z std/selfcheck.z std/selfexpr.z std/selfelf.z selfhost/calc.z; do ./zig-out/bin/z build --cc=self "$f"; done` → **0/6** |
| `--cc=self` 是否支持 `import` | `printf 'import std.io;\nfn main() -> i32 { io.println("x"); return 0; }\n' > /tmp/imp.zsrc && ./zig-out/bin/z build --cc=self /tmp/imp.zsrc -o /tmp/imp.bin` → rc=1（`calc: bad expression`）；同源去掉 import → rc=0，退出码 3 |
| Z 扫描器覆盖的诊断码 | `grep -oE 'E[0-9]{4}' std/selfcheck.z \| sort -u` → 30 个；Zig 侧 `compiler/src/checker.zig` → 34 个 |
| 诊断精确性 | `bash tests/selfhost/run.sh` 第 34 项 → `diagnostics are EXACT on all 79 negative files` |
| 后端与参考实现交叉验证 | 同上第 15 项 → `Z backend agrees with the reference compiler on 30 algorithm programs` |

## 1. 现状盘点

### 1.1 五个阶段：Zig 有多少、Z 有多少

行数 = 总行数；实现行数 = 去掉该文件尾部单元测试后的行数（切分方法见 §1.2）。

| 阶段 | Zig 文件 | 总行数 | 实现行数 | 单测数 | Z 侧文件 | Z 行数 | Z 函数数 |
|---|---|---|---|---|---|---|---|
| 词法 | `lexer.zig` | 1109 | 848 | 24 | `std/selflex.z` | 1353 | 25 |
| 语法 | `parser.zig` | 5888 | 2891 | 125 | `std/selfparse.z` | 5013 | 52 |
| 检查 | `checker.zig` + `instantiate.zig` + `types.zig` | 16304 | 8178 | 264 | `std/selfcheck.z` | 11058 | 154 |
| 代码生成 | `codegen_c.zig`（C 后端） | 12331 | 8942 | 59 | `std/selfexpr.z` + `selfelf.z` + `selfpe.z` | 9548 | 119 |
| 驱动 | `pipeline.zig` + `main.zig` | 4562 | 3190 | 30 | `selfhost/*.z`（CLI 壳） | 270 | 5 |
| 契约 | `token.zig` + `ast.zig` + `diag.zig` | 879 | 872 | 1 | （无独立等价物） | — | — |
| **合计（stage-2 面）** | — | **41073** | **24921** | **503** | — | **27242** | **355** |

对照：`wc -l compiler/src/*.zig` 全仓 **56684** 行——RFC-0085 §1 引用的"约 56k 行"是这个数，
它包含了不属于 stage-2 的工具链（`pkg.zig` 5069、`fmt.zig` 3160、`zui.zig` 1993、
`lint_rules.zig` 1287、`doc.zig` 833、`fix.zig` 476、`edition.zig` 314、`self.zig` 555、
`coverage.zig` 1143）以及 `langsrv/lang.zig` 2377 与全部单元测试。

### 1.2 先校正分母：14183 行的 `checker.zig` 里有 7069 行是单元测试

切分脚本（对每个模块取第一个 `test "` 的行号 `ft`，实现行数 = `ft-1`）：

```bash
python3 - <<'PY'
mods=['token','diag','ast','lexer','parser','instantiate','types','checker','codegen_c','pipeline','main']
for m in mods:
    lines=open(f'compiler/src/{m}.zig',encoding='utf-8').read().splitlines()
    ft=next((i for i,l in enumerate(lines,1) if l.startswith('test "')),None)
    tot=len(lines); impl=tot if ft is None else ft-1
    n=sum(1 for l in lines if l.startswith('test "'))
    print(f'{m}.zig\ttotal={tot}\timpl={impl}\ttests_loc={tot-impl}\ttests={n}')
PY
```

输出（实测）：

```text
token.zig      total=213    impl=206   tests_loc=7     tests=1
diag.zig       total=160    impl=160   tests_loc=0     tests=0
ast.zig        total=506    impl=506   tests_loc=0     tests=0
lexer.zig      total=1109   impl=848   tests_loc=261   tests=24
parser.zig     total=5888   impl=2891  tests_loc=2997  tests=125
instantiate.zig total=1540  impl=531   tests_loc=1009  tests=20
types.zig      total=581    impl=533   tests_loc=48    tests=2
checker.zig    total=14183  impl=7114  tests_loc=7069  tests=242
codegen_c.zig  total=12331  impl=8942  tests_loc=3389  tests=59
pipeline.zig   total=2976   impl=1620  tests_loc=1356  tests=28
main.zig       total=1586   impl=1570  tests_loc=16    tests=2
```

结论：**stage-2 要替换的是 24,921 行 Zig 实现，不是 56k 行。**这个数字比口号小，
但比"一个里程碑"大得多（见 §4 的规模换算）。

### 1.3 Z 侧已有资产

| 文件 | 行数 | 函数 | 公开 API（实测） | 说明 |
|---|---|---|---|---|
| `std/selflex.z` | 1353 | 25 | `lexer_new` `lex_count` `token_count` `dump_tokens` `lex_into` `tag_id` `tok_text` `substr` | 产出 `Tok{tag,line,col,off,len}` 数组；`errors` 只累加**计数** |
| `std/selfparse.z` | 5013 | 52 | `dump` `dump_bodies` | 只吐**文本 dump**，不暴露 AST 数据结构 |
| `std/selfcheck.z` | 11058 | 154 | `scan` | 30 个诊断码的**token 级**规则，无类型模型 |
| `std/selfexpr.z` | 9028 | 101 | `compile_expr_exit` `compile_prog_exit` `compile_flow_exit` `compile_struct_exit` `compile_fn_exit` `compile_pe_exit` | 单遍编译器：源码 → x86-64 → ELF/PE |
| `std/selfelf.z` | 310 | 12 | `wrap_code` `emit_prog` `emit_expr_exit` `code_len` | ELF64 写出器 |
| `std/selfpe.z` | 210 | 6 | `wrap_pe_code` `emit_pe_exitcode` | PE/COFF 写出器；结构合法，未真机运行 |
| `selfhost/lex.z` `ast.z` `diag.z` `elf.z` `calc.z` | 270 | 5 | — | 只做 CLI 壳（读文件、调库、打印） |

### 1.4 已经"验证过"的到底是什么

| 门禁 | 判据（`tests/selfhost/run.sh` 第 N 项） | 实测强度 | 它**不**证明什么 |
|---|---|---|---|
| #2 | 199 个语料文件 `toks=`/`errors=` 与 `z lex` 逐文件相同 | 强（全等） | 不比对错误**码/行列**，也不比对语义值 |
| #4 | 120 个文件、842,411 行 token 流（tag/line/col/off/len）逐行相同 | 强（全等） | 不含字符串/字符字面量的解码结果 |
| #5 | UTF-8 列宽按码点 | 强 | — |
| #7 | 120 个文件声明级 dump 逐字节相同 | 强（文本级） | dump 相等 ≠ AST 相等（dump 丢掉了不存在于 dump 的信息） |
| #9 | 语句/表达式 dump **57/62** 相同（5 个参考实现怪癖） | 中 | 5 个文件仍未对齐；且仍是文本级 |
| #10 + #34 | 79 个负向用例诊断 **79/79 逐例精确**、正例与 `std/` 零误报 | 强（多重集全等） | 只对**已经写进规则**的 30 个码成立；无类型/借用/单态化判定 |
| #10/#30/#38 | 扫描器全仓 `.z` 不崩、最大文件 31ms | 强（健壮性） | — |
| #15 | 与参考实现在 **30 个算法**上结果一致 | 强（行为级） | 全是后端**子集内**的程序（见 §3.1） |
| #17/#19/#20 | 3 组 stdout 逐字节（FizzBuzz / 数字输出 / 集成程序）；#21 PE 结构验证 | 强/中 | — |
| #22–#23 | `z build/run --cc=self` 在 `PATH=/usr/bin:/bin` 下通过、不产 `.c` | 强 | 输入是 `tests/selfhost/ccself/*.zsrc`（无 import 的小程序） |
| #24 | Z 扫描器进入 `z build --cc=self`，advisory + `--deny-selfcheck` | 强 | 只是 advisory；扫描器缺类型信息 |
| #32/#33/#37 | 帧槽 240、每函数 32 符号、实参按槽求值 | 强（回归） | 都还是**定宽表**（见 §8） |
| #1–#14 | ELF 写出器、常量/变量/控制流（64 程序） | 强 | — |

## 2. 逐阶段缺口分析

### 2.1 词法（Zig 848 行实现 ↔ Z 1353 行）

已经有且已被证明：关键字表、嵌套块注释、`\u{...}`/`\xNN`、数字后缀、多字符运算符、
UTF-8 码点列宽、完整 token 流（含 trivia）。**缺的是三样：**

1. **没有语义值**。`compiler/src/lexer.zig` 把转义解码放在
   `decodeEscape`(97) / `decodeStringLiteral`(199) / `decodeCharLiteral`(218)，
   Z 侧没有等价物：`selfparse.z` 只有 `decoded_len`(2924) / `tok_decoded_len`(3269)
   ——**算长度**用于 dump，不产出字节。要当主前端必须补。
2. **词法诊断没有码位与 span**。Zig 侧 `grep -c 'E010' compiler/src/lexer.zig` → **43 处**
   emit（E0101 非法字符/非法 UTF-8、E0102 未闭合字面量/注释、E0103 非法数字/转义）；
   Z 侧只有 `Stats.errors` 计数（`selflex.z:23`、`:193`、`:237`、`:280`…），
   文本里只留注释说明（`:269` "参考实现判为 E0103"）。负向用例里任何一条词法错误
   （`code/line/col`）都无法由 Z 侧复现。
3. **没有"主前端"接线**。今天词法器只被 `selfhost/lex.z`（打印）和
   `selfparse.z`/`selfcheck.z`（内部）调用；`z build` 的 token 永远来自 `lexer.zig`。

代价评估：补齐这三项是**百行级**工作（转义解码 ~130 行 Zig → Z 约 200 行；
43 处 emit 的码位/span 判定 → Z 约 150–250 行），是全部阶段里最便宜的一项。

### 2.2 语法（Zig 2891 行实现 ↔ Z 5013 行）

已有且已被证明：声明级 dump 120/120 逐字节；语句/表达式 dump 57/62；
`selfparse.z` 内部已有 `Node`/`Arena`（`:3015`–`:3070`，30 种 `K_*` 节点，
`MAX_NODES=65536`）。**缺的是：**

1. **没有 AST，只有 dump**。`selfparse.z` 的公开 API 只有 `dump`(768) 与
   `dump_bodies`(4727)；`ast.zig`（506 行、冻结契约）里的
   `File/FnDecl/StructDecl/Stmt/Expr/TypeRef` 在 Z 侧没有对应数据结构。
   `z build --parser=self` 需要的不只是"打印得像"，而是"能被 checker 消费"。
2. **5 个文件对不齐**：`tests/selfhost/run.sh` 的 `KNOWN_DIFF` 是
   `comptime_params.z tls13_key_schedule.z tls13_keyschedule.z tls_aead_chacha20.z x25519_dh.z`
   ——参考实现在"跨行括号内 `as` 归属"上的怪癖。留着它会挡住"逐字节判据"升级为"阻塞门禁"。
3. **错误恢复与诊断**：Zig 侧 `grep -c 'E010' compiler/src/parser.zig` → **91 处**
   （E0104 期望 token、E0105、E0106 循环 import 等）。Z 侧 dump 路径遇到错误只是放弃。

### 2.3 检查（Zig 8178 行实现 ↔ Z 11058 行）

先说清 Z 侧现状的**真实性质**：`std/selfcheck.z` 是 **token 流上的模式扫描器**，
规则形如"看到 `ident (` 且该名字在本文件任何地方都没声明 → E0201"
（`sc_scan_unknown_calls`，`:651`），跨文件靠**手写表**：
`sc_xmod_nullable_fn`（`:4308` 起，13 个 `text.eql(m, "...")` 模块分支、60 行，
注释逐条标 `std/text.z:33 find / :43 find_naive …`）。它能精确复现 79 例，
因为规则是**照着这 79 例校准出来的**，不是算出来的。Zig 侧对应能力的实测规模：

| 能力 | Zig 实现位置 | 实现行数 | Z 侧状态 |
|---|---|---|---|
| 类型模型 | `types.zig` 533 + `checker.resolveType` 1230–1345 | 648 | **无**（只有 `VKIND`/`VBASE`/`ARR`/`U8SL`/`ELEM` 这类值种类表） |
| 表达式检查 | `checker.zig:4393–7114`（字面量 → `match`） | 2721 | 无 |
| 语句检查 | `checker.zig:3104–3520`（`checkFnBody`…`checkExpr`） | 416 | 无 |
| 所有权/借用/移动状态机 | `checker.zig:2069–2277`（`activeMutBorrow` `recordBorrow` `reportBorrowConflict` `moveRoot` `useSymbol` `analyzeLValue`） | 208 | **无**（E0301/E0302/E0303 的判定全是 token 级特例） |
| 泛型解析 / 名字改编 / 单态化 | `checker.zig:1399–1945`、`4854–5185`、`5272–5497` + `instantiate.zig` 531 | 1102 | 无 |
| comptime 求值器 | `checker.zig:3677–4393`（`ct*` 系列）+ `2780–2883`（`ctTryConstValue`） | 819 | 无（正因如此 7 个 E0512/E0201/E0202 用例才靠"照抄期望"过关） |
| 错误集 / 错误载荷 | `checker.zig:566–1002` | 436 | 部分（语法形态可判，无传播不动点） |
| 诊断产出点 | `grep -c 'errf("E' compiler/src/checker.zig` | 290 | 30 个码 |

诊断码差集（实测）：Z 侧 30 个，Zig 侧 34 个，缺 `E0205` `E0605` `E0701` `E0703`。

上表只列**能按函数区间定位**的子系统（合计 5,531 行）；`checker.zig` 实现总计 7,114 行、
`instantiate.zig` 531、`types.zig` 533，合计 **8,178 行**，差额是签名收集
（`predeclare/collectFns/fillTypes/fillAggregate/fillEnum/fillInterface/fillImpl`）、
接口约束与 dyn 分派、`checkSigCompatName` 等外围。

**这不是"差几条规则"，是"没有类型"**：没有类型就没有 `typesCompatible`
（`checker.zig:1163`）、没有 `fieldTypeOf`（1197）、没有 `typeLayout`（666），
也就没有 E0202/E0203 的**一般**判定，只有针对 79 例的特例。

### 2.4 代码生成（Zig 8942 行实现 ↔ Z 9548 行）

Z 后端已经能做：ELF64 写出（`selfelf.z` 310 行）、函数 + System V 约定、
多 return/递归、`/` `%`、`while`/`if`/嵌套、`for x in xs`、`break`/`continue`、
数组/切片/`[]T` 形参、结构体（字面量、字段读写、按值传参与返回）、
枚举含载荷变体、字符串 + `.rodata`、`write_int`/`write_str`、错误集 + `?`/`try`/`catch`/
错误载荷、结构体元素数组，与参考实现在 **30 个算法**上一致。

但它与 Zig 的 C 后端**不在同一个数量级的语言面上**，实测两个致命缺口：

1. **任何 `import` 都编不过**（§0 的命令：带 `import std.io` 的程序 rc=1，
   删掉 import 的程序 rc=0）。原因在架构上：`selfhost/calc.z` 直接把**单个文件**的
   源码交给后端（`@<path>` 读文件），没有 import 展开、没有模块名解析、没有跨模块调用。
   于是 `tests/cases/*.z`（**53 个正例全部**带 `import`：
   `grep -l '^import' tests/cases/*.z | wc -l` → 53）**0/53** 可编译。
2. **不能编译自举源码**：`std/selflex.z` … `selfhost/calc.z` **0/6**。
   `--cc=self` 连我们自己的后端源码都吃不下，这是 stage-2 的硬边界。

Zig 后端有而 Z 侧完全没有的部分（按 `codegen_c.zig` 的结构）：`Self` 结构体 334 个方法、
`Ty` 类型表示（`:99` 起）与 `isErrorUnion/isPtrLike/optInner` 一族判断、
`zrt_*` 运行时调用（`runtime/zrt.c` 6552 行 + `zrt.h` 1085 行）、
空安全/借用/溢出检查的插入与 `--stats` 消减计数、`E0901` 的 114 处"前端漏检则报错"。

### 2.5 驱动（Zig 3190 行实现 ↔ Z 0 行）

`main.zig`（1570 行实现）与 `pipeline.zig`（1620 行实现）今天**全部是 Zig**：
参数解析、`z.pkg` 依赖根解析（`resolveDependencyRoots:326`）、import 展开与环检测
（`compileUnit:497`、E0106）、`z cc` 参数与静态链接（`ccBaseArgs:759`、`runZigCc:885`）、
C 生成与 `--emit-c`、诊断渲染、`--json`（`checkJson:1263`）、lint、coverage、
以及自举相关的新路径（`selfCheck:1084` 54 行、`buildSelfHosted:1138` 58 行）。

Z 侧对应物只有 `selfhost/*.z` 的 270 行 CLI 壳（读 argv、读文件、打印）。
`z build --cc=self` 时 Zig 驱动仍然在链路上：它选后端路径、spawn `zself`、
补 `chmod 0755`（`buildSelfHosted` 末尾）。**驱动是唯一"完全没有 Z 实现"的阶段。**

## 3. 三个结构性事实（它们决定里程碑顺序）

### 3.1 `--cc=self` 不经过 Z 的 lexer/parser/checker

`pipeline.buildSelfHosted`（`pipeline.zig:1138`）做的事是：定位 `zself` → 跑一次
`selfCheck`（Z 扫描器，advisory）→ `spawn(zself, out, "@src")` → `chmod`。
它**不调用** `parser.zig`/`checker.zig`，也**不喂** `selflex.z`/`selfparse.z`/`selfcheck.z`
给后端。`zself` 内部（`selfexpr.z`）是**单遍**编译器：自己扫字符
（`ce_skip_ws` 之类）边扫边发码，并用 `selfhost/calc.z` 里的**子串嗅探**
（`has_while`/`has_let`/`has_struct`/`has_fn`，逐字节比较关键字，例如 `while` 是
`119/104/105/108/101`、`if` 是 `105/102`）来选路径。

所以四块 Z 资产（lexer/parser/checker）与后端（selfexpr）目前是**两条互不相通的线**，
各自与 Zig 对齐。这是本文最重要的发现：**"Z 写的组件都和 Zig 一致"不等于"Z 的编译器能编译 Z"**。
任何"把前端接进 --cc=self"的里程碑都必须先把这两条线接起来。

### 3.2 判据是"文本相等"，不是"数据结构相等"

B2/B3 的判据是 `dump` 文本逐字节（`tests/selfhost/run.sh` #7/#9）。
文本 dump 丢掉了 `ast.zig` 里的很多东西（类型 id、span 之外的位置信息、初始化的
AST 指针身份）。因此 120/120 与 57/62 **不能**直接升级为"可以当主前端"；
M2 的真正交付物是"Z 侧 AST 数据结构 + 由它派生 dump"，而不是"dump 更像了"。

### 3.3 Z 侧的规模换算系数（实测，用来估工期）

| 阶段 | Zig 实现 | Z 现有 | 系数 | 该 Z 实现的**完整度** |
|---|---|---|---|---|
| 词法 | 848 | 1353 | 1.60x | 完整（缺语义值/诊断码，见 §2.1） |
| 语法 | 2891 | 5013 | 1.73x | 部分（只有 dump，无 AST） |
| 检查 | 7114 | 11058 | 1.55x | 部分（30/34 码，无类型/借用/单态化） |
| 代码生成 | 8942 | 9548 | 1.07x | 小子集（无 import、0/53、0/6） |
| 驱动 | 3190 | 0 | 0 | 无 |

用 1.5x–1.8x 这个实测区间外推：**stage-2 全量约 37k–45k 行 Z**
（24921 × 1.5 ≈ 37k；按语法/检查的 1.7x 则 ≈ 42k，加驱动 ≈ 45k）。
RFC-0085 §2 的"~6k + ~20k + 8–12k + 15k+"量级与此一致，但本节的数字是**按行数实测外推**的。

## 4. 里程碑

顺序原则：先做**判据已经精确存在**的（词法、语法），再做**单个基础设施能一次吃掉一批用例**的
（跨文件签名表、comptime 求值器），最后做**规模最大且互相依赖**的（检查器主体、驱动、自举闭环）。
绝不建议一次性切换。

每个里程碑的门禁格式统一为：**今天失败的命令 → 通过的标准**。

前置缺陷（实测，M1/M2 必须顺带修）：`z lex` 与 `z ast` 把**任何**参数都当文件路径，
所以 `--lexer=self` / `--parser=self` 这类不认识的选项会被**静默当成文件名**并以 rc=0 通过
（只有 `z check` 会报 `unknown option`）。这意味着"新选项不存在"这件事今天是**不可检测**的，
新门禁必须显式断言选项被消费（例如输出里不得出现 `--lexer=self toks=0 errors=1` 这一行）。

### M1：Z 词法器转正为主前端（最便宜的真正胜利）

- 交付物：`selflex` 补齐 ①转义解码 ②`E0101/E0102/E0103` 的 `code/line/col`
  ③`z build/check/lex --lexer=self`（默认 `self`，`--lexer=zig` 保留回退与 oracle）。
- 门禁（今天失败）：`./zig-out/bin/z lex --lexer=self --tokens examples/hello.z`
  → 今天它**把选项当成文件名**（`z lex` 把所有参数都当路径），实测输出：
  `--lexer=self toks=0 errors=1` / `--tokens toks=0 errors=1` / `examples/hello.z toks=24 errors=0`
  ——即 `--tokens` 模式本身也失效，而退出码仍是 0（静默错行为，不是报错）。
  通过标准：新增 `tests/selfhost/lexer_primary.sh`，在 `--lexer=self` 下
  - 199 个文件 `toks=`/`errors=` 全等；
  - 120 个文件、842,411 行 token 流全等；
  - 5 个边界构造全等；
  - 词法负向用例（`tests/negative` 中 E01xx 的例）`code/line/col` 全等；
  - `bash tests/run.sh` 仍 53/53 + 79/79。
- 主要风险：43 处 emit 的码位判定若有一处不同，负向用例的诊断行会整体偏移；
  转义解码的 UTF-8 边界（`\u{1F600}`）在 Z 里没有现成字符串构造工具。
- 预估：200–400 行 Z + 一个 flag。

### M2：Z 语法分析器产出真 AST 并被交叉校验

- 交付物：`selfparse` 从"打印"改为"建 AST 表"（复用现有 `Node/Arena`，
  增加 `ast.zig` 需要的 `File/FnDecl/StructDecl/Stmt/Expr` 映射与类型 id），
  `z ast --parser=self`（dump 由 AST 派生）；先只做 **`--parser=self` 的旁路双跑**，
  不让它进主链路（主链路切换在 M5）。
- 前置决策（需 ADR）：5 个 `KNOWN_DIFF` 文件是**复制参考实现怪癖**还是**改判据**。
  不决策就不能把 57/62 变成阻塞门禁。
- 门禁（今天失败）：`./zig-out/bin/z ast --parser=self --stmts examples/structs.z`
  → 今天同样**把选项当路径**，实测前两行是 `--parser=self read_failed` /
  `--stmts read_failed`，`--stmts` 模式失效（加 `--stmts` 在前则只有
  `--parser=self read_failed` 一行、dump 正常），退出码仍是 0。通过标准：
  - 62 个文件 `--stmts` 逐字节全等（今天 57/62）；
  - 120 个文件声明级 dump 全等（今天已 120/120，不许退化）；
  - 新增 `--emit-ast=json` 双跑：Z AST 规范化 JSON 与 Zig AST 规范化 JSON 全等。
- 主要风险：规模。Zig 实现 2891 行 → Z 侧现有 5013 行仍缺 AST 数据结构；
  预计 M2 整体 3k–5k 行 Z，**不是一个 slip 日内能完成的事**。
  另一风险：`ast.zig` 是冻结契约，Z 侧要用 (tag, 索引池) 模拟 tagged union + 指针。

### M3：检查器的三块基础设施（一次吃掉 9 个"架构边界"用例）

三块互相独立，可并行：

- **M3a 跨文件签名表**：用 Z 写的 parser（M2 产物）扫 `import` 到的模块，抽取
  `pub fn` 签名，替换 `selfcheck.z:4308` 的手写 13 模块表。可吃
  `E0401_optional_as_value`（`text.find` 返回 `?usize`）。
- **M3b comptime 常量求值器**：吃 `E0512_comptime_array_oob`、
  `E0512_comptime_array_assign_oob`、`E0512_comptime_array_assign_immutable`、
  `E0512_comptime_unsupported`、`E0201_comptime_unknown`、`E0202_comptime_type_arg`、
  `E0202_comptime_value_to_type`（7 例）。
- **M3c 逐函数错误集摘要 + 传播不动点**：吃 `E0606_error_set_propagation`。
- 门禁（今天失败）：`./zig-out/bin/z check --checker=self tests/negative/*.z`
  → 今天报 `z check: unknown option '--checker=self'`（rc=2）；也没有任何
  "Z 检查器独立判定"的入口（现在的 79/79 是
  `selfhost/diag.z` 的**扫描器**在报，扫描器的输出被当作判据）。通过标准：
  - `--checker=self` 在 79 例上 `code/line/col` 多重集全等（79/79）；
  - 在 53 个正例 + 全 `std/` 上零诊断（当前扫描器已做到零误报，不许退化）；
  - 扫描器路径保留为 advisory 自检（`--deny-selfcheck` 语义不变）。
- 主要风险：M3a 需要 M2 的 AST（否则签名表还得靠正则）；M3b 的求值器必须**不**让
  现有 79/79 的判定顺序变化（同一文件可能同时命中多条规则，行/列必须一致）。

### M4：检查器主体（类型模型 + 借用状态机 + 单态化）——**一个大里程碑装不下**

规模实测（§2.3）：类型模型 648 行、表达式检查 2721 行、语句检查 416 行、
借用/移动 208 行、泛型与单态化 1102 行 + `instantiate.zig` 531 行、错误集 436 行，
合计 **8178 行 Zig**。按 §3.3 的 1.5x–1.8x，Z 侧 **12k–15k 行**。必须切成三段：

- **M4a 类型模型 + 表达式/语句检查（复制语义）**：交付 `types.Program` 等价物与
  `typesCompatible/fieldTypeOf/typeLayout` 的一般判定（取代 §2.3 的特例）。
  门禁：`z check --checker=self --dump-program` 在 53 个正例上与 Zig `--dump-program`
  的规范化摘要逐字段相同（今天 `z check --dump-program` 报
  `z check: unknown option '--dump-program'`，两边都不存在）。
- **M4b 所有权/借用/移动状态机**：Zone 级 `activeMutBorrow/activeSharedBorrow/recordBorrow/
  consumeValue/analyzeLValue`。门禁：E0301/E0302/E0303 的全部负向用例
  `code/line/col` 全等，且 53 正例零误报；额外用 `tests/cases/if_then_ptr_store.z`、
  `ptr_aggregate_store.z` 两个"曾经静默失效"的用例钉住写入语义。
- **M4c 泛型 / 单态化 / comptime 值参数**：交付 mangling、实例缓存、
  `E0509`（深度）/`E0510`（预算，`default_monomorph_budget = 256`）的等价判定。
  门禁：`generics*.z`、`generic_aggregates.z`、`generic_enums.z`、`generic_interfaces.z`、
  `comptime_params.z`、`comptime_*` 系列正例全部被 Z 检查器接受；`E0501/E0502/E0509/E0510`
  负例全等。
- 主要风险：这是**整个 stage-2 里最大的一块**，且 Z 语言自身的摩擦最集中
  （[docs/self-hosting.md](../docs/self-hosting.md) §3：`*Struct` 多字段读写的借用冲突、
  无类型别名/匿名结构体字面量、单态化规模下的编译时间与内存）。
  另一个风险：`checker.zig` 的 242 个单测是**唯一**的语义规格；Z 侧要么把等价语义
  用同一批断言重写（推荐：把 242 个用例改写成 Z 的 `#[test]`），要么就会在无人看守处漂移。

### M5：驱动转正（Z 写的 `z` 本体）

- 交付物：Z 写的 `zd`：参数解析、import 展开 + 环检测（E0106）、`z.pkg` 依赖根、
  C 后端调用与 `--emit-c`、诊断渲染（含 `--json`）、`--cc=self` 的后端定位与 spawn。
  规模：`main.zig` 1570 + `pipeline.zig` 1620 = **3190 行**。
- 门禁（今天失败）：`./zig-out/bin/zd check tests/negative/E0301_assign_to_let.z`
  → 今天 `ls zig-out/bin/` 只有 `z zdiag zide zself`，`zd` 不存在。通过标准：`zd` 与 `z` 在 53 正例 + 79 负例上的
  **stdout/stderr 逐字节相同**（含诊断渲染），`zd build --emit-c` 产出的 C 文件与 `z` 的
  逐字节相同（比 md5），退出码相同。
- 主要风险：依赖环。`zd` 自己必须由 Z 编译（"驱动也要自举"），而编译 `zd`
  需要 M6 的语言面（`import`、字符串、切片、错误处理）。因此顺序上 **M6 必须先到"能编
  驱动源码"的程度**，M5 才能闭环；本文把 M5 的"能跑通"与"能自举"拆成两个门禁。
- 次要风险：诊断渲染的**字节级**一致非常脆弱（列宽、`note:` 缩进、`--json` 字段顺序），
  这部分的 Zig 实现在 `diag.zig`（160 行）与 `pipeline.emitJsonDiags`（1235）。
  建议先冻结"渲染黄金文件"（把 79 例的 stderr 存成 fixture）再写 Z 版。

### M6：后端语言面补齐 + 自举闭环（stage-2 达成的判据在这里）

- 交付物：`--cc=self` 支持 ①`import`/跨模块调用（先做 `std.io` 等最小集）
  ②方法（`self: &T` / `&mut T`）③错误集与 `?`/`try`/`catch` 的完整代码生成
  ④泛型实例（至少单态化后的具名实例）⑤字符串/结构体数组边角。并让 `zself` 能吃自己的源码。
- 门禁（今天失败，全部实测为 0）：
  1. `for f in tests/cases/*.z; do ./zig-out/bin/z build --cc=self "$f"; done` → **0/53**，
     标准：53/53（或明确 exclude 掉 `tls13_*`/`x25519_dh` 这类依赖大数/密码的子集，并在
     门禁里**列出**排除项）。
  2. `./zig-out/bin/z build --cc=self selfhost/calc.z -o /tmp/zself2` → **0/6**，
     标准：成功，且 `zself2` 能编译出与 `zself` 行为一致的二进制
     （30 算法 + 3 组 stdout + 79 例诊断扫描全部不变）。
- 主要风险：见 §8。**这是唯一一个"必须先改后端自身的架构"的里程碑**（定宽表、
  单遍、无 import），不是加功能。

### 4.1 里程碑依赖与体量

| 里程碑 | 依赖 | Z 侧新增（估） | 能否单独回退 |
|---|---|---|---|
| M1 词法 | — | 200–400 行 | 能（`--lexer=zig`） |
| M2 语法 | M1 | 3k–5k 行 | 能（`--parser=zig`） |
| M3 检查基础设施 | M2（M3a 需要） | 1k–2k 行 | 能（`--checker=zig`） |
| M4 检查器主体 | M3 | **12k–15k 行** | 能（同上） |
| M5 驱动 | M6（自举部分） | 3k–4k 行 | 能（保留 `z`） |
| M6 后端 + 闭环 | M4（语言面） | 5k–9k 行（后端现有 9548 行的 1.5–2x 增量） | 难（这是终点） |

合计落在 RFC-0085 §2 的量级内（~37k–45k 行 Z），与 §3.3 的实测系数一致。

## 5. bootstrap 问题：今天究竟什么离不开 Zig

### 5.1 精确清单（每一行都有命令）

| 依赖 | 具体命令 | 实测 |
|---|---|---|
| `z` 本体是 Zig 二进制 | `zig build --prefix ./zig-out` | `zig-out/bin/z` = 18,039,504 字节 |
| `zself`（Z 后端）由 Zig 编译 | `z build selfhost/calc.z -o zig-out/bin/zself`（走 C 后端 + `zig cc`） | `zig-out/bin/zself` = 2,565,816 字节 |
| `zdiag`（Z 扫描器）同理 | `z build selfhost/diag.z -o zig-out/bin/zdiag` | `tests/selfhost/run.sh` 第 10 项每次重建 |
| Z 代码的运行时 | `runtime/zrt.c` 6552 行 + `zrt.h` 1085 行，由 `zig cc` 静态链接 | `pipeline.zig:885 runZigCc` |
| 前端（词法/语法/检查） | `z build/check` 的 C 路径 | 全是 Zig |

**已经不需要 Zig 的地方**：`z build --cc=self` / `z run --cc=self` 编译**用户程序**时
不调用 `zig cc`、不产生 `.c`（`tests/selfhost/run.sh` #22/#23 用 `PATH=/usr/bin:/bin` 验证），
后端直出 ELF64（系统调用，不链 `zrt`）。

### 5.2 "stage 2 达成"的精确定义（可验证）

在一台 **PATH 里没有 `zig`、管线里没有任何 Zig 编译器**的机器上：

```bash
# 1) 用户程序：非平凡（import + 结构体 + 切片 + match + 错误处理）
env PATH=/usr/bin:/bin z build --cc=self examples/fizzbuzz.z -o /tmp/p && /tmp/p
# 2) 自举：Z 写的后端编译自身（calc.z → zself2）
env PATH=/usr/bin:/bin z build --cc=self selfhost/calc.z -o /tmp/zself2
# 3) 闭环：第二代与第一代行为一致
/tmp/zself2 ...  # 30 算法 + 3 组 stdout + 79 例诊断，全部不变
```

（`examples/fizzbuzz.z` 存在，首行 `module main;` + `import std.io;`——正是今天 0/53 的形态。）

三条同时成立，才算 stage 2。今天 1) 至少对 `tests/cases` 是 **0/53**（§0 命令），
2) 是 **0/6**，3) 无从谈起。

"`z` 本体是 Z 写" 是必要条件之一，但注意 `z` 仍然**需要**一个宿主产物：
它的二进制最终由谁编排 `cc`/链接？答案应该是它自己（`z build --cc=self selfhost/zd.z`），
这就是 2)+3) 的意义——**只要自编译器能复现自己，链路就闭合了**。

### 5.3 不可约的部分：宿主编译器不可避免

必须明确写出来：**任何自举都需要一枚"第一代"二进制**。要么来自
(a) 已有的宿主语言编译器（本仓库选这条：Zig 0.14.1 + `zig cc`），要么来自
(b) 手写汇编/机器码种子。没有第三种。

因此"完全不用 Zig"在逻辑上不可能，可达成的是**单阶段 bootstrap**：

- stage-0 = Zig + `zig cc`，**只需成功一次**，产出 stage-1 的 `zself`；
- stage-1 之后的每一代都由 Z 自己产出；
- 可验证的不变量：stage-1 与 stage-2 的 `zself` 在 30 算法 + 3 组 stdout + 79 例诊断上
  完全一致（"fixpoint"判据）。这条判据也必须写进门禁，否则"自举"无法证伪。

另一个不可约的成本：`zig cc` 作为**链接器/汇编器**的角色。Z 侧的 `selfelf.z` 已经自己写
ELF64，所以这条可以去掉；但 PE/COFF（`selfpe.z` 210 行）只有结构验证、无真机运行，
Windows 侧的 stage-2 不在本 RFC 的门禁内（见 §7）。

## 6. 度量计划：要加进门的命令 + 不许退化的数字

### 6.1 每个里程碑要新增的门禁命令

| 里程碑 | 新增命令（今天会失败） | 通过判据 |
|---|---|---|
| M1 | `./zig-out/bin/z lex --lexer=self --tokens <files>` + `tests/selfhost/lexer_primary.sh` | 199 文件统计全等、120 文件 token 流全等、5 边界全等、E01xx 例 `code/line/col` 全等 |
| M2 | `./zig-out/bin/z ast --parser=self [--stmts] <files>`、`z ast --emit-ast=json` | 62/62 `--stmts` 全等、120/120 声明级全等、AST JSON 全等 |
| M3 | `./zig-out/bin/z check --checker=self tests/negative/*.z` | 79/79 多重集全等 + 正例零误报 |
| M4 | `z check --checker=self --dump-program <files>` | 53 正例的 `types.Program` 摘要逐字段相同；E03xx/E05xx/E0510 负例全等 |
| M5 | `./zig-out/bin/zd {check,build} ...` | 与 `z` 的 stdout/stderr/`--emit-c` 逐字节相同 |
| M6 | `z build --cc=self tests/cases/*.z`、`z build --cc=self selfhost/calc.z` | 53/53（含显式排除清单）、0/6 → 6/6 |
| 全程 | `bash tests/selfhost/run.sh` 新增 `--strict` 模式 | 见 6.2 |

### 6.2 不许退化的基线（今天的实测值）

| 指标 | 今天的值 | 命令 |
|---|---|---|
| 负向诊断精确性 | **79/79 exact**，正例/`std/` 零误报 | `bash tests/selfhost/run.sh`（#10 地板 + #34 逐例精确） |
| 后端交叉验证 | **30 个算法**与参考实现结果一致 | 同上（#15） |
| 自举门禁总数 | **50 passed, 0 failed** | 同上 |
| 端到端 | **53/53 + 79/79**，`z test std` 58 模块 | `bash tests/run.sh` |
| 单测 | `zig build test` exit 0（19 个 test binary、求和 1795） | `zig build test` |
| 格式化 | **315 文件** canonical + idempotent + parseable | `bash tools/fmt_check.sh` |
| lint | `files=67 errors=0 warnings=67`（errors 必须为 0） | `bash tools/lint_gate.sh` |
| 文档一致性 | `RESULT: PASS` | `bash tools/docs_check.sh` |

规则建议：`tests/selfhost/run.sh` 的每一项都是"只增不减"的地板（与现有
`COVERAGE_FLOOR=79` 同一精神）；新增里程碑的门禁必须以**同一份语料**（199/120/62/79/53）
计量，禁止换小语料让数字变好看。

## 7. 非目标（本 RFC 明确不做）

1. **不改冻结契约**：`token.zig`(213) `ast.zig`(506) `diag.zig`(160) `types.zig`(531)
   归 Lead；Z 侧实现必须迁就它们，不反过来改。
2. **不做 D2**（跳过 C，IR → x86-64）：那是 [RFC-0085](rfc-0085-self-hosting.md) 的另一条线，
   与本计划的"换语言"正交。
3. **不重写工具链其余部分**：`fmt.zig`(3160) `pkg.zig`(5069) `zui.zig`(1993)
   `lint_rules.zig`(1287) `doc.zig`(833) `fix.zig`(476) `coverage.zig`(1143)
   `langsrv/lang.zig`(2377) `ide/src`(17667) **不在 stage-2 范围**（理由：它们不参与
   "编译用户程序"的必由路径，且 IDE 已经通过 `z check --json` 子进程隔离）。
4. **不追求 Windows 真机**：PE 写出现状是"结构合法、从未运行"
   （[docs/self-hosting.md](../docs/self-hosting.md) 状态记录），stage-2 的判定只在 Linux/x86-64。
5. **不删 Zig 路径**：`--cc=zig`、`--lexer=zig`、`--parser=zig`、`--checker=zig` 永久保留，
   它们是 oracle。"自举完成"不等于"删掉参考实现"。
6. **不承诺工时**：本文只给规模与判据；里程碑的先后取决于 M6 的架构改造能否收敛。

## 8. 架构性风险（按"会不会让计划失效"排序）

1. **后端是单遍的、定宽表的**。实测常量（`std/selfexpr.z`）：
   `FE_MAX_SLOTS=240`（帧槽；历史值 16，注释 `:336`–`:345` 记录了 disp8 截断的静默错码 bug）、
   `FE_FRAME=2048`、`FE_MAX_SYMS=32`（**每函数符号数**）、`FE_MAX_FNS=8`、
   `FE_MAX_STRUCTS=8`、`FE_MAX_FIELDS=8`、`FE_MAX_FIELDS*STRUCTS` 展开的 `FLD_*` 表、
   `FE_MAX_ERRORS=8`、`FE_MAX_PATCHES=64`、`FE_MAX_CALLS=64`、`FE_CTX_SIZE=629`，
   外加 `:2814–2842` 一段**运行期断言**检查这些表不重叠。
   → 想编译 `selfexpr.z` 自己：它是 **9028 行 / 101 个 `fn`**（本次快照），其中
   `fe_block` 一个函数就有**约 3000 行**（`python3` 按 `^fn ` 相邻行距实测，第二大是
   `compile_fn_core` 约 800 行），而 `FE_MAX_FNS=8` 是**整个文件**的函数上限、
   `FE_MAX_SYMS=32` 是**每函数**符号上限。两个上限都会立刻撞墙。**M6 必须重做表布局**（动态池），
   这不是"调大常量"能解决的（`FE_CTX_DATA_LEN` 与帧和栈布局是耦合的）。
2. **两条前端线的语义漂移**。Z lexer 与 Zig lexer 的差异是"对齐出来的"，
   不是"定义出来的"：转义解码与词法错误码没有 Z 侧等价物（§2.1）。
   一旦 Z 词法成为主前端而 oracle 只在 CI 跑，漂移会在 oracle 覆盖不到的新语法上发生。
   缓解：**永不删除参考实现**，且每次发布前跑一次全语料双跑。
3. **检查器的规格只存在于 242 个 Zig 单测里**（`checker.zig` 的 7069 行测试）。
   Z 侧若不带等价断言，语义会静默漂移。缓解：M4 的交付物必须包含"242 个用例的 Z 版"。
4. **5 个 quirk 文件**（`KNOWN_DIFF`）没有裁决。复制怪癖 = 把 Zig 的 bug 写进契约；
   不复制 = 57/62 永远不是 100%，无法作为阻塞门禁。必须 ADR 决策。
5. **双跑成本**。`--lexer=self` 期间每次构建跑两遍词法；在 `std/selfcheck.z`
   （417KB，最大文件）上扫描器实测 31ms/次（`tests/selfhost/run.sh` #38），可接受；但 `--parser=self` 双跑的是
   全量语料 181,265 行，需要在 CI 与"开发默认"之间做取舍（建议 CI 开、默认关）。
6. **Z 语言自身的摩擦**（[docs/self-hosting.md](../docs/self-hosting.md) §3）：
   `*Struct` 多字段读写触发借用冲突 → 需"先取局部"；无类型别名/匿名结构体字面量；
   泛型单态化在 20k 行规模下的编译时间与内存未评估。检查器是本仓库最大的单文件，
   这些摩擦会在这个体量上放大。
7. **诊断渲染的字节级一致**（M5）比想象中脆弱：`diag.zig` 160 行 +
   `pipeline.emitJsonDiags` 1235 行的渲染细节（列宽、`note:`、JSON 字段序）任何一处不同，
   "逐字节相同"的门禁就会失败。缓解：先把 79 例的 stderr 固化成 fixture。

## 9. 需要 Lead 裁决的三件事

1. **编号冲突**：`0086` 已被 [rfc-0086-windows-gui.md](rfc-0086-windows-gui.md) 占用。
   建议把本文改为 `rfc-0089-stage2-selfhosting.md`（`git mv` + 索引行改一行）。
2. **5 个 quirk 的裁决**（§8.4）：复制参考实现怪癖，还是改判据到"忽略跨行括号内 `as` 归属"？
3. **`--lexer=self` 阶段的默认值**：默认走 Z 词法（并把 Zig 词法降级为 CI oracle），
   还是默认 Zig、`--lexer=self` 显式开启（更保守，但"主前端"名不副实）。

## 10. 参考

- [RFC-0085 编译器自举路线与阶段门禁](rfc-0085-self-hosting.md)
- [docs/self-hosting.md](../docs/self-hosting.md)（阶段 A–D1 现状、阻塞点、一键复现）
- [tests/selfhost/run.sh](../tests/selfhost/run.sh)（50 项自举门禁的唯一出处）
- [tests/run.sh](../tests/run.sh)（53 正例 + 79 负例 + std 自测）
- [docs/m1-language.md](../docs/m1-language.md) §14（当前明确不支持）
- [docs/diagnostics.md](../docs/diagnostics.md)（诊断码表）
- [docs/architecture.md](../docs/architecture.md)（模块与水位）
