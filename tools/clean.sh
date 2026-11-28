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
set -u

OUT="${ZIG_OUT:-zig-out}"
keep_bin=1
dry=0
for a in "$@"; do
    case "$a" in
        --all|-a) keep_bin=0 ;;
        --dry|-n) dry=1 ;;
        *) echo "clean.sh: unknown option '$a'" >&2; exit 2 ;;
    esac
done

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

if [ "$dry" = 1 ]; then
    echo "clean.sh: $n item(s) would be removed (dry run)"
else
    echo "clean.sh: removed $n item(s); $OUT $((before / 1024)) MB -> $((after / 1024)) MB"
fi

# 大文件提醒：`bin/` 里的四个产物是正常的（z ≈ 18 MB、zide ≈ 12 MB、zself ≈ 4 MB、
# zast ≈ 3 MB）。如果 `bin/` 之外还有 >1 MB 的单个文件，说明又有脚本往这里写了东西 ——
# 默认清理会把它们都带走，所以**工具脚本请把日志写到临时目录**，不要写进 zig-out。
