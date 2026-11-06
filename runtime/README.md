# runtime/ — Z M1 C runtime (`zrt`)

OWNER: backend. The C backend emits one self-contained `.c` translation unit;
`pipeline.zig` compiles it together with `runtime/zrt.c` using `zig cc` and
links a single binary. Generated code `#include "zrt.h"` (`-I runtime`).

## Build & self-check

```bash
export PATH=/home/ZLanguage/.toolchain/bin:$PATH

# The exact -Werror gate required by the task:
zig cc -std=c11 -O2 -Wall -Wextra -Werror -c runtime/zrt.c -o /tmp/zrt.o

# Differential/unit tests for the runtime (SIMD vs naive search, UTF-8, ...):
zig cc -std=c11 -O2 -Wall -Wextra -Werror runtime/zrt.c runtime/test_zrt.c \
    -I runtime -o /tmp/zrt_test && /tmp/zrt_test
# -> zrt tests: 533 checks, 0 failures
```

`zig cc` targets the host CPU by default, so the runtime is additionally
compiled with the AVX2 path on AVX2 hosts (`-mavx2` optional, SSE2 is the
portable baseline). Both `zrt_str_find_at` paths are exercised differentially.

## Exports (contract for stdlib / codegen)

| Symbol | Meaning |
|---|---|
| `zstr` | `{ const uint8_t* ptr; size_t len; }` — Z `str` / `[]const u8` (§13.3) |
| `zrt_panic(zstr)` | zero-alloc, zero-format panic to stderr + `abort()` (§13.5) |
| `zrt_print/println/i/u/f/b/ch` | `@print*` builtins |
| `zrt_alloc/free` | `@alloc`/`@free`, 16-byte aligned |
| `zrt_arena_*` | minimal bump arena (std.mem may use it or its own) |
| `zrt_str_find_simd(zstr, zstr) -> isize` | **canonical team ABI (lead v1.2)**, `-1` = not found |
| `zrt_str_find_naive(zstr, zstr) -> isize` | scalar reference, same ABI |
| `zrt_str_find_at(hay,hlen,needle,nlen,start) -> size_t` | raw-pointer engine, `(size_t)-1` = not found |
| `zrt_str_find_naive_at(...)` | raw-pointer scalar reference |
| `zrt_find/zrt_find_from` | struct wrappers around the above |
| `zrt_str_eq/cmp/starts_with/ends_with/contains/sub/at` | string helpers |
| `zrt_utf8_decode/encode` | UTF-8 helpers |
| `zrt_check_index/zrt_check_slice` | bounds checks used by generated code (never compiled out, §8.4) |
| `zrt_add/sub/mul/div/rem/neg/shl/shr_{i8..i64,u8..u64}` | overflow-checked arithmetic (static inline, §13.4) |
| `zrt_register_errors/zrt_error_name/zrt_error_code` | error-code registry; generated code registers `Program.error_names` |
| `ZRT_ERR_OUT_OF_MEMORY` | reserved `@alloc` failure code `0xFFFF0001` |

## Text search implementation (§8.2)

1. SSE2 baseline: load 16 haystack bytes, broadcast `needle[0]`, `pcmpeqb` +
   `pmovmskb`, iterate candidate bits (`ctz`) and verify with `memcmp`.
2. AVX2 (when built for it): same with 32-byte vectors for long inputs.
3. Scalar `memcmp` reference implementation — used for differential tests and
   as the benchmark's "naive" column.
4. Empty needle returns `start`; needle longer than the remaining haystack and
   `start > hlen` return not-found without reading memory.

Disassembly check: `objdump -d /tmp/zrt.o | grep -E 'pcmpeqb|vcmpeqb'`.

## Static, self-contained binaries

`pipeline.zig` compiles the generated translation unit with
`zig cc -target x86_64-linux-musl -static` so `z build` produces a fully static
ELF (`file build/hello` -> `statically linked`). If static linking is
unavailable on a host, the pipeline falls back to host dynamic linking and
prints a `z: note:` line; it never silently downgrades.

## Generated C quality

The generated C is expected to build warning-free under `-Wall -Wextra`
(no `-Werror` at user build time, but no warnings in practice):

- comparisons are emitted without redundant parentheses,
- generated temps that are intentionally unused get `(void)name;`,
- unused user locals are reported by `z lint` (L0003), not by the C compiler,
- checked arithmetic goes through the `zrt_*` helpers, so no `-Wconversion`
  noise.

`-Wimplicit-function-declaration` is deliberately left enabled — it caught a
real bug during M1 (misspelled `zrt_make`).

## §8.4 safety-check elimination (`--stats`) and ablation (`--ablate-checks`)

`z build --stats` prints per-compilation-unit elimination counters:

```
checks: emitted=N eliminated=M (iter=..,const=..,merge=..,dup=..)
C lines: N
```

* `emitted` = real check-call sites left in the generated C; it is verified against
  the same regex used by `benchmarks/safety` (`zrt_check_index|zrt_check_slice|
  zrt_add_*|zrt_sub_*|zrt_mul_*|zrt_div_*|zrt_shl_*|zrt_shr_*`).
* Implemented eliminations (spec §8.4.3):
  - (1) BCE: `for x in coll` / `while i < @len(base)` induction accesses are
    emitted unchecked; constant indices into fixed arrays are folded (with a
    compile-time E0202 on out-of-range); statically valid slice ranges skip
    `zrt_check_slice` (range merge).
  - (2) overflow: literal constant folding; operand value ranges derived from
    literals/constants and loop induction bounds prove `+ - *` (and some
    `% /`) cannot overflow; loop-invariant aggregate field ranges are refined
    to a fixed point for loops whose body values converge.
  - (3) duplicate `(base,index)` checks are cached per straight-line statement.
  - (6/7) panic paths are `cold`+`noreturn` so the failure branch is laid out
    out-of-line (runtime/zrt.h).
* `--ablate-checks` compiles with `-DZRT_ABLATE_CHECKS`, which degrades bounds
  and checked-arithmetic helpers to plain operations **for the §8.4.2 ablation
  study only**. Spec §8.4.4 forbids shipping such builds: the CLI prints a
  warning, and this mode is never used by default.

Safety-first rule: a check is only removed when the compiler can prove it
redundant. Local value ranges are invalidated on mutation, unknown-bounded
loops keep their checks, and the proof does not cross `&mut` borrows.

## Known limits (M1)

- `@print_f` formats with `%g` (6 significant digits) — M1 has no format spec.
- The runtime is not `no_std`; it uses libc I/O and `malloc` (spec §14.2 M1).
- `zrt_alloc` failure is reported as the reserved `ZRT_ERR_OUT_OF_MEMORY`; M1
  has no concrete error sets.
