//! Test root for the shared language service (`compiler/src/langsrv/`).
//!
//! `langsrv/lang.zig` imports the compiler frontend with `../token.zig` etc., so
//! its module root must be `compiler/src/` — exactly what `zig test` gets here.
//! The standalone IDE pulls the same file in through the `langsrv` module (whose
//! tests are not collected across module boundaries), so this root is what runs
//! the language-service test suite in `zig build test`.
//!
//! OWNER: Lead.

test {
    _ = @import("langsrv/lang.zig");
}
