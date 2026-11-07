# RFC-0014: 标准库扩展 v1（集合 / JSON / 时间 / 编码 / 随机 / 进程 / 文件）

- 状态：**已实现（M2-13，2026-11-06）**
- 关联规范：§14.1（标准库：内存/集合/文本/时间/编码/随机/进程/文件系统）、§3.3（String/Vec/
  ArrayList/集合约束）、§14.2（文本编码/Unicode 边界）、§19.1 测试
- 前置：M2-9b（通道/原子）、M2-11（runtime static slot/随机/wall clock）、M2-10（HTTP）

## 目标（M2-13 最小、无第三方依赖）

1. **集合**（`std/collections.z` 扩展，沿用 Arena/显式分配器）：
   - `Vec<T>`：`vec_new<T>(cap) -> !Vec<T>`、push/pop/get/set/len/capacity/clear、`as_slice()`；
     动态增长（倍增），OOM/超限错误；
   - `StringBuilder`：追加 str/char/i64/f64/布尔、`build()` 返回 `[]u8`；
   - `StrMap<V>` / `I64Map<V>`：开放寻址哈希表（str 键 FNV-1a/SipHash-lite；i64 键混合），
     get/put/remove/contains/len，固定容量倍增；**不给泛型 HashMap<K,V>**（M2 无 trait/Hash 泛型约束，
     文档标注 M3 用泛型约束实现）。
2. **JSON**（`std/json.z`）：
   - `Json` 标签联合（null/bool/i64/f64/str/array/object，数组/对象用 arena 分配的切片）；
   - `parse(arena, text) -> !Json`：RFC 8259 基本子集（字符串转义含 `\uXXXX` 到 UTF-8、
     数字、true/false/null、数组/对象、深度限制 128、尾随内容报错）；
   - `render(json, buf) -> usize`：紧凑输出（字符串转义、数字格式）；
   - 便捷访问器：`get(key) -> ?Json`、`at(i) -> ?Json`、`as_i64/as_f64/as_str/as_bool`。
3. **时间**（`std/time.z`）：`now_ns()`、`wall_clock_ns()`、`sleep_ns()`；`Instant`（单调）；
   `CivilDate` 转换（days since epoch → y/m/d，Howard Hinnant 算法）与 `format_iso8601(ns, buf)`；
   时长常量。
4. **编码**（`std/encoding.z`）：`hex_encode/hex_decode`、`base64_encode/base64_decode`
   （标准字母表 + `=` padding，RFC 4648；解码非法输入报错）。
5. **随机**（`std/rand.z`）：`rand_u64()`、`rand_i64(min,max)`（拒绝采样避免偏置）、`rand_below(n)`、
   `shuffle_i64(slice)`（Fisher–Yates，用 rand）。
6. **进程**（`std/process.z`）：`args() -> []str`（需 runtime argv 捕获）、`env(name) -> ?str`、
   `exit(code) -> noreturn`（runtime `zrt_exit`）；`cwd(buf)` 可选。
7. **文件**（`std/fs.z` 最小）：`read_file(arena, path) -> ![]u8`、`write_file(path, bytes) -> !void`、
   `exists(path) -> bool`、`read_line` 不做；错误集 `FsError{not_found, denied, io, too_large}`；
   单文件 ≤16MiB 上限（防 OOM）。

**不做（M3）**：通用泛型 HashMap/HashSet（需约束/trait）、Unicode 全文属性/分词、正则、
压缩（zlib/deflate）、目录遍历/权限/符号链接、异步文件 IO、locale 时间格式。

## runtime 增补（`runtime/zrt.h`）

```c
void    zrt_set_args(int argc, char** argv);   /* codegen main 启动时调用 */
size_t  zrt_argc(void);
zstr    zrt_arg(size_t i);                     /* i>=argc -> 空 */
zstr    zrt_env(zstr name);                    /* 不存在 -> 空 */
void    zrt_exit(int32_t code) __attribute__((noreturn));

int64_t zrt_file_read(zstr path, uint8_t* buf, size_t cap);   /* >=0 字节数；<0 错误码 */
int64_t zrt_file_write(zstr path, uint8_t* buf, size_t len);
int64_t zrt_file_size(zstr path);
int32_t zrt_file_exists(zstr path);            /* 1/0 */
```

