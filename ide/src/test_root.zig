//! Test root for `zide` — the standalone Z IDE binary.
//!
//! The IDE lives in `ide/src/` and is a *separate program* from the `z` CLI: it
//! only borrows the compiler frontend through the `zfront` build module (see
//! `compiler/src/ide_frontend.zig`). This root pulls every IDE module into one
//! test binary; the module imports a bare `zfront` import, so `build.zig` wires
//! it up here.
//!
//! Test names carry the module prefix (`ide.editor.test.*`), so failures stay
//! easy to locate.
//!
//! OWNER: Lead.

test {
    _ = @import("gfx.zig");
    _ = @import("font.zig");
    _ = @import("theme.zig");
    _ = @import("platform.zig");
    _ = @import("session.zig");
    _ = @import("commands.zig");
    _ = @import("widgets.zig");
    _ = @import("buffer.zig");
    _ = @import("editor.zig");
    _ = @import("project.zig");
    _ = @import("tasks.zig");
    _ = @import("terminal.zig");
    _ = @import("offscreen.zig");
    _ = @import("win32.zig");
    _ = @import("main.zig");
    _ = @import("app.zig");
    // NOTE: the shared language service (`langsrv` module) is exercised by
    // compiler/src/langsrv_test_root.zig — tests are not collected across module
    // boundaries, so importing it here would not run them.
}
