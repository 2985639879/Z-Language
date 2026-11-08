#!/bin/sh
# M3-10 集合基准（StrMap/I64Map 开放寻址哈希表）：10k 插入 + 10k 查找。
#
#   bash benchmarks/collections/run.sh
#
# 构建 benchmarks/collections/prog.z（本机、单线程、无 IO），运行 3 次取最后一次
# 结果写入 results.md；输出绝对 ns 与 ns/op、size/capacity（负载因子可算）。
# 构建/运行失败 → BLOCKED exit 2；不伪造数据。

set -u
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd) || exit 2
cd "$ROOT" || exit 2
export PATH="$ROOT/.toolchain/bin:$PATH"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/z-collections-bench.XXXXXX") || exit 2
trap 'rm -rf "$TMP"' EXIT HUP INT TERM

echo "== Z collections benchmark (M3-10) =="
if ! ./z build benchmarks/collections/prog.z -o "$TMP/bench" >"$TMP/build.log" 2>&1; then
    echo "collections benchmark: BLOCKED (build failed)"
    tail -15 "$TMP/build.log"
    exit 2
fi

i=0
while [ "$i" -lt 3 ]; do
    i=$((i + 1))
    if ! "$TMP/bench" >"$TMP/run.$i.out" 2>"$TMP/run.$i.err"; then
        echo "collections benchmark: BLOCKED (run #$i failed)"
        tail -5 "$TMP/run.$i.out" "$TMP/run.$i.err"
        exit 2
    fi
done
cat "$TMP/run.3.out"

{
    echo "# std.collections 哈希表基准（M3-10）"
    echo ""
    echo "实现：StrMap/I64Map 均为开放寻址哈希表（FNV-1a 32、线性探测、"
    echo "负载 >0.7 时 ×2 重哈希、tombstone 删除）；初始容量 8。"
    echo "命令：\`bash benchmarks/collections/run.sh\`（本机、单线程、无 IO；运行 3 次取第 3 次）。"
    echo ""
    echo '```'
    cat "$TMP/run.3.out"
    echo '```'
    echo ""
    echo "说明：ns/op 为总纳秒/10000，含哈希/探测/扩容摊销；容量与负载因子见 size/cap 行。"
    echo "限制：无并发安全、无迭代器稳定性保证；键复制（StrMap）在进程生命周期不释放。"
} > benchmarks/collections/results.md

echo
echo "collections benchmark: results written to benchmarks/collections/results.md"