- 文件 IO 用 `fopen/fread/fwrite/fclose`（musl 静态可用）；错误码 `ZRT_ERR_FILE_*`。
- `zrt_set_args` 由 codegen 在 `main` 开头调用（argv 必须持久，点向进程 argv，不复制）。
- 退出用 `exit(code)`，不跑 C atexit（Z 无全局析构，M2 无隐式 drop）。

## 测试与门禁

- 每个模块 `#[test]`（`./z test std`）+ 文件模块自测：JSON roundtrip/非法输入、Vec 增长、
  StrMap 冲突、hex/base64 roundtrip/非法、时间日期转换（epoch 0 / 闰年 / 已知日期）、
  rand 范围/边界、process args（e2e 脚本传参）、fs 读写/不存在。
- e2e `tests/stdlib_extra/run.sh`（独立脚本，避免污染 tests/cases 的 stdout 约定）：
  - `program.z` 读 args/env、读写临时文件、JSON parse/render、base64/hex roundtrip、
    Vec/StrMap/StringBuilder、时间格式断言（固定 ns → 已知日期）、随机范围；
  - 一次性比对输出（3 次稳定）；
  - fs 错误路径（不存在 → `FsError.not_found`）。
- 回归：`zig build test`、`tests/run.sh`、fmt、benchmarks 全绿；`./z test std` 数量上升。
- CI：`tests/stdlib_extra/run.sh`。

## 限制

- 集合为固定/可增长但无 GC：Vec/Map 显式 `free()`（Arena 场景随 arena 释放）；
- JSON 数字统一 i64 或 f64（无任意精度）；字符串按 UTF-8 字节处理，`\u` 代理对正确合并；
- 时间无时区数据库（仅 UTC/ISO8601）；文件 IO 无目录遍历/权限位；
- 进程无 signal/子进程（M3）；env 只读。

---

## 实现记录（M2-13 落地）

- runtime：`zrt_set_args/argc/arg`（codegen main 捕获）、`zrt_env`（getenv 视图）、`zrt_exit`
  （noreturn）、`zrt_file_read/write/size/exists`（whole-file ≤16MiB，错误码 -4001..-4005）；
  C 自测 **274 checks / 0 failures**（含 fork+waitpid 验证 exit 码）。
- codegen：普通与 test-mode main 均 `int main(int argc, char** argv)` + `zrt_set_args(argc, argv);`；
  `-Werror` 0 warning。
- std/collections.z：`Vec<T>`（`*mut u8` 缓冲 + `*(ptr+i)`）、`StringBuilder`、`StrMap<V>`/`I64Map<V>`
  （线性查找；开放寻址待 checker 支持类字段指针算术，M3）；自测 5 项。
- std/json.z：`Json` tag 结构体、`json_parse`（RFC8259 子集/转义/`\uXXXX`+代理对/深度 128/
  尾随报错）、`json_render`、`json_get/at/as_*`；自测 2 项。
- std/time.z（Instant/ISO8601 UTC/Hinnant 日期转换）、std/encoding.z（hex/base64 + EncError）、
  std/rand.z（拒绝采样/洗牌）、std/process.z（argc/arg/env/exit）、std/fs.z（read/write/exists/size + FsError）。
- e2e `tests/stdlib_extra/run.sh`：**22 passed / 0 failed**（args/env/临时文件 JSON/hex/base64/
  集合/ISO8601 已知日期/rand 边界/fs 错误路径；3 次输出一致）。
- 回归：`./z test std` 21 passed；`tests/run.sh` 27/27+42/42；全 std 合并 import 无 E0201。
- 限制：M2 语言限制导致部分 API 形态（fs_read 返回 str 视图、write/encoding 用 `*mut u8` 缓冲、
  StrMap/I64Map 线性查找、JSON/encoding 缓冲不深释放、f64 6 位小数）；无时区数据库/目录遍历/
  权限/符号链接/子进程（M3）。
