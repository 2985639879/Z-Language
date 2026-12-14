# Z SQLite bindings

A thin FFI layer over the system **libsqlite3**, not a SQL engine. The package
provides explicit ownership, typed columns and parameters, streaming rows,
prepared statements, transactions, and errors carrying SQLite result codes.

## Requirements

- Z toolchain with the C backend (`z build`, not `--cc=self`)
- SQLite 3 development library available to the C linker
- Link every final program with `-lsqlite3`

## Use

```z
import sqlite;

fn main() -> !void {
    var db = try sqlite.open(":memory:"); // a filesystem path also works
    defer db.close();
    try db.exec("CREATE TABLE items (id INTEGER PRIMARY KEY, name TEXT)");

    var insert = try db.prepare("INSERT INTO items VALUES (?1, ?2)");
    try insert.bindInt(1, 1);
    try insert.bindText(2, "example"); // copied with SQLITE_TRANSIENT
    try insert.exec();
    insert.finalize();

    var rows = try db.query("SELECT id, name FROM items");
    while (try rows.next()) {
        let id = rows.columnInt(0);
        let name = rows.columnText(1);
        _ = id;
        _ = name;
    }
}
```

`Db.open` is also declared for source compatibility with the requested API;
current cross-package Z resolution uses the module-level `sqlite.open` shown
above. `Stmt.query` transfers its handle to `Rows`.

### API summary

- `open`, `Db.open`, `Db.exec`, `Db.prepare`, `Db.query`, `Db.close`
- `Db.begin`, `Db.commit`, `Db.rollback`
- `Db.changes`, `Db.lastInsertId`, `Db.lastErrorCode`, `Db.lastErrorMessage`
- `Stmt.bindInt`, `bindDouble`, `bindText`, `bindNull`, `exec`, `query`
- `Stmt.reset`, `clearBindings`, `finalize`
- `Rows.next`, `columnInt`, `columnDouble`, `columnText`, `columnType`,
  `columnCount`, `close`
- Public low-level `extern fn sqlite3_*` declarations and SQLite constants

Column indexes are zero-based; bind parameter indexes are one-based. SQL `NULL`
read as text returns `""`; use `columnType` to distinguish it. Text returned by
`columnText` is borrowed and is valid only until the next `next`/`close` call.
`lastErrorMessage` is likewise borrowed from the connection.

Release statements/rows before closing their connection when practical. Close,
finalize, and row close are idempotent. Exhausting `Rows` finalizes automatically;
early exit requires `rows.close()`. Arbitrary computed Z strings passed as paths
or SQL are copied to temporary NUL-terminated buffers; embedded NUL is rejected.

## Build and test

From the repository root:

```sh
export PATH=/home/ZLanguage/.toolchain/bin:$PATH
./z check libs/sqlite/src/sqlite.z
./z build libs/sqlite/tests/sqlite_test.z -o /tmp/sqlite_test -lsqlite3
/tmp/sqlite_test
./z fmt --check libs/sqlite/src/sqlite.z
```

The test uses only `:memory:` and covers create/insert, prepared parameters,
query columns, rollback, metadata, and error reporting. `examples/basic.z` shows
open/exec/query/close. Both local consumer manifests resolve `sqlite = ".."` and
share the package `z.lock` through their lockfile links.

## License

MIT; see `LICENSE`. SQLite itself is public domain and remains a separate system
dependency.
