# RFC-0038: 跨目标构建矩阵 + std.compress fixed-Huffman 编码

- 状态：**已实现（M3-21，2026-11-08）**
- 关联规范：§7.4.2（平台检查/构建矩阵）、§14.1（std.compress 编码）
- 前置：RFC-0029（平台检查矩阵）、RFC-0037（stored 编码）、RFC-0032（compress 解码）

## 1. 跨目标构建（§7.4.2）

- `pipeline.BuildOptions.target: ?[]const u8 = null`：设置后 `zig cc -target <triple>`（生成 C 与
  runtime 对象同 target）；musl 保留 `-static`（自包含静态 ELF），gnu 不传 `-static`（动态 glibc）；
  null 完全保持 host 行为（x86_64-linux-musl 静态）。
- CLI：`z build --target <triple>`（known triples 校验与 `z check --target` 共用；未知 → exit 2）。
- **真实矩阵（`bash tools/check_cross_build.sh` → `tests/cross_build.md`）：6/6 组合 OK**：
  | target | hello | comptime_blocks | e_machine | 链接 |
  |---|---|---|---|---|
  | x86_64-linux-musl | OK | OK | x86-64 | static |
  | x86_64-linux-gnu | OK | OK | x86-64 | dynamic (`/lib64/ld-linux-x86-64.so.2`) |
  | aarch64-linux-musl | OK | OK | aarch64 | static |
- 证据：pipeline **479**（+1：默认 host ELF machine=62 + 三 target 构建并解析 ELF e_machine
  62/62/183）；`--quick` 3/3；host `z build/run` 行为不变；runtime/zrt.c 无需 aarch64 特判。
- 限制：无交叉**运行**（需 qemu-user，仅验证构建 + ELF machine/链接形态）；gnu 产物动态依赖目标
  glibc；未测 Windows/macOS/其它架构；target 不改变源码语义/安全检查。

## 2. std.compress fixed-Huffman 编码（stdlib）

- LZ77：3B 最小匹配、32KB 窗口、hash 链（4096 桶、链长上限 32）、匹配 ≤258；fixed Huffman 码表
  （literal 8/9/7/8b、长度码 257-285 + extra、距离码 5b + extra、结束码 256）；BitWriter LSB-first
  位打包 + cap 检测。
- API：`compress_gzip_encode_level(src,dst,cap,level)` / `compress_zlib_encode_level(...)`：
  `0`=stored（兼容）、`1`=fixed、其它 → `error.bad_block`；既有 `compress_*_encode` 保持 level 0
  兼容（缺省策略文档说明）。
- 真实 ratio（2048B `abcd` 重复）：fixed **encoded=37（1.8%）** vs stored 2071；往返 decode 一致；
  python `gzip.decompress`/`zlib.decompress` 独立解压通过；自测 **20**（+6）；stdlib_extra **82/82**
  （+4：fixed 往返/ratio<0.5/python gzip+zlib 校验，3 次稳定）。
- 限制（M4）：仅 fixed（无 dynamic Huffman/码长优化/level 2-9）；LZ77 链长 32/4096 桶（简单策略，
  ratio 非最优）；单 member/无 preset dict；`level` 缺省仍为 0。

## 3. 门禁

- `zig build test` rc=0（1567）；run.sh **35/35 + 59/59**；专项 e2e 全绿（stdlib_extra 82、http 40×3、
  fastcgi 12、otlp 21、observability 18×3 等）；fmt **208 文件**；docs_check PASS；coverage gate PASS；
  code_size PASS；lint gate 44 文件 0 error/18 warning；跨构建矩阵 6/6。
