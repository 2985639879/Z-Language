#!/bin/sh
# tools/clean.sh — 清理 `zig-out` 里**除构建产物之外**的散落文件（M3-288 第 233 轮）
#
# 背景：`zig-out/` 的**构建产物**只有 `bin/`（`z` / `zide` / `zself` / `zast`）。
# 但各种脚本、日志、临时产物会往 `zig-out/` 根目录里攒 —— 实测一次开发会话就能堆到
# 10 MB 以上（6 个 1.8 MB 的测试二进制 + 若干日志）。默认只清根目录的散落项，
# `bin/` 一个字节都不动；`--all` 连 `bin/` 一起清（下次 `zig build` 会重建）。
#
# 用法：
#   sh tools/clean.sh          # 清散落文件，保留 zig-out/bin/
#   sh tools/clean.sh --all    # 连 zig-out/bin/ 一起清
#   sh tools/clean.sh --dry    # 只列出来，不删
#   sh tools/clean.sh --keep 8 # 缓存保留条数（默认 64）
#   sh tools/clean.sh --cache-max 4096  # Zig 全局缓存上限 MB（默认 2048，0=不管）
#   sh tools/clean.sh --report # 只打印仓库各目录占用与建议，不做任何改动
set -u

OUT="${ZIG_OUT:-zig-out}"
keep_bin=1
dry=0
report=0
for a in "$@"; do
    case "$a" in
        --all|-a) keep_bin=0 ;;
        --dry|-n) dry=1 ;;
        --report|-r) report=1 ;;
        --keep) : ;;
        *) ;; # --keep 的数值在下面单独取
    esac
done

# **占用报告**（M3-288 第 236 轮）：把仓库里的大目录摊开，并标明哪些是本工具链的、
# 哪些属于其它工作流。用户报"占用太大"时先跑这个，比盲删安全。
if [ "$report" = 1 ]; then
    echo "repository: $(du -sh . 2>/dev/null | cut -f1)"
    echo
    for d in zig-out .zbuild-cache build .cache .toolchain .git .htb-tmp .tmp; do
        [ -e "$d" ] || continue
        case "$d" in
            zig-out)        note="ours: build products only (bin/); strays cleaned" ;;
            .zbuild-cache)  note="ours: build cache, bounded to 64 entries" ;;
            build)          note="ours: build intermediates, regenerable, auto-pruned" ;;
            .cache)         note="ours: Zig global cache, 1.9 GB is normal; --all reclaims" ;;
            .toolchain)     note="toolchain itself (zig 0.14.1), do not delete" ;;
            .git)           note="repository history, do not delete" ;;
            *)              note="another workstream, left alone" ;;
        esac
        printf '  %-14s %-8s %s\n' "$d" "$(du -sh "$d" 2>/dev/null | cut -f1)" "$note"
    done
    echo
    echo "reclaim: sh tools/clean.sh        # zig-out strays + build/ + cache eviction"
    echo "         sh tools/clean.sh --all  # also zig-out/bin, Zig .cache, .tmp (next build slower)"
    exit 0
fi

if [ ! -d "$OUT" ]; then
    echo "clean.sh: nothing to do (no $OUT)"
    exit 0
fi

before=$(du -sk "$OUT" 2>/dev/null | cut -f1)
n=0
for p in "$OUT"/* "$OUT"/.[!.]*; do
    [ -e "$p" ] || continue
    base=${p##*/}
    if [ "$keep_bin" = 1 ] && [ "$base" = bin ]; then
        continue
    fi
    n=$((n + 1))
    if [ "$dry" = 1 ]; then
        echo "would remove: $p"
    else
        rm -rf "$p"
    fi
done
after=$(du -sk "$OUT" 2>/dev/null | cut -f1)

# **Zig 全局缓存体积上限**（M3-288 第 238 轮）
#
# `.cache/` 是 Zig 自己的全局缓存（`zig-local/` + `zig/`），它**同样只增不减** ——
# 实测一次开发周期就到 **1.9 GB**。它全部可重建（删了只是下次构建全量重编），
# 所以这里给它一个**默认上限 2 GB**：超过就整个清掉。这是唯一会让"下次构建变慢"
# 的自动动作，因此阈值放得比较宽；`--cache-max <MB>` 可调，`0` 表示从不管。
cache_max_mb=2048
prev2=""
for a in "$@"; do
    if [ "$prev2" = "--cache-max" ]; then cache_max_mb="$a"; fi
    prev2="$a"
done
if [ -d .cache ] && [ "$cache_max_mb" -gt 0 ]; then
    cs=$(du -sm .cache 2>/dev/null | cut -f1)
    if [ "$dry" = 1 ]; then
        if [ "$cs" -gt "$cache_max_mb" ]; then
            echo "would remove: .cache ($cs MB > ${cache_max_mb} MB cap) — regenerable, next build slower"
        else
            echo ".cache: $cs MB (cap ${cache_max_mb} MB)"
        fi
    elif [ "$cs" -gt "$cache_max_mb" ]; then
        rm -rf .cache
        echo "clean.sh: removed .cache ($cs MB > ${cache_max_mb} MB cap) — regenerable, next build slower"
    else
        echo "clean.sh: .cache $cs MB (cap ${cache_max_mb} MB, kept)"
    fi
