//! Aggregate module for the shared language service, consumed by the standalone
//! `zide` program (and available to any other consumer outside `compiler/src`).
//!
//! `zide` lives in `ide/src/`, so it cannot `@import("../compiler/src/...")`.
//! `build.zig` exposes this file as the `langsrv` module and the IDE imports
//! `@import("langsrv").lang`.
//!
//! OWNER: Lead.

pub const lang = @import("langsrv/lang.zig");
