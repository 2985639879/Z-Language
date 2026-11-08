# tests/platform

Fixtures for the platform check matrix / on-demand import verification.

- `unused_import.z`: imports `std.json` but never uses it; `--stats`/`nm`/size
  are compared against `examples/hello.z` (spec §7.4.2.4 "import-unused" state).
- `used_import.z`: additionally calls `json_parse`, giving the third state
  ("actually used") for the table.

`tools/check_platform_matrix.sh` builds all three and writes the comparison
table + verdict into `tests/platform_matrix.md`.