fi

# `--all` 额外回收**可重建但会让下次构建变慢**的东西：Zig 的全局缓存（1.9 GB）与
# `.tmp/` 里的调试产物。默认不动它们 —— 删掉 zig 缓存会让下一次 `zig build` 全量重编。
if [ "$keep_bin" = 0 ]; then
    for extra in .cache .tmp; do
        if [ -d "$extra" ]; then
            eb=$(du -sk "$extra" 2>/dev/null | cut -f1)
            if [ "$dry" = 1 ]; then
                echo "would remove: $extra ($((eb / 1024)) MB) — regenerable, next build slower"
            else
                rm -rf "$extra"
                echo "clean.sh: removed $extra ($((eb / 1024)) MB) — regenerable, next build slower"
            fi
        fi
    done
fi

if [ "$dry" = 1 ]; then
    echo "clean.sh: $n item(s) would be removed (dry run)"
else
    echo "clean.sh: removed $n item(s); $OUT $((before / 1024)) MB -> $((after / 1024)) MB"
fi

# 大文件提醒：`bin/` 里的四个产物是正常的（z ≈ 18 MB、zide ≈ 12 MB、zself ≈ 4 MB、
# zast ≈ 3 MB）。如果 `bin/` 之外还有 >1 MB 的单个文件，说明又有脚本往这里写了东西 ——
# 默认清理会把它们都带走，所以**工具脚本请把日志写到临时目录**，不要写进 zig-out。

# ---------------------------------------------------------------------------
# **构建缓存淘汰**（M3-288 第 234 轮）
#
# `.zbuild-cache/` 是 `z build` 的产物缓存（每条 ≈ 1.8 MB 的可执行文件）。它以前
# **只写不删**：实测一次开发会话就堆到 **30 GB / 17 119 条**，整个仓库 33 GB。
# 现在两头都管：
#   * `compiler/src/pipeline.zig` 的 `cacheStore()` 每次写入后按 mtime 淘汰，
#     保留最新 `CACHE_MAX_ENTRIES`（64）条；
#   * 这里再兜一次 —— 门禁结束时自动跑，把历史遗留的堆积也清掉。
#
# `--keep <N>` 可改保留条数（默认 64）。
keep_n=64
prev=""
for a in "$@"; do
    if [ "$prev" = "--keep" ]; then keep_n="$a"; fi
    prev="$a"
done

# ---------------------------------------------------------------------------
# **构建中间产物 `build/`**（M3-288 第 235 轮）
#
# `z build` / 门禁会在 `build/` 里留下测试二进制与 `zrt_*.o` —— 实测 **414 MB**。
# 它们全部可重建（`z build` 有自己的产物缓存 `.zbuild-cache`，不依赖这里）。
# 只删**修改时间超过 1 小时**的条目：正在跑的构建/测试不会被误伤。
BUILD="${Z_BUILD_DIR:-build}"
if [ -d "$BUILD" ]; then
    bb=$(du -sk "$BUILD" 2>/dev/null | cut -f1)
    bn=$(find "$BUILD" -mindepth 1 -maxdepth 1 -mmin +60 2>/dev/null | wc -l)
    if [ "$dry" = 1 ]; then
        echo "would prune: $BUILD has $bn item(s) older than 1h ($((bb / 1024)) MB total)"
    elif [ "$bn" -gt 0 ]; then
        find "$BUILD" -mindepth 1 -maxdepth 1 -mmin +60 -exec rm -rf {} + 2>/dev/null
        ba=$(du -sk "$BUILD" 2>/dev/null | cut -f1)
        echo "clean.sh: pruned $BUILD $((bb / 1024)) MB -> $((ba / 1024)) MB ($bn item(s))"
    else
        echo "clean.sh: $BUILD $((bb / 1024)) MB (all recent, left alone)"
    fi
fi

CACHE="${Z_BUILD_CACHE:-.zbuild-cache}"
if [ -d "$CACHE" ]; then
    cb=$(du -sk "$CACHE" 2>/dev/null | cut -f1)
    cn=$(ls -1 "$CACHE" 2>/dev/null | wc -l)
    if [ "$dry" = 1 ]; then
        if [ "$cn" -gt "$keep_n" ]; then
            echo "would prune: $CACHE has $cn entries, keeping newest $keep_n"
        else
            echo "$CACHE: $cn entries, within budget ($keep_n)"
        fi
    elif [ "$cn" -gt "$keep_n" ]; then
        # `ls -t` = 按 mtime 新到旧；跳过前 keep_n 个，其余删掉
        ls -t "$CACHE" | tail -n +$((keep_n + 1)) | while IFS= read -r d; do
            [ -n "$d" ] && rm -rf "$CACHE/$d"
        done
        ca=$(du -sk "$CACHE" 2>/dev/null | cut -f1)
        echo "clean.sh: pruned $CACHE $((cb / 1024)) MB ($cn entries) -> $((ca / 1024)) MB ($(ls -1 "$CACHE" 2>/dev/null | wc -l) entries)"
    else
        echo "clean.sh: $CACHE $((cb / 1024)) MB, $cn entries (within budget)"
    fi
fi
