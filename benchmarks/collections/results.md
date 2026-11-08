# std.collections 哈希表基准（M3-10）

实现：StrMap/I64Map 均为开放寻址哈希表（FNV-1a 32、线性探测、
负载 >0.7 时 ×2 重哈希、tombstone 删除）；初始容量 8。
命令：`bash benchmarks/collections/run.sh`（本机、单线程、无 IO；运行 3 次取第 3 次）。

```
i64_insert_ns=2142563
i64_lookup_ns=367337
i64_insert_ns_op=214
i64_lookup_ns_op=36
i64_size=10000 i64_cap=16384 sum=99990000
str_insert_ns=4751414
str_lookup_ns=1861503
str_insert_ns_op=475
str_lookup_ns_op=186
str_size=10000 str_cap=16384 sum=49995000
collections_bench_ok
```

说明：ns/op 为总纳秒/10000，含哈希/探测/扩容摊销；容量与负载因子见 size/cap 行。
限制：无并发安全、无迭代器稳定性保证；键复制（StrMap）在进程生命周期不释放。
