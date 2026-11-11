//! Z IDE 控件库 — `ide/widgets.zig`（owner: ide-ui）
//!
//! 设计原则（见 `docs/ide-architecture.md` §7）：
//!
//!   * **纯绘制 + 小状态结构**：本文件不拥有任何业务状态（没有文件、没有工程、
//!     没有编辑器内容）。每个控件都是「给一块矩形 + 一份数据 + 一个状态指针，画出来，
//!     顺带告诉你鼠标点到了第几行」。
//!   * **几何单一来源**：绘制与命中测试共用同一组 `*Layout` / `*Geo` 函数，
//!     绝不在两处硬编码同一组魔数。调用方（`app.zig`）也可以直接调这些几何函数
//!     自己做命中测试（例如键位导航），保证与画面完全一致。
//!   * **主题驱动**：颜色只从 `theme.Theme` 的语义槽取，深色 / 浅色主题都必须正确。
//!   * **4px 网格**：内边距、行高、间距都是 4 的整数倍；分隔线一律 1px。
//!   * **无分配**：控件内部零堆分配（`fuzzyFilter` 需要调用方传入 allocator 是唯一例外）。
//!
//! 交互模型（immediate-mode 风格）：`app.zig` 每帧把鼠标快照 `Mouse` 交给控件，
//! 控件用当前几何算 hover / pressed，并返回「被点击了什么」。控件不保存按下状态
//! （滚动条滑块拖动这类跨帧状态放在 `ScrollState.drag_offset` 里，由 app 维护）。

const std = @import("std");
const gfx = @import("gfx.zig");
const theme_mod = @import("theme.zig");

pub const Color = gfx.Color;
pub const Rect = gfx.Rect;
pub const Canvas = gfx.Canvas;
pub const Surface = gfx.Surface;
pub const Theme = theme_mod.Theme;

// ---------------------------------------------------------------------------
// 统一度量（4px 网格）
// ---------------------------------------------------------------------------

/// 统一度量来自 `ide/src/metrics.zig`（4px 栅格），这里只做再导出，
/// 保证控件与 app 外壳用同一套数值。
const metrics = @import("metrics.zig");

/// 基础网格。所有留白都应是它的整数倍。
pub const unit: i32 = metrics.grid;
/// 标准行高（树 / 列表 / 问题 / 输出）。
pub const row_h: i32 = metrics.row_h;
/// 紧凑行高（面包屑、次级列表）。
pub const compact_row_h: i32 = metrics.compact_row_h;
/// 面板标题栏高。
pub const header_h: i32 = metrics.bar_h;
/// 菜单 / 工具栏高。
pub const bar_h: i32 = metrics.bar_h;
/// 滚动条占用宽度。
pub const scrollbar_w: i32 = metrics.scrollbar_w;
/// 缩进宽度（树）。
pub const indent_w: i32 = metrics.indent_w;

const pad: i32 = metrics.pad;
/// 5x7 位图字体一行文本的实际像素高（8）+ 4px 行距。
const line_h: i32 = 12;
/// 滚动条滑块最小高度（太短抓不住）。
const min_thumb_h: i32 = 18;

const text_opt: gfx.TextOpt = .{};
const bold_opt: gfx.TextOpt = .{ .bold = true };

// ---------------------------------------------------------------------------
// 通用输入快照
// ---------------------------------------------------------------------------

pub const Point = struct {
    x: i32 = 0,
    y: i32 = 0,
};

/// 一帧的鼠标快照。`app.zig` 在绘制前填好，控件只用它做命中测试。
pub const Mouse = struct {
    /// 鼠标位置；null = 不在窗口内（此时所有 hover 都是 false）
    pos: ?Point = null,
    /// 左键当前是否按下
    down: bool = false,
    /// 本帧是否发生了一次左键点击（按下即算，IDE 控件够用）
    click: bool = false,
    /// 本帧是否发生了右键点击
    right_click: bool = false,

    pub fn at(x: i32, y: i32) Mouse {
        return .{ .pos = .{ .x = x, .y = y } };
    }

    pub fn atClick(x: i32, y: i32) Mouse {
        return .{ .pos = .{ .x = x, .y = y }, .down = true, .click = true };
    }

    pub fn over(self: Mouse, r: Rect) bool {
        const p = self.pos orelse return false;
        return r.contains(p.x, p.y);
    }

    /// 取位置；没有位置时返回一个远离任何矩形的点，方便直接参与算术。
    pub fn atPoint(self: Mouse) Point {
        return self.pos orelse Point{ .x = -100000, .y = -100000 };
    }
};

// ---------------------------------------------------------------------------
// 内部绘制小工具
// ---------------------------------------------------------------------------

fn clampI(v: i32, lo: i32, hi: i32) i32 {
    if (v < lo) return lo;
    if (v > hi) return hi;
    return v;
}

/// 用「逐行内缩」模拟圆角矩形。位图字体时代不值得上抗锯齿，
/// 半径 ≤ 3px 时视觉上已经足够（toast / 滑块 / 模态框都用它）。
fn roundFill(c: Canvas, r: Rect, col: Color, radius: i32) void {
    if (r.isEmpty()) return;
    const rad = clampI(radius, 0, @min(@divTrunc(r.w, 2), @divTrunc(r.h, 2)));
    var i: i32 = 0;
    while (i < r.h) : (i += 1) {
        const d = @min(i, r.h - 1 - i);
        const inset: i32 = if (d < rad) rad - d - 1 else 0;
        c.fill(Rect.init(r.x + inset, r.y + i, r.w - 2 * inset, 1), col);
    }
}

/// 廉价投影：在矩形外围画 `spread` 层递减 alpha 的实心块。
fn shadowFill(c: Canvas, r: Rect, col: Color, spread: i32) void {
    if (spread <= 0 or col.a == 0) return;
    var i: i32 = spread;
    while (i > 0) : (i -= 1) {
        const a: i32 = @divTrunc(@as(i32, col.a) * (spread - i + 1), spread * 2);
        c.fill(Rect.init(r.x - i, r.y - i + 1, r.w + 2 * i, r.h + 2 * i), col.withAlpha(@intCast(@max(a, 1))));
    }
}

/// 列表类控件的行可见判定（绘制与命中测试共用同一份）：
/// 只画**整行**落在区域内的行，避免半行文字溢出到相邻面板
/// （Surface 的 text 不受 pushClip 约束，必须靠几何自己兜住）；
/// 区域本身比一行还矮时退化为「相交即画」。
fn rowVisible(row: Rect, area: Rect) bool {
    if (area.h < row_h) return row.bottom() > area.y and row.y < area.bottom();
    return row.y >= area.y and row.bottom() <= area.bottom();
}

/// 在矩形内画单行文本（垂直居中 + 超长省略号）。
fn textRow(c: Canvas, r: Rect, s: []const u8, col: Color, o: gfx.TextOpt) void {
    if (r.isEmpty()) return;
    const h = c.textHeight(o);
    c.textEllipsized(r.x, r.y + @divTrunc(r.h - h, 2), s, col, o, r.w);
}

/// 右对齐单行文本（垂直居中 + 省略号）。
fn textRowRight(c: Canvas, r: Rect, s: []const u8, col: Color, o: gfx.TextOpt) void {
    if (r.isEmpty()) return;
    const w = c.textWidth(s, o);
    if (w > r.w) {
        textRow(c, r, s, col, o);
        return;
    }
    const h = c.textHeight(o);
    c.text(r.right() - w, r.y + @divTrunc(r.h - h, 2), s, col, o);
}

/// 右向三角（▸）：(cx, cy) 为三角形左侧垂直中点，`size` 为奇数高。
fn arrowRight(c: Canvas, cx: i32, cy: i32, size: i32, col: Color) void {
    const half = @divTrunc(size, 2);
    var i: i32 = -half;
    while (i <= half) : (i += 1) {
        const w = half - @as(i32, @intCast(@abs(i))) + 1;
        c.fill(Rect.init(cx, cy + i, w, 1), col);
    }
}

/// 下向三角（▾）。
fn arrowDown(c: Canvas, cx: i32, cy: i32, size: i32, col: Color) void {
    const half = @divTrunc(size, 2);
    var i: i32 = 0;
    while (i <= half) : (i += 1) {
        c.fill(Rect.init(cx + i, cy - half + i, size - 2 * i, 1), col);
    }
}

/// 关闭按钮的 ×：(cx, cy) 为中心，`size` 为对角线长度。
fn crossAt(c: Canvas, cx: i32, cy: i32, size: i32, col: Color) void {
    var i: i32 = 0;
    while (i < size) : (i += 1) {
        const x0 = cx - @divTrunc(size, 2) + i;
        const y0 = cy - @divTrunc(size, 2) + i;
        c.fill(Rect.init(x0, y0, 1, 1), col);
        c.fill(Rect.init(x0, cy + @divTrunc(size, 2) - 1 - i, 1, 1), col);
    }
}

/// 菜单项勾选标记 ✓。
fn checkMark(c: Canvas, cx: i32, cy: i32, col: Color) void {
    var i: i32 = 0;
    while (i < 4) : (i += 1) {
        c.fill(Rect.init(cx + i, cy + i, 1, 1), col);
    }
    var j: i32 = 0;
    while (j < 5) : (j += 1) {
        c.fill(Rect.init(cx + 3 + j, cy + 3 - j, 1, 1), col);
    }
}

/// 圆角小色点（git 状态 / 问题级别 / 图标底）。
fn dot(c: Canvas, cx: i32, cy: i32, d: i32, col: Color) void {
    roundFill(c, Rect.init(cx - @divTrunc(d, 2), cy - @divTrunc(d, 2), d, d), col, @divTrunc(d, 2));
}

/// 文件夹图标：上方「标签」窄条 + 主体。
fn folderIcon(c: Canvas, r: Rect, col: Color) void {
    if (r.isEmpty()) return;
    c.fill(Rect.init(r.x, r.y + 2, @max(2, r.w - 4), 2), col);
    c.fill(Rect.init(r.x, r.y + 4, r.w, r.h - 4), col);
}

/// 文件图标：描边矩形 + 两条内容线。
fn fileIcon(c: Canvas, r: Rect, col: Color) void {
    if (r.isEmpty()) return;
    c.frame(Rect.init(r.x + 1, r.y + 1, r.w - 2, r.h - 2), col);
    c.fill(Rect.init(r.x + 3, r.y + 4, @max(1, r.w - 6), 1), col);
    c.fill(Rect.init(r.x + 3, r.y + 6, @max(1, r.w - 8), 1), col);
}

// ---------------------------------------------------------------------------
// 滚动
// ---------------------------------------------------------------------------

/// 滚动条几何：绘制、命中测试、拖动换算三处共用。
pub const ScrollGeometry = struct {
    /// 滚动条轨道（= 传入的 track）。
    track: Rect = .{},
    /// 滑块（已经内缩 2px 的视觉矩形，直接可画、可直接命中）。
    thumb: Rect = .{},
    /// first 的上限（= total - visible，≤ 0 表示不需要滚动）。
    max_first: i32 = 0,
};

/// 滚动条状态。`drag_offset` / `hover` 由 app 维护（滚动条是唯一跨帧拖动的控件）。
pub const ScrollState = struct {
    /// 拖动滑块时，鼠标相对滑块顶部的像素偏移；null = 未拖动。
    drag_offset: ?i32 = null,
    /// 鼠标是否悬停在本滚动条上。
    hover: bool = false,
    /// 内容坐标里第一个可见行/像素（`scrollV` / `scrollbarDragTo` / `scrollbarEx` 会更新它）。
    first: i32 = 0,
    /// 是否正在被拖动（绘制时用于「active」态；由绘制函数同步）。
    active: bool = false,
    /// 最近一次绘制的几何，供命中测试 / 拖动换算使用。
    geo: ScrollGeometry = .{},
};

/// 由 (first, visible, total) 算滑块矩形。内容不足一屏时 `max_first == 0`。
pub fn scrollbarGeometry(track: Rect, first: i32, visible: i32, total: i32) ScrollGeometry {
    if (track.isEmpty()) return .{ .track = track };
    const vis = @max(visible, 1);
    const tot = @max(total, vis);
    const max_first = tot - vis;
    var thumb_h = @divTrunc(track.h * vis, tot);
    if (thumb_h < min_thumb_h) thumb_h = @min(min_thumb_h, track.h);
    const span = track.h - thumb_h;
    const f = clampI(first, 0, max_first);
    const y = if (max_first == 0 or span <= 0) track.y else track.y + @divTrunc(span * f, max_first);
    return .{
        .track = track,
        // 左右各内缩 2px：10px 轨道里画 6px 宽的滑块，是 IDE 常见比例
        .thumb = Rect.init(track.x + 2, y, @max(1, track.w - 4), thumb_h),
        .max_first = max_first,
    };
}

/// 传统滚动条；`first` 由调用方给（便于配合键盘滚动 / 平滑滚动）。
/// 深色主题下落灰蓝、浅色主题下落灰蓝的浅版本——两侧都取自 `th.scrollbar*`。
pub fn scrollbar(c: Canvas, track: Rect, first: i32, visible: i32, total: i32, th: Theme, st: *ScrollState) void {
    if (track.isEmpty()) {
        st.geo = .{ .track = track };
        return;
    }
    const g = scrollbarGeometry(track, first, visible, total);
    st.geo = g;
    st.active = st.drag_offset != null;
    // 内容不足一屏：完全不画，保持面板干净
    if (g.max_first <= 0) return;

    const dragging = st.active;
    const hot = st.hover or dragging;
    // 悬停时才显出极淡的轨道，静止时只有滑块（VS Code 的手感）
    if (hot) c.fill(Rect.init(track.x + 2, track.y, @max(1, track.w - 4), track.h), th.bg_hover.withAlpha(70));
    const thumb_col = if (dragging)
        Color.mix(th.scrollbar_hover, th.accent, 90)
    else if (st.hover)
        th.scrollbar_hover
    else
        th.scrollbar;
    roundFill(c, g.thumb, thumb_col, 3);
}

/// 滚动条 + 鼠标处理（方便 app 一行搞定）：
/// 点击滑块 → 开始拖动；点击轨道 → 滑块中心跳到点击处并开始拖动。
/// 结果写回 `st.first` / `st.drag_offset`。
pub fn scrollbarEx(c: Canvas, track: Rect, visible: i32, total: i32, th: Theme, st: *ScrollState, m: Mouse) void {
    // 先用当前 first 做一次几何，得到可命中的滑块矩形
    const g = scrollbarGeometry(track, st.first, visible, total);

    if (m.pos) |p| {
        st.hover = g.track.contains(p.x, p.y);
        if (st.drag_offset == null and st.hover and m.down and m.click) {
            if (g.thumb.contains(p.x, p.y)) {
                st.drag_offset = p.y - g.thumb.y;
            } else if (m.over(track) and g.max_first > 0) {
                // 轨道点击：把滑块中心对准鼠标，随即进入拖动
                const half = @divTrunc(g.thumb.h, 2);
                st.geo = g;
                st.drag_offset = half;
                _ = scrollbarDragTo(st, p.y, visible, total);
                st.geo = g;
                st.drag_offset = half;
            }
        }
    } else {
        st.hover = false;
    }
    if (!m.down) st.drag_offset = null;
    if (st.drag_offset != null) _ = scrollbarDragTo(st, m.atPoint().y, visible, total);

    // 用（可能已更新的）st.first 重画
    const g2 = scrollbarGeometry(track, st.first, visible, total);
    st.geo = g2;
    scrollbar(c, track, st.first, visible, total, th, st);
}

/// 拖动换算：把鼠标 y 映射成新的 `first`（clamp 到 [0, max_first]），返回新 first。
/// 使用 `st.geo`（上一次绘制/几何计算的轨道与滑块高度），保证与画面一致。
pub fn scrollbarDragTo(st: *ScrollState, y: i32, visible: i32, total: i32) i32 {
    const off = st.drag_offset orelse return st.first;
    const vis = @max(visible, 1);
    const tot = @max(total, vis);
    const max_first = tot - vis;
    const span = st.geo.track.h - st.geo.thumb.h;
    if (max_first <= 0 or span <= 0) {
        st.first = 0;
        return 0;
    }
    const ty = y - off - st.geo.track.y;
    // +span/2：整数四舍五入，避免滑块「粘」在半像素上抖动
    const f = clampI(@divTrunc(ty * max_first + @divTrunc(span, 2), span), 0, max_first);
    st.first = f;
    return f;
}

/// 开始拖动（app 也可以只用 scrollbar + 这一组函数自己管交互）。
pub fn scrollbarBeginDrag(st: *ScrollState, m: Mouse) bool {
    const p = m.pos orelse return false;
    if (!st.geo.thumb.contains(p.x, p.y)) return false;
    st.drag_offset = p.y - st.geo.thumb.y;
    return true;
}

pub fn scrollbarEndDrag(st: *ScrollState) void {
    st.drag_offset = null;
    st.active = false;
}

/// 滚动辅助：夹紧 `st.first` 并返回滚动比例 [0,1]（0 = 顶部）。
///
/// 参数 `c` / `area` 只为与其它控件的签名风格保持一致（同一套调用姿势）；
/// `view_h <= 0` 时用 `area.h` 兜底，`c` 不使用 —— 本函数**不改画布**，
/// 真正画滚动条请配合 `scrollbar()` / `scrollArea()`。
pub fn scrollV(c: Canvas, area: Rect, content_h: i32, view_h: i32, st: *ScrollState) f32 {
    _ = c;
    const vh = if (view_h > 0) view_h else @max(area.h, 0);
    const total = @max(content_h, 0);
    const max_first = @max(total - vh, 0);
    st.first = clampI(st.first, 0, max_first);
    if (max_first == 0) return 0;
    return @as(f32, @floatFromInt(st.first)) / @as(f32, @floatFromInt(max_first));
}

/// 滚动一步（滚轮 / PageUp / PageDown 用），结果写回 `st.first`。
pub fn scrollBy(st: *ScrollState, delta: i32, visible: i32, total: i32) void {
    const max_first = @max(total - @max(visible, 1), 0);
    st.first = clampI(st.first + delta, 0, max_first);
}

/// 「区域 + 右侧滚动条」组合：把 `area` 拆成内容区与滚动条，夹紧滚动位置。
pub const ScrolledArea = struct {
    content: Rect = .{},
    track: Rect = .{},
    /// 内容区第一行可见（= st.first）
    first: i32 = 0,
    /// 可见行数
    visible: i32 = 0,
    has_scrollbar: bool = false,
};

pub fn scrollArea(c: Canvas, area: Rect, content_h: i32, th: Theme, st: *ScrollState) ScrolledArea {
    const view_rows = @max(@divTrunc(area.h, row_h), 1);
    const needs = content_h > view_rows;
    const sb_w: i32 = if (needs) scrollbar_w else 0;
    const content = Rect.init(area.x, area.y, @max(0, area.w - sb_w), area.h);
    const track = Rect.init(area.right() - scrollbar_w, area.y, scrollbar_w, area.h);
    _ = scrollV(c, content, content_h, view_rows, st);
    if (needs) scrollbar(c, track, st.first, view_rows, content_h, th, st);
    return .{
        .content = content,
        .track = track,
        .first = st.first,
        .visible = view_rows,
        .has_scrollbar = needs,
    };
}

// ---------------------------------------------------------------------------
// 标签条（tabStrip）
// ---------------------------------------------------------------------------

pub const TabView = struct {
    title: []const u8,
    /// 未保存修改：关闭按钮位置显示一个小圆点
    dirty: bool = false,
    /// 是否显示关闭按钮 ×
    closable: bool = true,
    /// 可选图标色块（语言标记）
    icon: ?Color = null,
};

/// 标签条几何（绘制 + 命中测试共用同一份）。
pub const TabLayout = struct {
    rects: [32]Rect = [_]Rect{.{}} ** 32,
    /// 关闭按钮 × 的命中矩形
    close: [32]Rect = [_]Rect{.{}} ** 32,
    /// 标题文本区（已扣掉图标/关闭按钮）
    label: [32]Rect = [_]Rect{.{}} ** 32,
    count: usize = 0,
};

/// 每个标签的宽度 = 左右内边距(16) + 图标(10) + 标题 + 关闭按钮(18)，
/// 上限 200px；放不下的标签直接不参与布局（调用方可用横向滚动）。
pub fn tabLayout(c: Canvas, r: Rect, tabs: []const TabView) TabLayout {
    var out = TabLayout{};
    var x = r.x;
    for (tabs) |t| {
        if (out.count == out.rects.len) break;
        // 宽度 = 左右内边距(16) + 图标(10) + 标题 + 关闭按钮(18)，夹到 [24, 200]
        var w = c.textWidth(t.title, text_opt) + 16;
        if (t.icon != null) w += 10;
        if (t.closable) w += 18;
        w = clampI(w, 24, 200);
        // 放不下就停：横向滚动由 app 负责（控件只画能放下的）
        if (x + w > r.right()) break;
        const rect = Rect.init(x, r.y, w, r.h);
        const close_w: i32 = if (t.closable) 16 else 0;
        // 关闭按钮：右边距 4px，16x16 垂直居中
        const close = Rect.init(rect.right() - close_w - 4, r.y + @divTrunc(r.h - 16, 2), close_w, 16);
        // 标题区：左内边距起（有图标再让 10px），到关闭按钮前 6px 止
        const label_x = x + pad + (if (t.icon != null) @as(i32, 10) else 0);
        out.rects[out.count] = rect;
        out.close[out.count] = close;
        out.label[out.count] = Rect.init(label_x, rect.y, @max(0, close.x - 6 - label_x), rect.h);
        out.count += 1;
        x += w;
    }
    return out;
}

pub const TabState = struct {
    /// 鼠标悬停的标签（-1 = 无）
    hover: i32 = -1,
    /// 鼠标悬停在「关闭按钮」上的标签（-1 = 无）
    hover_close: i32 = -1,
    /// 最近一次布局
    layout: TabLayout = .{},
};

pub const TabClick = struct {
    /// 被点击的标签索引（-1 = 本次没有任何点击）
    index: i32 = -1,
    /// true = 点的是关闭按钮 ×
    close: bool = false,

    pub fn isNone(self: TabClick) bool {
        return self.index < 0;
    }
};

/// 标签条：激活标签用面板底色 + 顶部 2px accent；hover 用 bg_hover；
/// 返回被点击的标签（含「点的是 ×」）。
pub fn tabStrip(c: Canvas, r: Rect, tabs: []const TabView, active: usize, th: Theme, st: *TabState, m: Mouse) TabClick {
    const lay = tabLayout(c, r, tabs);
    st.layout = lay;
    c.fill(r, th.bg_bar);
    c.hline(r.x, r.bottom() - 1, r.w, th.divider);

    // 先算 hover（与绘制用同一份几何）
    st.hover = -1;
    st.hover_close = -1;
    var i: usize = 0;
    while (i < lay.count) : (i += 1) {
        if (m.over(lay.rects[i])) {
            st.hover = @intCast(i);
            if (lay.close[i].w > 0 and m.over(lay.close[i])) st.hover_close = @intCast(i);
            break;
        }
    }

    var click = TabClick{};
    i = 0;
    while (i < lay.count) : (i += 1) {
        const t = tabs[i];
        const rr = lay.rects[i];
        const is_active = i == active;
        const is_hover = @as(i32, @intCast(i)) == st.hover;

        if (is_active) {
            c.fill(rr, th.bg);
            c.fill(Rect.init(rr.x, rr.y, rr.w, 2), th.accent);
        } else if (is_hover) {
            c.fill(rr.insetHV(0, 4), th.bg_hover);
        }
        if (!is_active and !is_hover) c.vline(rr.right() - 1, rr.y + 6, rr.h - 12, th.divider);

        if (t.icon) |icol| dot(c, lay.label[i].x - 4, rr.y + @divTrunc(rr.h, 2), 6, icol);
        const tcol = if (is_active or is_hover) th.text else th.text_dim;
        textRow(c, lay.label[i], t.title, tcol, text_opt);

        if (t.closable) {
            const cr = lay.close[i];
            const cx = cr.x + @divTrunc(cr.w, 2);
            const cy = cr.y + @divTrunc(cr.h, 2);
            const close_hot = @as(i32, @intCast(i)) == st.hover_close;
            if (t.dirty and !close_hot) {
                // 有未保存修改时，非 hover 状态下 × 变成圆点（VS Code 行为）
                dot(c, cx, cy, 7, if (is_active) th.text_dim else th.text_faint);
            } else if (close_hot) {
                c.fill(cr, th.bg_hover);
                crossAt(c, cx, cy, 7, th.text);
            } else {
                crossAt(c, cx, cy, 7, th.text_faint);
            }
        }

        if (m.click and m.over(rr)) {
            if (t.closable and m.over(lay.close[i])) {
                click = .{ .index = @intCast(i), .close = true };
            } else {
                click = .{ .index = @intCast(i), .close = false };
            }
        }
    }
    return click;
}

// ---------------------------------------------------------------------------
// 文件树（tree）
// ---------------------------------------------------------------------------

pub const GitMark = enum { none, modified, added, untracked, deleted, conflicted };

pub fn gitMarkLetter(mk: GitMark) u8 {
    return switch (mk) {
        .none => ' ',
        .modified => 'M',
        .added => 'A',
        .untracked => 'U',
        .deleted => 'D',
        .conflicted => '!',
    };
}

pub fn gitMarkColor(th: Theme, mk: GitMark) Color {
    return switch (mk) {
        .none => th.text_faint,
        .modified => th.warn,
        .added => th.ok,
        .untracked => th.ok,
        .deleted => th.err,
        .conflicted => th.err,
    };
}

pub const TreeRow = struct {
    label: []const u8,
    depth: u16 = 0,
    is_dir: bool = false,
    expanded: bool = false,
    mark: GitMark = .none,
    /// 右侧次要文本（如文件大小、时间）
    detail: []const u8 = "",
};

pub const TreeState = struct {
    hover: i32 = -1,
    /// 悬停行上、且鼠标落在展开箭头上
    hover_arrow: i32 = -1,
};

pub const TreeHit = struct {
    /// 被点击的行（-1 = 无）
    index: i32 = -1,
    /// true = 点的是展开箭头（调用方应切换展开状态）
    arrow: bool = false,
};

/// 单行的全部几何（绘制与命中测试共用）。
pub const TreeRowGeo = struct {
    row: Rect = .{},
    arrow: Rect = .{},
    icon: Rect = .{},
    label: Rect = .{},
    /// 右侧 git 状态字母的位置
    mark: Rect = .{},
};

/// 行几何：`first` 是内容坐标里的第一个可见行，`index` 是绝对行号。
pub fn treeRowGeo(r: Rect, first: i32, index: usize, depth: u16) TreeRowGeo {
    const y = r.y + (@as(i32, @intCast(index)) - first) * row_h;
    const row = Rect.init(r.x, y, r.w, row_h);
    const ind_x = r.x + unit + @as(i32, @intCast(depth)) * indent_w;
    const arrow = Rect.init(ind_x, y + @divTrunc(row_h - 12, 2), 12, 12);
    const icon = Rect.init(arrow.right(), y + @divTrunc(row_h - 12, 2), 12, 12);
    const label_x = icon.right() + 2;
    const mark_x = r.right() - 14;
    return .{
        .row = row,
        .arrow = arrow,
        .icon = icon,
        .label = Rect.init(label_x, y, @max(0, mark_x - label_x - 6), row_h),
        .mark = Rect.init(mark_x, y, 10, row_h),
    };
}

/// 文件树：缩进 + ▸/▾ 展开箭头 + 目录/文件图标 + git 状态色字母 + hover/选中行。
pub fn tree(c: Canvas, r: Rect, rows: []const TreeRow, sel: i32, first: i32, th: Theme, st: *TreeState, m: Mouse) TreeHit {
    c.pushClip(r);
    defer c.popClip();

    // 命中测试（与绘制共用 treeRowGeo）
    var hover: i32 = -1;
    var hover_arrow: i32 = -1;
    if (m.pos != null) {
        for (rows, 0..) |row_i, i| {
            const g = treeRowGeo(r, first, i, row_i.depth);
            if (!rowVisible(g.row, r)) continue;
            if (m.over(g.row)) {
                hover = @intCast(i);
                if (row_i.is_dir and m.over(g.arrow)) hover_arrow = @intCast(i);
                break;
            }
        }
    }
    st.hover = hover;
    st.hover_arrow = hover_arrow;

    for (rows, 0..) |row_i, i| {
        const g = treeRowGeo(r, first, i, row_i.depth);
        if (!rowVisible(g.row, r)) continue;
        const idx: i32 = @intCast(i);
        const is_sel = idx == sel;
        const is_hov = idx == hover;

        if (is_sel) c.fill(g.row, th.bg_select) else if (is_hov) c.fill(g.row, th.bg_hover);
        if (is_sel and is_hov) c.fill(g.row, th.bg_hover.withAlpha(90));

        const tcol = if (is_sel) th.text_sel else th.text;
        if (row_i.is_dir) {
            const acol = if (hover_arrow == idx) th.accent else th.text_dim;
            if (row_i.expanded) {
                arrowDown(c, g.arrow.x + 3, g.arrow.y + 6, 7, acol);
            } else {
                arrowRight(c, g.arrow.x + 3, g.arrow.y + 6, 7, acol);
            }
            folderIcon(c, g.icon.inset(1), if (is_sel) th.accent else th.syn_type);
        } else {
            fileIcon(c, g.icon.inset(1), th.text_faint);
        }
        textRow(c, g.label, row_i.label, tcol, text_opt);
        if (row_i.mark != .none) {
            const letter = [_]u8{gitMarkLetter(row_i.mark)};
            const h = c.textHeight(text_opt);
            c.text(g.mark.x + 2, g.mark.y + @divTrunc(row_h - h, 2), &letter, gitMarkColor(th, row_i.mark), text_opt);
        }
        if (row_i.detail.len > 0) {
            const dw = c.textWidth(row_i.detail, text_opt);
            c.text(g.mark.x - 6 - dw, g.mark.y + @divTrunc(row_h - c.textHeight(text_opt), 2), row_i.detail, th.text_faint, text_opt);
        }
    }

    if (m.click and hover >= 0) return .{ .index = hover, .arrow = hover_arrow == hover };
    return .{};
}

// ---------------------------------------------------------------------------
// 通用列表（list）
// ---------------------------------------------------------------------------

pub const ListIcon = struct {
    color: Color,
    /// 图标里的小字母（如 'F' 文件、'S' 符号）
    ch: u8 = '?',
};

pub const ListRow = struct {
    label: []const u8,
    /// 右侧次要文本（对齐成固定列）
    detail: []const u8 = "",
    icon: ?ListIcon = null,
    disabled: bool = false,
};

pub const ListState = struct {
    hover: i32 = -1,
};

pub const ListRowGeo = struct {
    row: Rect = .{},
    icon: Rect = .{},
    label: Rect = .{},
    detail: Rect = .{},
};

/// 次要文本列固定宽度，保证多行右对齐（IDE 列表的常见观感）。
const list_detail_w: i32 = 96;

pub fn listRowGeo(r: Rect, first: i32, index: usize, has_icon: bool) ListRowGeo {
    const y = r.y + (@as(i32, @intCast(index)) - first) * row_h;
    const row = Rect.init(r.x, y, r.w, row_h);
    const icon = Rect.init(r.x + pad, y + @divTrunc(row_h - 12, 2), 12, 12);
    const label_x = if (has_icon) icon.right() + 6 else r.x + pad;
    const detail = Rect.init(r.right() - pad - list_detail_w, y, list_detail_w, row_h);
    return .{
        .row = row,
        .icon = icon,
        .label = Rect.init(label_x, y, @max(0, detail.x - 8 - label_x), row_h),
        .detail = detail,
    };
}

/// 通用列表：可选图标列 + 右侧次要文本 + 选中/悬停/禁用态。
pub fn list(c: Canvas, r: Rect, rows: []const ListRow, sel: i32, first: i32, th: Theme, st: *ListState, m: Mouse) i32 {
    c.pushClip(r);
    defer c.popClip();

    var hover: i32 = -1;
    if (m.pos != null) {
        for (rows, 0..) |row_i, i| {
            const g = listRowGeo(r, first, i, row_i.icon != null);
            if (!rowVisible(g.row, r)) continue;
            if (m.over(g.row)) {
                hover = @intCast(i);
                break;
            }
        }
    }
    st.hover = hover;

    for (rows, 0..) |row_i, i| {
        const g = listRowGeo(r, first, i, row_i.icon != null);
        if (!rowVisible(g.row, r)) continue;
        const idx: i32 = @intCast(i);
        const is_sel = idx == sel;
        const is_hov = idx == hover;
        if (is_sel) c.fill(g.row, th.bg_select) else if (is_hov and !row_i.disabled) c.fill(g.row, th.bg_hover);

        if (row_i.icon) |ic| {
            roundFill(c, g.icon, ic.color, 2);
            const letter = [_]u8{ic.ch};
            const h = c.textHeight(text_opt);
            const w = c.textWidth(&letter, text_opt);
            c.text(g.icon.x + @divTrunc(g.icon.w - w, 2), g.icon.y + @divTrunc(g.icon.h - h, 2), &letter, th.text_invert, text_opt);
        }
        const tcol = if (row_i.disabled) th.text_faint else if (is_sel) th.text_sel else th.text;
        textRow(c, g.label, row_i.label, tcol, text_opt);
        if (row_i.detail.len > 0) textRowRight(c, g.detail, row_i.detail, th.text_faint, text_opt);
    }

    if (m.click and hover >= 0 and !rows[@intCast(hover)].disabled) return hover;
    return -1;
}

// ---------------------------------------------------------------------------
// 问题列表（problemsList）
// ---------------------------------------------------------------------------

pub const Severity = enum { err, warn, info };

pub fn severityColor(th: Theme, s: Severity) Color {
    return switch (s) {
        .err => th.err,
        .warn => th.warn,
        .info => th.note,
    };
}

pub const ProblemRow = struct {
    severity: Severity = .err,
    file: []const u8 = "",
    /// 0-based 行号（内部按 +1 显示）
    line: u32 = 0,
    message: []const u8 = "",
};

/// `文件:行` 列的固定宽度，让消息列对齐。
const problem_file_w: i32 = 148;

pub const ProblemRowGeo = struct {
    row: Rect = .{},
    dot: Rect = .{},
    /// `file:line` 文本区
    file: Rect = .{},
    message: Rect = .{},
};

pub fn problemRowGeo(r: Rect, first: i32, index: usize) ProblemRowGeo {
    const y = r.y + (@as(i32, @intCast(index)) - first) * row_h;
    const row = Rect.init(r.x, y, r.w, row_h);
    const file_x = r.x + pad + 12;
    const msg_x = @min(file_x + problem_file_w, r.right() - pad);
    return .{
        .row = row,
        .dot = Rect.init(r.x + pad, y + @divTrunc(row_h - 6, 2), 6, 6),
        .file = Rect.init(file_x, y, @max(0, msg_x - file_x - 8), row_h),
        .message = Rect.init(msg_x, y, @max(0, r.right() - pad - msg_x), row_h),
    };
}

/// 问题列表：级别色点 + `file:line` + 消息（超长省略）。
pub fn problemsList(c: Canvas, r: Rect, rows: []const ProblemRow, sel: i32, first: i32, th: Theme, st: *ListState, m: Mouse) i32 {
    c.pushClip(r);
    defer c.popClip();

    var hover: i32 = -1;
    if (m.pos != null) {
        for (rows, 0..) |_, i| {
            const g = problemRowGeo(r, first, i);
            if (!rowVisible(g.row, r)) continue;
            if (m.over(g.row)) {
                hover = @intCast(i);
                break;
            }
        }
    }
    st.hover = hover;

    for (rows, 0..) |row_i, i| {
        const g = problemRowGeo(r, first, i);
        if (!rowVisible(g.row, r)) continue;
        const idx: i32 = @intCast(i);
        if (idx == sel) c.fill(g.row, th.bg_select) else if (idx == hover) c.fill(g.row, th.bg_hover);

        dot(c, g.dot.x + 3, g.dot.y + 3, 6, severityColor(th, row_i.severity));

        // `file:line`：栈上格式化，零分配
        var buf: [128]u8 = undefined;
        const loc = std.fmt.bufPrint(&buf, "{s}:{d}", .{ row_i.file, row_i.line + 1 }) catch row_i.file;
        textRow(c, g.file, loc, th.text_dim, text_opt);
        textRow(c, g.message, row_i.message, if (idx == sel) th.text_sel else th.text, text_opt);
    }

    if (m.click and hover >= 0) return hover;
    return -1;
}

// ---------------------------------------------------------------------------
// 输出面板（outputView）
// ---------------------------------------------------------------------------

/// 输出行着色：含 "error" → err、含 "warning" → warn、含 "ok" → ok，其余 dim。
fn outputLineColor(th: Theme, ln: []const u8) Color {
    if (std.mem.indexOf(u8, ln, "error") != null) return th.err;
    if (std.mem.indexOf(u8, ln, "warning") != null) return th.warn;
    if (std.mem.indexOf(u8, ln, "note:") != null) return th.note;
    if (std.mem.indexOf(u8, ln, "ok:") != null) return th.ok;
    return th.text_dim;
}

/// 输出面板：等宽行、不自动换行、右侧滚动条、错误行用 err 色。
/// `st.first` 为第一个可见行，`st.hover` / `st.drag_offset` 由 app 维护。
pub fn outputView(c: Canvas, r: Rect, lines: []const []const u8, th: Theme, st: *ScrollState) void {
    c.fill(r, th.bg_panel);
    const area = scrollArea(c, r, @intCast(lines.len), th, st);
    const text_r = area.content.insetHV(pad, 0);
    if (text_r.isEmpty()) return;
    c.pushClip(text_r);
    defer c.popClip();

    const first = @max(area.first, 0);
    var i: i32 = 0;
    while (i < area.visible) : (i += 1) {
        const li = first + i;
        if (li >= @as(i32, @intCast(lines.len))) break;
        const ln = lines[@intCast(li)];
        const y = r.y + i * row_h + @divTrunc(row_h - c.textHeight(text_opt), 2);
        c.textEllipsized(text_r.x, y, ln, outputLineColor(th, ln), text_opt, text_r.w);
    }
}

// ---------------------------------------------------------------------------
// 输入框（textField）
// ---------------------------------------------------------------------------

pub const TextFieldOpts = struct {
    focused: bool = false,
    /// 光标本次是否可见（闪烁由 app 每帧切换；false 时只画文字不画光标）
    caret_on: bool = true,
    placeholder: []const u8 = "",
    /// 选区（字节偏移，a < b）
    sel: ?[2]usize = null,
    /// 左侧可选图标
    icon: ?ListIcon = null,
};

/// 输入框几何：内容区（去掉边框与内边距）。
pub fn textFieldInner(r: Rect, has_icon: bool) Rect {
    var x = r.x + pad;
    if (has_icon) x += 14;
    return Rect.init(x, r.y + 2, @max(0, r.right() - pad - x), r.h - 4);
}

/// 从字节偏移 `i` 回退一个 UTF-8 码位（用于长文本向左找可视起点）。
fn prevCodepointStart(s: []const u8, i: usize) usize {
    if (i == 0) return 0;
    var k = i - 1;
    while (k > 0 and (s[k] & 0b1100_0000) == 0b1000_0000) k -= 1;
    return k;
}

/// 输入框：文本 + 光标 + placeholder + focused 边框；返回**光标矩形**
/// （供 IME 候选窗定位 / 测试断言）。
///
/// 长文本处理：把「光标所在的一段」滚进可视区（硬滚动，不做省略号），
/// 这样输入时永远看得到插入点——这是输入框该有的手感。
pub fn textField(c: Canvas, r: Rect, text: []const u8, caret: usize, th: Theme, opts: TextFieldOpts) Rect {
    c.fill(r, th.bg_widget);
    c.frame(r, if (opts.focused) th.border_focus else th.border);
    if (opts.icon) |ic| {
        roundFill(c, Rect.init(r.x + 6, r.y + @divTrunc(r.h - 12, 2), 12, 12), ic.color, 2);
        const letter = [_]u8{ic.ch};
        const w = c.textWidth(&letter, text_opt);
        const h = c.textHeight(text_opt);
        c.text(r.x + 6 + @divTrunc(12 - w, 2), r.y + @divTrunc(r.h - h, 2), &letter, th.text_invert, text_opt);
    }

    const inner = textFieldInner(r, opts.icon != null);
    if (inner.isEmpty()) return Rect.init(r.x, r.y, 1, r.h);
    const ty = inner.y + @divTrunc(inner.h - c.textHeight(text_opt), 2);

    const caret_b = @min(caret, text.len);
    const prefix_w = c.textWidth(text[0..caret_b], text_opt);

    // 可视窗口：默认从头显示；光标越界时向左找起点，并右对齐到内边距
    var vis_start: usize = 0;
    var x0 = inner.x;
    if (prefix_w > inner.w - 4) {
        var acc: i32 = 0;
        var si = caret_b;
        while (si > 0) {
            const pl = prevCodepointStart(text, si);
            const cw = c.textWidth(text[pl..si], text_opt);
            if (acc + cw > inner.w - 8) break;
            acc += cw;
            si = pl;
        }
        vis_start = si;
        x0 = inner.x + @max(inner.w - 8 - acc, 0);
    }

    // 先画选区，再画文字（否则选区会盖住字形）
    if (opts.sel) |selr| {
        const a = @max(@min(selr[0], text.len), vis_start);
        const b = @max(@min(selr[1], text.len), vis_start);
        if (b > a) {
            const sx = x0 + c.textWidth(text[vis_start..a], text_opt);
            const ex = x0 + c.textWidth(text[vis_start..b], text_opt);
            c.fill(Rect.init(sx, inner.y + 2, ex - sx, inner.h - 4), th.selection);
        }
    }

    if (text.len == 0 and opts.placeholder.len > 0) {
        c.textEllipsized(x0, ty, opts.placeholder, th.text_faint, text_opt, inner.w);
    } else {
        const shown = text[vis_start..];
        c.textEllipsized(x0, ty, shown, if (opts.focused) th.text else th.text_dim, text_opt, @max(inner.right() - x0, 0));
    }

    // 光标
    var cx = x0 + c.textWidth(text[vis_start..caret_b], text_opt);
    if (cx > inner.right() - 1) cx = inner.right() - 1;
    if (cx < inner.x) cx = inner.x;
    const caret_rect = Rect.init(cx, inner.y + 1, 1, @max(1, inner.h - 2));
    if (opts.focused and opts.caret_on) c.fill(caret_rect, th.cursor);
    return caret_rect;
}

// ---------------------------------------------------------------------------
// 菜单（menuBar / contextMenu）
// ---------------------------------------------------------------------------

pub const MenuItemKind = enum { item, separator };

pub const MenuItem = struct {
    kind: MenuItemKind = .item,
    label: []const u8 = "",
    /// 右侧快捷键提示（如 "Ctrl+S"）
    shortcut: []const u8 = "",
    /// 业务命令 id —— 控件不解释它，原样回传给 app
    command: u32 = 0,
    enabled: bool = true,
    checked: bool = false,
    /// 右侧显示子菜单标记 ▸
    submenu: bool = false,
};

pub const Menu = struct {
    label: []const u8,
    items: []const MenuItem,
};

pub const MenuState = struct {
    /// 当前展开的菜单索引（-1 = 全关）
    open: i32 = -1,
    /// 悬停的菜单栏项
    hover_top: i32 = -1,
    /// 悬停的下拉项（索引对应 items 的下标，含 separator 位置）
    hover_item: i32 = -1,
};

pub const MenuHit = struct {
    /// 被点击的菜单栏项（-1 = 无）
    bar: i32 = -1,
    /// 下拉项所属菜单（-1 = 无）
    menu: i32 = -1,
    /// 下拉项下标（-1 = 无）
    item: i32 = -1,
    /// 被点击命令（null = 无）
    command: ?u32 = null,
    /// 点到菜单之外：调用方应关闭下拉
    dismiss: bool = false,
};

pub const MenuBarLayout = struct {
    rects: [16]Rect = [_]Rect{.{}} ** 16,
    count: usize = 0,
};

pub fn menuBarLayout(c: Canvas, r: Rect, menus: []const Menu) MenuBarLayout {
    var out = MenuBarLayout{};
    var x = r.x + unit;
    for (menus) |menu| {
        if (out.count == out.rects.len) break;
        const w = c.textWidth(menu.label, text_opt) + 16;
        if (x + w > r.right()) break;
        out.rects[out.count] = Rect.init(x, r.y, w, r.h);
        out.count += 1;
        x += w;
    }
    return out;
}

pub const Extent = struct {
    w: i32 = 0,
    h: i32 = 0,
};

const popup_pad: i32 = 4;
const popup_item_h: i32 = 22;
const popup_sep_h: i32 = 9;

pub const PopupLayout = struct {
    bg: Rect = .{},
    /// 每项（含分隔线）的矩形，索引与 `items` 一致
    rows: [48]Rect = [_]Rect{.{}} ** 48,
    count: usize = 0,
};

/// 下拉菜单的尺寸：宽度取「勾选列 + 最长标签 + 最长快捷键 + 子菜单标记」。
pub fn popupSize(c: Canvas, items: []const MenuItem) Extent {
    var label_w: i32 = 0;
    var short_w: i32 = 0;
    var h: i32 = popup_pad * 2;
    for (items) |it| {
        if (it.kind == .separator) {
            h += popup_sep_h;
            continue;
        }
        h += popup_item_h;
        const lw = c.textWidth(it.label, text_opt) + 24 + (if (it.submenu) @as(i32, 14) else 0);
        if (lw > label_w) label_w = lw;
        const sw = c.textWidth(it.shortcut, text_opt) + 20;
        if (sw > short_w) short_w = sw;
    }
    return .{ .w = @max(@as(i32, 180), label_w + short_w + 16), .h = h };
}

/// 下拉菜单几何：`at_x/at_y` 是锚点左上角；超出 `bounds` 时向左/向上翻转。
pub fn popupLayout(c: Canvas, at_x: i32, at_y: i32, items: []const MenuItem, bounds: Rect) PopupLayout {
    const sz = popupSize(c, items);
    var w = sz.w;
    if (w > bounds.w) w = bounds.w;
    var x = at_x;
    if (x + w > bounds.right()) x = bounds.right() - w;
    if (x < bounds.x) x = bounds.x;
    var y = at_y;
    if (y + sz.h > bounds.bottom()) y = bounds.bottom() - sz.h;
    if (y < bounds.y) y = bounds.y;
    var out = PopupLayout{ .bg = Rect.init(x, y, w, sz.h) };
    var cy = y + popup_pad;
    for (items) |it| {
        if (out.count == out.rows.len) break;
        if (it.kind == .separator) {
            out.rows[out.count] = Rect.init(x, cy, w, popup_sep_h);
            cy += popup_sep_h;
        } else {
            out.rows[out.count] = Rect.init(x, cy, w, popup_item_h);
            cy += popup_item_h;
        }
        out.count += 1;
    }
    return out;
}

fn drawPopup(c: Canvas, lay: *const PopupLayout, items: []const MenuItem, th: Theme, hover: i32) void {
    shadowFill(c, lay.bg, th.shadow, 6);
    c.fill(lay.bg, th.bg_popup);
    c.frame(lay.bg, th.border);
    var i: usize = 0;
    while (i < lay.count and i < items.len) : (i += 1) {
        const it = items[i];
        const rr = lay.rows[i];
        if (it.kind == .separator) {
            c.hline(rr.x + 8, rr.y + @divTrunc(rr.h, 2), @max(1, rr.w - 16), th.divider);
            continue;
        }
        const hot = @as(i32, @intCast(i)) == hover and it.enabled;
        if (hot) c.fill(rr.insetHV(3, 0), th.bg_hover);
        const col = if (!it.enabled) th.text_faint else th.text;
        // 勾选列（10px）+ 标签
        if (it.checked) checkMark(c, rr.x + 10, rr.y + @divTrunc(rr.h, 2) - 2, th.accent);
        const label_r = Rect.init(rr.x + 24, rr.y, @max(0, rr.w - 24 - 16), rr.h);
        textRow(c, label_r, it.label, col, text_opt);
        if (it.shortcut.len > 0) {
            const sw = c.textWidth(it.shortcut, text_opt);
            const sx = rr.right() - 12 - sw - (if (it.submenu) @as(i32, 10) else 0);
            const hh = c.textHeight(text_opt);
            c.text(sx, rr.y + @divTrunc(rr.h - hh, 2), it.shortcut, th.text_faint, text_opt);
        }
        if (it.submenu) arrowRight(c, rr.right() - 14, rr.y + @divTrunc(rr.h, 2), 7, th.text_dim);
    }
}

/// 下拉菜单的悬停 / 点击处理（menuBar 与 contextMenu 共用）。
fn popupHit(lay: *const PopupLayout, items: []const MenuItem, m: Mouse, menu_index: i32, hover: *i32) MenuHit {
    var h: i32 = -1;
    var hit = MenuHit{};
    var i: usize = 0;
    while (i < lay.count and i < items.len) : (i += 1) {
        const it = items[i];
        if (it.kind == .separator) continue;
        if (m.over(lay.rows[i])) {
            h = @intCast(i);
            if (m.click and it.enabled) {
                hit = .{ .menu = menu_index, .item = @intCast(i), .command = it.command };
            }
            break;
        }
    }
    hover.* = h;
    return hit;
}

/// 菜单栏 + 下拉。`bounds` 是客户区（用于下拉翻转/夹紧）。
/// 经典行为：已有下拉打开时，把鼠标移到别的菜单上会切换过去。
pub fn menuBar(c: Canvas, r: Rect, bounds: Rect, menus: []const Menu, th: Theme, st: *MenuState, m: Mouse) MenuHit {
    c.fill(r, th.bg_bar);
    c.hline(r.x, r.bottom() - 1, r.w, th.divider);
    const lay = menuBarLayout(c, r, menus);

    st.hover_top = -1;
    var i: usize = 0;
    while (i < lay.count) : (i += 1) {
        if (m.over(lay.rects[i])) {
            st.hover_top = @intCast(i);
            break;
        }
    }
    if (st.open >= 0 and st.hover_top >= 0 and st.hover_top != st.open) st.open = st.hover_top;

    var hit = MenuHit{};
    i = 0;
    while (i < lay.count) : (i += 1) {
        const br = lay.rects[i];
        const idx: i32 = @intCast(i);
        const is_open = idx == st.open;
        const is_hov = idx == st.hover_top;
        if (is_open) c.fill(br, th.bg_popup) else if (is_hov) c.fill(br, th.bg_hover);
        const col = if (is_open or is_hov) th.text else th.text_dim;
        const tw = c.textWidth(menus[i].label, text_opt);
        const h = c.textHeight(text_opt);
        c.text(br.x + @divTrunc(br.w - tw, 2), br.y + @divTrunc(br.h - h, 2), menus[i].label, col, text_opt);
        if (m.click and m.over(br)) {
            hit.bar = idx;
            st.open = if (is_open) -1 else idx;
        }
    }

    if (st.open >= 0 and @as(usize, @intCast(st.open)) < lay.count) {
        const oi: usize = @intCast(st.open);
        const anchor = lay.rects[oi];
        const pop = popupLayout(c, anchor.x, anchor.bottom(), menus[oi].items, bounds);
        st.hover_item = -1;
        const ph = popupHit(&pop, menus[oi].items, m, @intCast(oi), &st.hover_item);
        drawPopup(c, &pop, menus[oi].items, th, st.hover_item);
        if (ph.command != null) {
            hit = ph;
            st.open = -1;
        } else if (m.click and !m.over(pop.bg) and !m.over(r)) {
            hit.dismiss = true;
            st.open = -1;
        }
    } else {
        st.hover_item = -1;
        if (m.click and st.hover_top < 0 and m.over(r)) {
            // 点菜单栏的空白处：什么也不做，但关掉已展开的下拉
            st.open = -1;
        }
    }
    return hit;
}

/// 右键菜单：下拉复用 `popupLayout` / `drawPopup`，`bounds` 为可用区域。
pub fn contextMenu(c: Canvas, bounds: Rect, at: Point, items: []const MenuItem, th: Theme, st: *MenuState, m: Mouse) MenuHit {
    const pop = popupLayout(c, at.x, at.y, items, bounds);
    st.hover_item = -1;
    var hit = popupHit(&pop, items, m, 0, &st.hover_item);
    drawPopup(c, &pop, items, th, st.hover_item);
    if (hit.command != null) {
        st.open = -1;
    } else if (m.click and !m.over(pop.bg)) {
        hit.dismiss = true;
        st.open = -1;
    }
    return hit;
}

// ---------------------------------------------------------------------------
// 命令面板（palette）
// ---------------------------------------------------------------------------

pub const PaletteItem = struct {
    label: []const u8,
    /// 选中行下方的详细说明
    detail: []const u8 = "",
    shortcut: []const u8 = "",
};

pub const PaletteState = struct {
    hover: i32 = -1,
};

pub const PaletteResult = struct {
    /// 被点击/确认的条目（-1 = 无）
    index: i32 = -1,
    /// 点击落在输入行上
    input: bool = false,
};

pub const PaletteLayout = struct {
    box: Rect = .{},
    input: Rect = .{},
    rows: [12]Rect = [_]Rect{.{}} ** 12,
    count: usize = 0,
    footer: Rect = .{},
};

/// 命令面板几何：居中、宽 560（窄窗口自适应）、输入行 32px、最多 8 行结果、底部说明 26px。
pub fn paletteLayout(c: Canvas, area: Rect, n_items: usize) PaletteLayout {
    _ = c;
    const w = @min(@max(area.w - 32, 240), 560);
    const input_h: i32 = 32;
    const footer_h: i32 = 26;
    const rows_visible: i32 = @min(@as(i32, @intCast(n_items)), 8);
    const h = input_h + unit + rows_visible * row_h + (if (n_items > 0) footer_h else 0) + unit;
    const x = area.x + @divTrunc(area.w - w, 2);
    const y = area.y + @divTrunc(area.h, 8);
    var out = PaletteLayout{ .box = Rect.init(x, y, w, h) };
    out.input = Rect.init(x + unit, y + unit, w - 2 * unit, input_h);
    var ry = out.input.bottom() + unit;
    var i: usize = 0;
    while (i < @as(usize, @intCast(rows_visible))) : (i += 1) {
        out.rows[i] = Rect.init(x + unit, ry, w - 2 * unit, row_h);
        ry += row_h;
        out.count += 1;
    }
    out.footer = Rect.init(x + pad, ry, w - 2 * pad, footer_h - unit);
    return out;
}

/// 命令面板：输入行 + 模糊过滤后的结果列表 + 选中行说明。
/// 过滤由调用方做（`fuzzyFilter` 提供参考实现），本控件只负责画与命中。
pub fn palette(c: Canvas, area: Rect, query: []const u8, items: []const PaletteItem, sel: i32, th: Theme, st: *PaletteState, m: Mouse) PaletteResult {
    const lay = paletteLayout(c, area, items.len);
    shadowFill(c, lay.box, th.shadow, 8);
    roundFill(c, lay.box, th.bg_popup, 4);
    c.frame(lay.box, th.border);

    // 输入行：复用 textField（自带 placeholder / focused 边框 / 光标）
    _ = textField(c, lay.input, query, query.len, th, .{ .focused = true, .placeholder = "Type a command..." });

    var res = PaletteResult{};
    st.hover = -1;
    var i: usize = 0;
    while (i < lay.count and i < items.len) : (i += 1) {
        const it = items[i];
        const rr = lay.rows[i];
        const idx: i32 = @intCast(i);
        if (m.over(rr)) {
            st.hover = idx;
            if (m.click) res.index = idx;
        }
        const is_sel = idx == sel;
        const is_hov = idx == st.hover;
        if (is_sel) {
            roundFill(c, rr, th.bg_select, 3);
        } else if (is_hov) {
            roundFill(c, rr, th.bg_hover, 3);
        }
        const tcol = if (is_sel) th.text_sel else th.text;
        const label_r = Rect.init(rr.x + pad, rr.y, @max(0, rr.w - 2 * pad - 80), rr.h);
        textRow(c, label_r, it.label, tcol, text_opt);
        if (it.shortcut.len > 0) textRowRight(c, Rect.init(rr.right() - 84, rr.y, 76, rr.h), it.shortcut, th.text_faint, text_opt);
    }
    if (m.click and m.over(lay.input)) res.input = true;

    // 底部：选中行的详细说明
    if (items.len > 0) {
        c.hline(lay.footer.x, lay.footer.y - unit, lay.footer.w, th.divider);
        const detail: []const u8 = if (sel >= 0 and @as(usize, @intCast(sel)) < items.len)
            items[@intCast(sel)].detail
        else
            "Use Up/Down to move, Enter to run, Esc to dismiss";
        textRow(c, lay.footer, detail, th.text_faint, text_opt);
    } else {
        c.hline(lay.footer.x, lay.footer.y - unit, lay.footer.w, th.divider);
        textRow(c, lay.footer, "No matching commands", th.text_faint, text_opt);
    }
    return res;
}

/// 模糊匹配：needle 的字符必须按顺序出现在 haystack 中（大小写不敏感）。
/// 返回分数（越大越靠前），不匹配返回 null。纯函数，便于单测。
pub fn fuzzyScore(needle: []const u8, haystack: []const u8) ?i32 {
    if (needle.len == 0) return 0;
    var score: i32 = 0;
    var hi: usize = 0;
    var last: i32 = -2;
    var ni: usize = 0;
    while (ni < needle.len) : (ni += 1) {
        const nc = std.ascii.toLower(needle[ni]);
        var found = false;
        while (hi < haystack.len) : (hi += 1) {
            const hc = std.ascii.toLower(haystack[hi]);
            if (hc != nc) continue;
            const pos: i32 = @intCast(hi);
            score += 10;
            if (pos == last + 1) score += 8; // 连续匹配
            const at_word_start = hi == 0 or haystack[hi - 1] == '/' or haystack[hi - 1] == '.' or
                haystack[hi - 1] == ' ' or haystack[hi - 1] == '-' or std.ascii.isUpper(haystack[hi]);
            if (at_word_start) score += 12;
            score -= @divTrunc(pos, 4); // 越靠后略微减分
            last = pos;
            hi += 1;
            found = true;
            break;
        }
        if (!found) return null;
    }
    return score;
}

/// 按 query 过滤并排序（分数降序，同分保持原序）。返回的是**下标**，
/// 不复制字符串；结果用 `alloc` 分配，调用方负责释放（通常放在 arena 里）。
pub fn fuzzyFilter(alloc: std.mem.Allocator, items: []const PaletteItem, query: []const u8) ![]usize {
    const Hit = struct { idx: usize, score: i32 };
    var scored = std.ArrayList(Hit).init(alloc);
    defer scored.deinit();
    for (items, 0..) |it, i| {
        if (fuzzyScore(query, it.label)) |sc| try scored.append(.{ .idx = i, .score = sc });
    }
    const lessThan = struct {
        fn lt(_: void, a: Hit, b: Hit) bool {
            if (a.score != b.score) return a.score > b.score;
            return a.idx < b.idx;
        }
    }.lt;
    std.sort.pdq(Hit, scored.items, {}, lessThan);
    const out = try alloc.alloc(usize, scored.items.len);
    for (scored.items, 0..) |h, i| out[i] = h.idx;
    return out;
}

// ---------------------------------------------------------------------------
// 模态对话框（modal）
// ---------------------------------------------------------------------------

pub const ModalState = struct {
    hover: i32 = -1,
    hover_button: i32 = -1,
};

pub const ModalLayout = struct {
    scrim: Rect = .{},
    box: Rect = .{},
    title: Rect = .{},
    body: Rect = .{},
    buttons: [8]Rect = [_]Rect{.{}} ** 8,
    button_count: usize = 0,
};

/// 按词折行并绘制；返回占用的像素高度。
/// `max_lines` 限制行数，超出部分以省略号收尾。
fn drawWrapped(c: Canvas, x: i32, y: i32, w: i32, text: []const u8, col: Color, max_lines: i32) i32 {
    var line_y = y;
    var lines: i32 = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |para| {
        var start: usize = 0;
        while (lines < max_lines) {
            if (start >= para.len) break;
            var end = start;
            var last_space: usize = 0;
            var nchars: usize = 0;
            while (end < para.len) {
                const l = std.unicode.utf8ByteSequenceLength(para[end]) catch 1;
                const nxt = @min(end + l, para.len);
                if (nchars > 0 and c.textWidth(para[start..nxt], text_opt) > w) break;
                if (para[end] == ' ') last_space = end;
                end = nxt;
                nchars += 1;
            }
            const done = end >= para.len;
            const cut = if (done or last_space <= start) end else last_space;
            c.textEllipsized(x, line_y, para[start..cut], col, text_opt, w);
            lines += 1;
            line_y += line_h;
            if (done) break;
            start = if (last_space > start) last_space + 1 else end;
        }
    }
    return lines * line_h;
}

const modal_max_body_lines: i32 = 8;

/// 模态框几何：绘制与按钮命中测试共用。
pub fn modalLayout(c: Canvas, area: Rect, title: []const u8, body: []const u8, buttons: []const []const u8) ModalLayout {
    // 宽度：窗口的 3/4，但至少 300、不超过可用宽度；标题太长时也跟着放宽
    const min_w = @max(@as(i32, 300), c.textWidth(title, bold_opt) + 64);
    const box_w = @min(@max(@divTrunc(area.w * 3, 4), min_w), @max(area.w - 32, 160));
    const body_w = @max(box_w - 2 * 16, 40);
    // 用「测量 canvas」跑一遍折行，拿到行数 → 与绘制时的折行完全一致
    const body_h = drawWrapped(nullCanvas(), 0, 0, body_w, body, Color.white, modal_max_body_lines);
    const btn_h: i32 = 26;
    const box_h = 12 + 22 + 8 + @max(body_h, line_h) + 16 + btn_h + 12;
    const box = Rect.init(
        area.x + @divTrunc(area.w - box_w, 2),
        area.y + @divTrunc(area.h - box_h, 2),
        box_w,
        box_h,
    );
    var out = ModalLayout{
        .scrim = area,
        .box = box,
        .title = Rect.init(box.x + 16, box.y + 12, box_w - 32, 22),
        .body = Rect.init(box.x + 16, box.y + 12 + 22 + 8, body_w, @max(body_h, line_h)),
    };
    // 按钮行：从右往左排，宽 72~140，间距 8
    var bx = box.right() - 16;
    var i: usize = buttons.len;
    while (i > 0) {
        i -= 1;
        if (out.button_count == out.buttons.len) break;
        const bw = clampI(c.textWidth(buttons[i], text_opt) + 20, 72, 140);
        bx -= bw;
        out.buttons[out.button_count] = Rect.init(bx, box.bottom() - 12 - btn_h, bw, btn_h);
        out.button_count += 1;
        bx -= pad;
    }
    return out;
}

/// 取第 `i` 个按钮的矩形（按钮在 `modalLayout.buttons` 里是**倒序**存的）。
pub fn modalButton(lay: *const ModalLayout, i: usize) Rect {
    if (i >= lay.button_count) return .{};
    return lay.buttons[lay.button_count - 1 - i];
}

/// 模态对话框：标题 + 正文（自动折行）+ 按钮行；返回被点击的按钮索引（-1 = 无）。
pub fn modal(c: Canvas, area: Rect, title: []const u8, body: []const u8, buttons: []const []const u8, th: Theme, st: *ModalState, m: Mouse) i32 {
    const lay = modalLayout(c, area, title, body, buttons);
    // 1. 遮罩
    c.fill(lay.scrim, th.scrim);
    // 2. 盒子
    shadowFill(c, lay.box, th.shadow, 8);
    c.fill(lay.box, th.bg_popup);
    c.frame(lay.box, th.border);
    // 3. 标题 + 分隔线
    textRow(c, lay.title, title, th.text, bold_opt);
    c.hline(lay.box.x + 16, lay.title.bottom() + 2, lay.box.w - 32, th.divider);
    // 4. 正文
    _ = drawWrapped(c, lay.body.x, lay.body.y, lay.body.w, body, th.text_dim, modal_max_body_lines);

    // 5. 按钮（默认按钮 = 第 0 个，用 accent 底）
    st.hover = -1;
    st.hover_button = -1;
    var clicked: i32 = -1;
    var i: usize = 0;
    while (i < buttons.len and i < lay.button_count) : (i += 1) {
        const br = modalButton(&lay, i);
        const hot = m.over(br);
        if (hot) st.hover_button = @intCast(i);
        if (hot and m.click) clicked = @intCast(i);
        const primary = i == 0;
        const bg = if (primary)
            (if (hot) Color.mix(th.accent, Color.white, 40) else th.accent)
        else if (hot)
            th.bg_hover
        else
            th.bg_widget;
        roundFill(c, br, bg, 3);
        c.frame(br, if (primary) th.accent else th.border);
        const col = if (primary) th.text_invert else th.text;
        c.textCenter(br, buttons[i], col, text_opt);
    }
    return clicked;
}

// ---------------------------------------------------------------------------
// 状态栏（statusBar）
// ---------------------------------------------------------------------------

pub const Seg = struct {
    text: []const u8,
    /// 文本颜色（null = 默认 text_dim）
    color: ?Color = null,
    /// 左侧可选的状态点
    dot_color: ?Color = null,
};

pub const StatusLayout = struct {
    left: Rect = .{},
    segs: [12]Rect = [_]Rect{.{}} ** 12,
    count: usize = 0,
};

/// 状态栏几何：右侧 segment 从右往左排，段间 1px 分隔；左侧信息占剩余空间。
pub fn statusBarLayout(c: Canvas, r: Rect, segs: []const Seg) StatusLayout {
    var out = StatusLayout{};
    var x = r.right() - pad;
    for (segs) |s| {
        if (out.count == out.segs.len) break;
        const extra: i32 = if (s.dot_color != null) 10 else 0;
        const w = c.textWidth(s.text, text_opt) + 20 + extra;
        if (x - w < r.x + pad + 40) break;
        x -= w;
        out.segs[out.count] = Rect.init(x, r.y, w, r.h);
        out.count += 1;
    }
    out.left = Rect.init(r.x + pad, r.y, @max(0, x - r.x - 2 * pad), r.h);
    return out;
}

/// 状态栏：左侧信息 + 右侧多段 segment（段间 1px 分隔线）。
pub fn statusBar(c: Canvas, r: Rect, left: []const u8, segs: []const Seg, th: Theme) void {
    c.fill(r, th.bg_bar);
    c.hline(r.x, r.y, r.w, th.divider);
    const lay = statusBarLayout(c, r, segs);
    textRow(c, lay.left, left, th.text_dim, text_opt);
    const h = c.textHeight(text_opt);
    var i: usize = 0;
    while (i < lay.count) : (i += 1) {
        const sr = lay.segs[i];
        // 段间分隔线（最后一段左边也有，形成「分栏」观感）
        c.vline(sr.x, sr.y + 5, @max(1, sr.h - 10), th.divider);
        var tx = sr.x + 10;
        if (segs[i].dot_color) |dc| {
            dot(c, tx + 3, sr.y + @divTrunc(sr.h, 2), 6, dc);
            tx += 10;
        }
        const col = segs[i].color orelse th.text_dim;
        c.textEllipsized(tx, sr.y + @divTrunc(sr.h - h, 2), segs[i].text, col, text_opt, @max(0, sr.right() - tx));
    }
}

// ---------------------------------------------------------------------------
// 浮动提示（toast） / 悬停提示（tooltip）
// ---------------------------------------------------------------------------

pub const ToastKind = enum { info, ok, warn, err };

pub fn toastColor(th: Theme, k: ToastKind) Color {
    return switch (k) {
        .info => th.note,
        .ok => th.ok,
        .warn => th.warn,
        .err => th.err,
    };
}

/// toast 的矩形（底部居中的浮层）；绘制与测试共用。
pub fn toastRect(c: Canvas, area: Rect, text: []const u8) Rect {
    const tw = c.textWidth(text, text_opt);
    const w = clampI(tw + 56, 140, @max(area.w - 16, 140));
    const h: i32 = 28;
    return Rect.init(area.x + @divTrunc(area.w - w, 2), area.bottom() - h - 12, w, h);
}

/// 浮动提示：圆角色块 + 投影 + 左侧状态色条。
pub fn toast(c: Canvas, area: Rect, text: []const u8, kind: ToastKind, th: Theme) void {
    const r = toastRect(c, area, text);
    const kc = toastColor(th, kind);
    shadowFill(c, r, th.shadow, 5);
    roundFill(c, r, th.toast_bg, 5);
    c.frame(r, th.border);
    roundFill(c, Rect.init(r.x + 6, r.y + 7, 3, r.h - 14), kc, 1);
    dot(c, r.x + 18, r.y + @divTrunc(r.h, 2), 6, kc);
    const ty = r.y + @divTrunc(r.h - c.textHeight(text_opt), 2);
    c.textEllipsized(r.x + 28, ty, text, th.text, text_opt, @max(0, r.w - 36));
}

/// 悬停提示：贴在 `anchor` 下方右侧，超界自动翻转/夹紧。
pub fn tooltip(c: Canvas, bounds: Rect, anchor: Rect, text: []const u8, th: Theme) void {
    const w = c.textWidth(text, text_opt) + 12;
    const h: i32 = 18;
    var x = anchor.x;
    var y = anchor.bottom() + unit;
    if (x + w > bounds.right()) x = bounds.right() - w;
    if (y + h > bounds.bottom()) y = anchor.y - h - unit; // 下方放不下 → 翻到上方
    x = clampI(x, bounds.x, @max(bounds.x, bounds.right() - w));
    y = clampI(y, bounds.y, @max(bounds.y, bounds.bottom() - h));
    const r = Rect.init(x, y, w, h);
    c.fill(Rect.init(r.x + 2, r.y + 2, r.w, r.h), th.shadow);
    c.fill(r, th.bg_popup);
    c.frame(r, th.border);
    c.text(r.x + 6, r.y + @divTrunc(h - c.textHeight(text_opt), 2), text, th.text, text_opt);
}

// ---------------------------------------------------------------------------
// 面包屑（breadcrumbs）
// ---------------------------------------------------------------------------

/// 面包屑：`a / b / c`，最后一段高亮加粗。
/// 放得下就从左往右排（真实 IDE 的顺序）；放不下则从左侧折叠成 "..." 保留右端。
pub fn breadcrumbs(c: Canvas, r: Rect, parts: []const []const u8, th: Theme) void {
    c.fill(r, th.bg_panel);
    c.hline(r.x, r.bottom() - 1, r.w, th.divider);
    if (parts.len == 0) return;
    const h = c.textHeight(text_opt);
    const ty = r.y + @divTrunc(r.h - h, 2);
    const sep = " / ";
    const sep_w = c.textWidth(sep, text_opt);

    // 总宽 = 各段 + 分隔符
    var total: i32 = 0;
    for (parts, 0..) |p, i| {
        const o = if (i + 1 == parts.len) bold_opt else text_opt;
        total += c.textWidth(p, o);
        if (i != 0) total += sep_w;
    }

    if (total <= r.w - 2 * pad) {
        var x = r.x + pad;
        for (parts, 0..) |p, i| {
            const is_last = i + 1 == parts.len;
            const o = if (is_last) bold_opt else text_opt;
            if (i != 0) {
                c.text(x, ty, sep, th.text_faint, text_opt);
                x += sep_w;
            }
            c.text(x, ty, p, if (is_last) th.text else th.text_dim, o);
            x += c.textWidth(p, o);
        }
        return;
    }

    // 太宽：从右往左保留，前面用 "..." 折叠
    const ell_w = c.textWidth("...", text_opt);
    var x = r.right() - pad;
    var i: usize = parts.len;
    while (i > 0) {
        i -= 1;
        const is_last = i + 1 == parts.len;
        const o = if (is_last) bold_opt else text_opt;
        const pw = c.textWidth(parts[i], o);
        const sw: i32 = if (i != 0) sep_w else 0;
        if (x - pw - sw < r.x + pad + ell_w + 4) {
            c.text(r.x + pad, ty, "...", th.text_faint, text_opt);
            return;
        }
        if (i != 0) {
            x -= sw;
            c.text(x, ty, sep, th.text_faint, text_opt);
        }
        x -= pw;
        c.text(x, ty, parts[i], if (is_last) th.text else th.text_dim, o);
    }
}

// ---------------------------------------------------------------------------
// 分隔条（splitter）
// ---------------------------------------------------------------------------

pub const Axis = enum { vertical, horizontal };

pub const SplitState = struct {
    dragging: bool = false,
    /// 按下时鼠标相对分隔线的偏移，拖动时保持不跳
    grab: i32 = 0,
};

/// 分隔条的命中区（以当前分隔线为中心 7px 宽的细条）。
pub fn splitterHit(pos: i32, span: Rect, axis: Axis) Rect {
    return switch (axis) {
        .vertical => Rect.init(pos - 3, span.y, 7, span.h),
        .horizontal => Rect.init(span.x, pos - 3, span.w, 7),
    };
}

/// 可拖动分隔条：`pos` 是分隔线坐标（垂直分隔条 = x，水平 = y），
/// 拖动时由本函数直接改写；返回是否正在拖动。
pub fn splitter(c: Canvas, span: Rect, axis: Axis, pos: *i32, th: Theme, st: *SplitState, m: Mouse) bool {
    const hit = splitterHit(pos.*, span, axis);
    const p = m.atPoint();

    if (m.click and !st.dragging and m.over(hit)) {
        st.dragging = true;
        st.grab = switch (axis) {
            .vertical => p.x - pos.*,
            .horizontal => p.y - pos.*,
        };
    }
    if (!m.down) st.dragging = false;
    if (st.dragging) {
        const np = switch (axis) {
            .vertical => p.x - st.grab,
            .horizontal => p.y - st.grab,
        };
        pos.* = switch (axis) {
            .vertical => clampI(np, span.x + 60, span.right() - 60),
            .horizontal => clampI(np, span.y + 40, span.bottom() - 40),
        };
    }

    const hot = st.dragging or m.over(hit);
    // 悬停/拖动时先用 4px 的淡 accent 打底，再画 1px 实线 —— 手感上「变粗」了
    if (hot) {
        const glow = switch (axis) {
            .vertical => Rect.init(pos.* - 2, span.y, 4, span.h),
            .horizontal => Rect.init(span.x, pos.* - 2, span.w, 4),
        };
        c.fill(glow, th.accent.withAlpha(if (st.dragging) 110 else 60));
    }
    const line_col = if (st.dragging) th.accent else th.divider;
    switch (axis) {
        .vertical => c.vline(pos.*, span.y, span.h, line_col),
        .horizontal => c.hline(span.x, pos.*, span.w, line_col),
    }
    return st.dragging;
}

// ---------------------------------------------------------------------------
// Demo：把全部控件画进一张 1280x800 的离屏 Surface，写出 PNG
// ---------------------------------------------------------------------------

/// 面板小节标题（demo 用，让截图可读）。
fn demoHeader(c: Canvas, r: Rect, title: []const u8, th: Theme) void {
    c.fill(r, th.bg_panel);
    const h = c.textHeight(text_opt);
    c.text(r.x + pad, r.y + @divTrunc(r.h - h, 2), title, th.text_dim, bold_opt);
    c.hline(r.x, r.bottom() - 1, r.w, th.divider);
}

/// demo：面板底色（tree / list 自身不填背景——填面板是 app 的职责，
/// 这里由 demo 负责，才能看出「面板 vs 编辑器」的层次）。
fn demoPanel(c: Canvas, r: Rect, th: Theme) void {
    c.fill(r, th.bg_panel);
}

/// demo：假代码（只用语法色，表达「这是编辑器」）。
fn demoCode(c: Canvas, r: Rect, th: Theme) void {
    const Snippet = struct { kw: []const u8, rest: []const u8 };
    const snippets = [_]Snippet{
        .{ .kw = "pub fn ", .rest = "scrollbar(c: Canvas, track: Rect, first: i32," },
        .{ .kw = "", .rest = "    visible: i32, total: i32, th: Theme, st: *ScrollState) void {" },
        .{ .kw = "    const ", .rest = "g = scrollbarGeometry(track, first, visible, total);" },
        .{ .kw = "    st", .rest = ".geo = g;" },
        .{ .kw = "    const ", .rest = "col = if (st.hover) th.scrollbar_hover else th.scrollbar;" },
        .{ .kw = "    roundFill", .rest = "(c, g.thumb, col, 3);" },
        .{ .kw = "}", .rest = "" },
        .{ .kw = "", .rest = "" },
        .{ .kw = "// ", .rest = "one geometry source: draw, hit-test and drag share it" },
        .{ .kw = "pub fn ", .rest = "tabStrip(c: Canvas, r: Rect, tabs: []const TabView," },
        .{ .kw = "", .rest = "    active: usize, th: Theme, st: *TabState, m: Mouse) TabClick {" },
        .{ .kw = "    const ", .rest = "lay = tabLayout(c, r, tabs);" },
        .{ .kw = "", .rest = "" },
        .{ .kw = "// ", .rest = "1px dividers, 4px grid, hover/active states" },
    };
    const lh: i32 = 14;
    var y = r.y;
    for (snippets) |s| {
        const kw_col = if (std.mem.startsWith(u8, s.kw, "//")) th.syn_comment else th.syn_keyword;
        var x = r.x;
        if (s.kw.len > 0) {
            c.text(x, y, s.kw, kw_col, text_opt);
            x += c.textWidth(s.kw, text_opt);
        }
        if (s.rest.len > 0) {
            c.text(x, y, s.rest, if (std.mem.startsWith(u8, s.kw, "//")) th.syn_comment else th.text, text_opt);
        }
        y += lh;
    }
}

pub fn drawDemo(c: Canvas, th: Theme) void {
    const win = Rect.init(0, 0, 1280, 800);
    c.fill(win, th.bg);

    // ===== 菜单数据 =====
    const file_items = [_]MenuItem{
        .{ .label = "New File...", .shortcut = "Ctrl+N", .command = 1 },
        .{ .label = "Open File...", .shortcut = "Ctrl+O", .command = 2 },
        .{ .label = "Open Folder...", .shortcut = "Ctrl+K", .command = 3 },
        .{ .kind = .separator },
        .{ .label = "Save", .shortcut = "Ctrl+S", .command = 4, .checked = true },
        .{ .label = "Save All", .shortcut = "Ctrl+Shift+S", .command = 5 },
        .{ .kind = .separator },
        .{ .label = "Recent", .submenu = true, .command = 6 },
        .{ .label = "Exit", .shortcut = "Alt+F4", .enabled = false },
    };
    const edit_items = [_]MenuItem{
        .{ .label = "Undo", .shortcut = "Ctrl+Z", .command = 10 },
        .{ .label = "Redo", .shortcut = "Ctrl+Y", .command = 11, .enabled = false },
        .{ .kind = .separator },
        .{ .label = "Find", .shortcut = "Ctrl+F", .command = 12 },
    };
    const view_items = [_]MenuItem{
        .{ .label = "Command Palette", .shortcut = "Ctrl+Shift+P", .command = 20 },
        .{ .label = "Toggle Panel", .shortcut = "Ctrl+J", .command = 21 },
        .{ .kind = .separator },
        .{ .label = "Theme", .submenu = true, .command = 22 },
    };
    const go_items = [_]MenuItem{
        .{ .label = "Go to Definition", .shortcut = "F12", .command = 30 },
        .{ .label = "Back", .shortcut = "Alt+Left", .command = 31 },
    };
    const run_items = [_]MenuItem{
        .{ .label = "Build", .shortcut = "Ctrl+B", .command = 40 },
        .{ .label = "Run", .shortcut = "F5", .command = 41 },
        .{ .kind = .separator },
        .{ .label = "Test", .shortcut = "Ctrl+T", .command = 42 },
    };
    const help_items = [_]MenuItem{
        .{ .label = "Documentation", .command = 50 },
        .{ .label = "Keyboard Shortcuts", .shortcut = "F1", .command = 51 },
        .{ .kind = .separator },
        .{ .label = "Report Issue", .command = 52 },
        .{ .label = "About Z IDE", .command = 53 },
    };
    const menus = [_]Menu{
        .{ .label = "File", .items = &file_items },
        .{ .label = "Edit", .items = &edit_items },
        .{ .label = "View", .items = &view_items },
        .{ .label = "Go", .items = &go_items },
        .{ .label = "Run", .items = &run_items },
        .{ .label = "Help", .items = &help_items },
    };

    const bar = Rect.init(0, 0, win.w, bar_h);

    // ===== 标签条 =====
    const tabs = [_]TabView{
        .{ .title = "app.zig", .icon = th.syn_type },
        .{ .title = "widgets.zig", .dirty = true, .icon = th.syn_fn },
        .{ .title = "theme.zig", .icon = th.syn_num },
        .{ .title = "gfx.zig", .icon = th.syn_keyword },
        .{ .title = "font.zig", .icon = th.syn_str },
        .{ .title = "platform.zig", .icon = th.syn_attr },
    };
    const tab_r = Rect.init(0, bar_h, win.w, 32);
    var tstate = TabState{};
    const tlay = tabLayout(c, tab_r, &tabs);
    _ = tabStrip(c, tab_r, &tabs, 1, th, &tstate, Mouse.at(tlay.rects[2].x + 30, tab_r.y + 16));

    // ===== 面包屑 =====
    const crumb = Rect.init(0, tab_r.bottom(), win.w, 20);
    breadcrumbs(c, crumb, &.{ "compiler", "src", "ide", "widgets.zig" }, th);

    // ===== 主区 =====
    const main_top = crumb.bottom();
    const main_h: i32 = 480;
    const explorer = Rect.init(0, main_top, 248, main_h);
    const editor = Rect.init(252, main_top, 520, main_h);
    var split_x: i32 = 250;

    // ---- 资源管理器 ----
    const ex_head = Rect.init(explorer.x, explorer.y, explorer.w, 22);
    demoHeader(c, ex_head, "EXPLORER", th);
    const tree_r = Rect.init(explorer.x, ex_head.bottom(), explorer.w, explorer.h - 22);
    demoPanel(c, tree_r, th);
    const rows = [_]TreeRow{
        .{ .label = "src", .is_dir = true, .expanded = true },
        .{ .label = "app.zig", .depth = 1 },
        .{ .label = "main.zig", .depth = 1, .mark = .modified },
        .{ .label = "ide", .depth = 1, .is_dir = true, .expanded = true },
        .{ .label = "widgets.zig", .depth = 2, .mark = .modified, .detail = "32 KB" },
        .{ .label = "widgets_test.zig", .depth = 2 },
        .{ .label = "gfx.zig", .depth = 2, .mark = .none, .detail = "18 KB" },
        .{ .label = "theme.zig", .depth = 2, .mark = .untracked },
        .{ .label = "font.zig", .depth = 2 },
        .{ .label = "platform.zig", .depth = 2, .mark = .deleted },
        .{ .label = "editor.zig", .depth = 2, .mark = .added },
        .{ .label = "docs", .is_dir = true },
        .{ .label = "tests", .is_dir = true },
        .{ .label = "README.md", .mark = .modified },
    };
    var trstate = TreeState{};
    const tgeo4 = treeRowGeo(tree_r, 0, 4, 2);
    _ = tree(c, tree_r, &rows, 6, 0, th, &trstate, Mouse.at(tgeo4.row.x + 90, tgeo4.row.y + 10));

    // ---- 分隔条 ----
    var split_state = SplitState{};
    _ = splitter(c, Rect.init(split_x - 3, main_top, 7, main_h), .vertical, &split_x, th, &split_state, Mouse.at(split_x, main_top + 200));

    // ---- 编辑器 ----
    c.fill(editor, th.bg);
    const gutter = Rect.init(editor.x, editor.y, 40, editor.h);
    c.fill(gutter, th.bg_gutter);
    c.vline(gutter.right() - 1, gutter.y, gutter.h, th.divider);
    var ln_buf: [8]u8 = undefined;
    var li: i32 = 0;
    while (li < 14) : (li += 1) {
        const s = std.fmt.bufPrint(&ln_buf, "{d}", .{li + 1}) catch "?";
        const active_line = li == 3;
        const rowr = Rect.init(gutter.x, gutter.y + 4 + li * 14, gutter.w - 8, 12);
        textRowRight(c, rowr, s, if (active_line) th.gutter_text_active else th.gutter_text, if (active_line) bold_opt else text_opt);
    }
    c.fill(Rect.init(editor.x + 40, editor.y + 4 + 3 * 14 - 3, editor.w - 40, 14), th.bg_current_line);
    demoCode(c, Rect.init(editor.x + 48, editor.y + 6, editor.w - 56, editor.h), th);

    // 查找框（textField，focused）
    const find_r = Rect.init(editor.right() - 8 - 148, editor.y + 8, 148, 24);
    _ = textField(c, find_r, "widget", 6, th, .{ .focused = true, .placeholder = "Find in file" });

    // ---- 右列：问题 / 命令面板 / 大纲 ----
    const prob_panel = Rect.init(776, main_top, 504, 160);
    var pl_buf: [64]u8 = undefined;
    const prob_head = std.fmt.bufPrint(&pl_buf, "PROBLEMS   3 errors   2 warnings", .{}) catch "PROBLEMS";
    demoHeader(c, Rect.init(prob_panel.x, prob_panel.y, prob_panel.w, 22), prob_head, th);
    const probs = [_]ProblemRow{
        .{ .severity = .err, .file = "compiler/src/ide/widgets.zig", .line = 218, .message = "expected expression, found '}'" },
        .{ .severity = .err, .file = "compiler/src/ide/widgets.zig", .line = 402, .message = "undefined symbol 'tabLayout'" },
        .{ .severity = .err, .file = "compiler/src/main.zig", .line = 57, .message = "no field named 'widgets' in struct 'App'" },
        .{ .severity = .warn, .file = "compiler/src/ide/app.zig", .line = 12, .message = "unused import: platform" },
        .{ .severity = .warn, .file = "compiler/src/ide/theme.zig", .line = 141, .message = "value never read" },
        .{ .severity = .info, .file = "compiler/src/ide/gfx.zig", .line = 302, .message = "note: checker / draw share geometry" },
    };
    var prob_state = ListState{};
    const prob_rows = Rect.init(prob_panel.x, prob_panel.y + 22, prob_panel.w, prob_panel.h - 22);
    demoPanel(c, prob_rows, th);
    _ = problemsList(c, prob_rows, &probs, 0, 0, th, &prob_state, Mouse.at(prob_panel.x + 120, prob_panel.y + 22 + 2 * row_h + 10));

    // 命令面板
    var pal_state = PaletteState{};
    const pal_items = [_]PaletteItem{
        .{ .label = "Z: Format Document", .detail = "Run z fmt on the current file", .shortcut = "Ctrl+Shift+I" },
        .{ .label = "Z: Check Project", .detail = "z check - frontend only, fast", .shortcut = "Ctrl+B" },
        .{ .label = "Z: Build & Run", .detail = "z build then execute the binary", .shortcut = "F5" },
        .{ .label = "View: Toggle Problems", .detail = "Show diagnostics panel" },
        .{ .label = "Theme: Light / Dark", .detail = "Switch the widget theme", .shortcut = "Ctrl+K T" },
    };
    _ = palette(c, Rect.init(776, main_top + 168, 504, 184), "wid", &pal_items, 0, th, &pal_state, Mouse.at(0, 0));

    // 大纲列表
    const outl = Rect.init(776, main_top + 360, 504, 120);
    demoHeader(c, Rect.init(outl.x, outl.y, outl.w, 20), "OUTLINE", th);
    const outl_rows = [_]ListRow{
        .{ .label = "ScrollState", .detail = "struct", .icon = .{ .color = th.syn_type, .ch = 'S' } },
        .{ .label = "scrollbar()", .detail = "fn", .icon = .{ .color = th.syn_fn, .ch = 'F' } },
        .{ .label = "tabStrip()", .detail = "fn", .icon = .{ .color = th.syn_fn, .ch = 'F' } },
        .{ .label = "demoPng()", .detail = "fn", .icon = .{ .color = th.syn_fn, .ch = 'F' } },
    };
    var outl_state = ListState{};
    const outl_rows_r = Rect.init(outl.x, outl.y + 20, outl.w, outl.h - 20);
    demoPanel(c, outl_rows_r, th);
    _ = list(c, outl_rows_r, &outl_rows, 1, 0, th, &outl_state, Mouse.at(outl.x + 100, outl.y + 20 + 3 * row_h + 10));

    // ===== 底部：输出 / 模态 / 右键菜单 =====
    const bottom_top = main_top + main_h;
    const bottom_h: i32 = win.h - bar_h - bottom_top;
    const output = Rect.init(0, bottom_top, 640, bottom_h);
    const out_lines = [_][]const u8{
        "> z check compiler/src/ide/widgets.zig",
        "info: analysing 14 files (frontend only, no zig cc)",
        "ok: widgets.zig 0 errors 0 warnings",
        "> z build",
        "compile: compiler/src/ide/app.zig",
        "error[E0201]: undefined symbol 'tabLayout'",
        "  --> compiler/src/ide/widgets.zig:402:13",
        "warning[L0003]: unused local 'tmp'",
        "  --> compiler/src/ide/theme.zig:141:9",
        "note: run with --verbose for full diagnostics",
        "build failed in 0.42s",
        "error: 1 error, 1 warning",
    };
    var out_state = ScrollState{ .first = 1, .hover = true };
    var frac_buf: [48]u8 = undefined;
    const view_rows: i32 = @divTrunc(output.h - 20, row_h);
    const frac = scrollV(c, output, @intCast(out_lines.len), view_rows, &out_state);
    const out_head = std.fmt.bufPrint(&frac_buf, "OUTPUT   scrolled {d}%", .{@as(i32, @intFromFloat(frac * 100.0))}) catch "OUTPUT";
    demoHeader(c, Rect.init(output.x, output.y, output.w, 20), out_head, th);
    outputView(c, Rect.init(output.x, output.y + 20, output.w, output.h - 20), &out_lines, th, &out_state);

    // 模态框
    // 遮罩只铺「对话框周围一圈」：演示时既能看到 dim 效果，又不遮住别的面板
    demoPanel(c, Rect.init(644, bottom_top, 400, bottom_h), th);
    const modal_area = Rect.init(644, bottom_top + 40, 400, 150);
    var modal_state = ModalState{};
    const mbtns = [_][]const u8{ "Save", "Don't Save", "Cancel" };
    const mlay = modalLayout(c, modal_area, "Save changes?", "compiler/src/ide/widgets.zig has unsaved changes.\nDo you want to save before closing?", &mbtns);
    const save_btn = modalButton(&mlay, 0);
    _ = modal(c, modal_area, "Save changes?", "compiler/src/ide/widgets.zig has unsaved changes.\nDo you want to save before closing?", &mbtns, th, &modal_state, Mouse.at(save_btn.x + 20, save_btn.y + 12));

    // 右键菜单
    const ctx_items = [_]MenuItem{
        .{ .label = "Reveal in Explorer", .command = 60 },
        .{ .label = "Copy Path", .shortcut = "Ctrl+K P", .command = 61 },
        .{ .kind = .separator },
        .{ .label = "Rename", .shortcut = "F2", .command = 62 },
        .{ .label = "Delete", .shortcut = "Del", .command = 63, .enabled = false },
        .{ .kind = .separator },
        .{ .label = "Format Document", .shortcut = "Ctrl+Shift+I", .command = 64 },
    };
    var ctx_state = MenuState{};
    const ctx_area = Rect.init(1056, bottom_top, 224, bottom_h);
    _ = contextMenu(c, ctx_area, .{ .x = 1060, .y = bottom_top + 8 }, &ctx_items, th, &ctx_state, Mouse.at(0, 0));

    // 悬停提示（锚定在树里的 widgets.zig 那一行）
    tooltip(c, win, tgeo4.row, "widgets.zig  -  modified  -  32 KB", th);

    // 浮动提示（叠在编辑器右下角）
    toast(c, editor, "Formatted widgets.zig in 42 ms", .ok, th);

    // ===== 状态栏 =====
    const sb = Rect.init(0, win.h - 24, win.w, 24);
    const segs = [_]Seg{
        .{ .text = "Ln 42, Col 12" },
        .{ .text = "Spaces: 4" },
        .{ .text = "UTF-8" },
        .{ .text = "LF" },
        .{ .text = "main", .color = th.text },
        .{ .text = "0 errors", .dot_color = th.ok, .color = th.ok },
    };
    statusBar(c, sb, "Z IDE 0.3  -  M3-70  -  offscreen render", &segs, th);

    // ===== 菜单栏 + 展开的下拉菜单（最后画 = 永远在最上层，跟真实 IDE 一样）=====
    var mstate = MenuState{ .open = 5 };
    const mbar_lay = menuBarLayout(c, bar, &menus);
    const help_anchor = mbar_lay.rects[5];
    const help_pop = popupLayout(c, help_anchor.x, help_anchor.bottom(), &help_items, win);
    _ = menuBar(c, bar, win, &menus, th, &mstate, Mouse.at(help_pop.rows[1].x + 40, help_pop.rows[1].y + 10));
}

/// 把所有控件画进 1280x800 的离屏 `Surface` 并写出 PNG。
/// 供 Lead 审阅与 CI 截图（`z ide --widgets-demo out.png` 的底层实现）。
pub fn demoPng(alloc: std.mem.Allocator, path: []const u8, th: Theme) !void {
    var s = try Surface.init(alloc, 1280, 800);
    defer s.deinit();
    drawDemo(s.canvas(), th);
    try s.writePng(path);
}

// ===========================================================================
// 单测：每个控件至少一个（绘制到 Surface 后断言尺寸 / 关键像素 / 返回值）
// ===========================================================================

fn testSurf(w: i32, h: i32) !Surface {
    return Surface.init(std.testing.allocator, w, h);
}

/// 只做测量的画布（不写像素，但 textWidth 与真实画布一致）。
fn nullCanvas() Canvas {
    const S = struct {
        var nc = gfx.NullCanvas{ .scratch = undefined };
    };
    return S.nc.canvas();
}

fn hasColor(s: *const Surface, col: Color) bool {
    for (s.px) |p| {
        if (Color.eql(p, col)) return true;
    }
    return false;
}

test "scrollbar：滑块几何、悬停色、拖动换算" {
    const th = Theme.dark();
    var s = try testSurf(20, 100);
    defer s.deinit();
    const c = s.canvas();
    c.fill(Rect.init(0, 0, 20, 100), th.bg_panel);

    const track = Rect.init(10, 0, 10, 100);
    var st = ScrollState{};
    scrollbar(c, track, 0, 10, 40, th, &st);
    try std.testing.expectEqual(@as(i32, 25), st.geo.thumb.h);
    try std.testing.expectEqual(@as(i32, 0), st.geo.thumb.y);
    try std.testing.expectEqual(@as(i32, 30), st.geo.max_first);
    // 滑块内缩后 x = track.x + 2，取滑块中心像素
    try std.testing.expect(Color.eql(th.scrollbar, s.at(15, 12)));

    // 悬停 → 换成 hover 色
    st.hover = true;
    scrollbar(c, track, 0, 10, 40, th, &st);
    try std.testing.expect(Color.eql(th.scrollbar_hover, s.at(15, 12)));

    // 滚到底：滑块贴底
    scrollbar(c, track, 30, 10, 40, th, &st);
    try std.testing.expectEqual(@as(i32, 75), st.geo.thumb.y);

    // 拖动：offset 0，鼠标到 y=50 → first ≈ 20
    st.drag_offset = 0;
    st.geo = scrollbarGeometry(track, 0, 10, 40);
    const f = scrollbarDragTo(&st, 50, 10, 40);
    try std.testing.expect(f > 15 and f < 25);
    try std.testing.expectEqual(f, st.first);

    // 内容不足一屏：不画滑块
    var st2 = ScrollState{};
    scrollbar(c, track, 0, 50, 10, th, &st2);
    try std.testing.expectEqual(@as(i32, 0), st2.geo.max_first);
}

test "scrollbarEx：轨道点击跳转 / 拖动 / 释放" {
    const th = Theme.dark();
    var s = try testSurf(20, 120);
    defer s.deinit();
    const c = s.canvas();
    c.fill(Rect.init(0, 0, 20, 120), th.bg_panel);
    const track = Rect.init(10, 0, 10, 100);
    var st = ScrollState{};

    // 点轨道中部（滑块原本在顶部）→ 滑块中心跳到点击处，并进入拖动
    scrollbarEx(c, track, 10, 40, th, &st, Mouse.atClick(15, 50));
    try std.testing.expect(st.drag_offset != null);
    try std.testing.expect(st.hover);
    try std.testing.expect(st.first > 10 and st.first < 20);

    // 继续拖到底部 → first 到底
    scrollbarEx(c, track, 10, 40, th, &st, .{ .pos = .{ .x = 15, .y = 100 }, .down = true });
    try std.testing.expectEqual(@as(i32, 30), st.first);

    // 松开 → 拖动结束
    scrollbarEx(c, track, 10, 40, th, &st, .{ .pos = .{ .x = 15, .y = 100 } });
    try std.testing.expect(st.drag_offset == null);
}

test "scrollV / scrollBy：夹紧与比例" {
    var st = ScrollState{};
    const nc = nullCanvas();
    const frac = scrollV(nc, Rect.init(0, 0, 100, 20), 100, 20, &st);
    try std.testing.expectApproxEqAbs(@as(f32, 0.0), frac, 0.001);

    st.first = 50;
    const frac2 = scrollV(nc, Rect.init(0, 0, 100, 20), 100, 20, &st);
    try std.testing.expectApproxEqAbs(@as(f32, 0.625), frac2, 0.001);

    st.first = 9999;
    _ = scrollV(nc, Rect.init(0, 0, 100, 20), 100, 20, &st);
    try std.testing.expectEqual(@as(i32, 80), st.first);

    scrollBy(&st, -10, 20, 100);
    try std.testing.expectEqual(@as(i32, 70), st.first);
    scrollBy(&st, 1000, 20, 100);
    try std.testing.expectEqual(@as(i32, 80), st.first);
}

test "tabStrip：布局 / 激活态底色 / 关闭按钮命中" {
    const th = Theme.dark();
    var s = try testSurf(400, 40);
    defer s.deinit();
    const c = s.canvas();
    const r = Rect.init(0, 0, 400, 32);
    const tabs = [_]TabView{
        .{ .title = "a.z" },
        .{ .title = "b.zig", .dirty = true },
        .{ .title = "c.zig", .icon = Color.hex(0x61afef) },
    };
    var st = TabState{};
    const lay = tabLayout(c, r, &tabs);
    try std.testing.expectEqual(@as(usize, 3), lay.count);
    // 第 2 个标签起点 > 第 1 个
    try std.testing.expect(lay.rects[1].x > lay.rects[0].x);

    // 只悬停：返回 -1，但 st.hover 正确
    var hit = tabStrip(c, r, &tabs, 0, th, &st, Mouse.at(lay.rects[1].x + 6, 16));
    try std.testing.expectEqual(@as(i32, -1), hit.index);
    try std.testing.expectEqual(@as(i32, 1), st.hover);
    // 激活标签底色 = th.bg
    try std.testing.expect(Color.eql(th.bg, s.at(2, 20)));

    // 点第 2 个标签的 × → close = true
    const cr = lay.close[1];
    hit = tabStrip(c, r, &tabs, 0, th, &st, Mouse.atClick(cr.x + 8, cr.y + 8));
    try std.testing.expectEqual(@as(i32, 1), hit.index);
    try std.testing.expect(hit.close);

    // 点第 3 个标签正文 → select
    hit = tabStrip(c, r, &tabs, 0, th, &st, Mouse.atClick(lay.rects[2].x + 8, 16));
    try std.testing.expectEqual(@as(i32, 2), hit.index);
    try std.testing.expect(!hit.close);
}

test "tree：行几何 / hover / 点击行与展开箭头" {
    const th = Theme.dark();
    var s = try testSurf(240, 120);
    defer s.deinit();
    const c = s.canvas();
    const r = Rect.init(0, 0, 240, 120);
    const rows = [_]TreeRow{
        .{ .label = "src", .is_dir = true, .expanded = true },
        .{ .label = "widgets.zig", .depth = 1, .mark = .modified },
        .{ .label = "theme.zig", .depth = 1 },
    };
    var st = TreeState{};
    // hover 第 2 行
    const g1 = treeRowGeo(r, 0, 1, 1);
    var hit = tree(c, r, &rows, 0, 0, th, &st, Mouse.at(g1.row.x + 70, g1.row.y + 10));
    try std.testing.expectEqual(@as(i32, -1), hit.index);
    try std.testing.expectEqual(@as(i32, 1), st.hover);
    // 选中行底色 = bg_select
    try std.testing.expect(Color.eql(th.bg_select, s.at(200, 10)));

    // 点击第 3 行 → index 2
    const g2 = treeRowGeo(r, 0, 2, 1);
    hit = tree(c, r, &rows, 0, 0, th, &st, Mouse.atClick(g2.row.x + 70, g2.row.y + 10));
    try std.testing.expectEqual(@as(i32, 2), hit.index);
    try std.testing.expect(!hit.arrow);

    // 点目录行的箭头 → arrow = true
    const g0 = treeRowGeo(r, 0, 0, 0);
    hit = tree(c, r, &rows, 0, 0, th, &st, Mouse.atClick(g0.arrow.x + 5, g0.arrow.y + 5));
    try std.testing.expectEqual(@as(i32, 0), hit.index);
    try std.testing.expect(hit.arrow);

    // 滚动：first = 1 时第 0 行画在 r.y - row_h（不可见，也不该命中）
    hit = tree(c, r, &rows, 0, 1, th, &st, Mouse.atClick(100, 5));
    try std.testing.expectEqual(@as(i32, 1), hit.index);
}

test "list：图标列 / 次要文本 / 选中与禁用" {
    const th = Theme.light();
    var s = try testSurf(240, 80);
    defer s.deinit();
    const c = s.canvas();
    const r = Rect.init(0, 0, 240, 80);
    const rows = [_]ListRow{
        .{ .label = "alpha", .detail = "fn", .icon = .{ .color = th.syn_fn, .ch = 'F' } },
        .{ .label = "beta", .detail = "struct", .icon = .{ .color = th.syn_type, .ch = 'S' } },
        .{ .label = "gamma", .disabled = true },
    };
    var st = ListState{};
    const g = listRowGeo(r, 0, 1, true);
    var click = list(c, r, &rows, 1, 0, th, &st, Mouse.at(g.row.x + 60, g.row.y + 10));
    try std.testing.expectEqual(@as(i32, -1), click);
    try std.testing.expectEqual(@as(i32, 1), st.hover);
    // 选中行底色（取行底部，避开文字）
    try std.testing.expect(Color.eql(th.bg_select, s.at(200, g.row.y + row_h - 3)));
    // 图标色块确实画了
    try std.testing.expect(hasColor(&s, th.syn_fn));

    click = list(c, r, &rows, 1, 0, th, &st, Mouse.atClick(g.row.x + 60, g.row.y + 10));
    try std.testing.expectEqual(@as(i32, 1), click);

    // 禁用行点了不返回
    const g2 = listRowGeo(r, 0, 2, false);
    click = list(c, r, &rows, 1, 0, th, &st, Mouse.atClick(g2.row.x + 60, g2.row.y + 10));
    try std.testing.expectEqual(@as(i32, -1), click);
}

test "tree/list：半行不画，文字不溢出面板" {
    const th = Theme.dark();
    var s = try testSurf(200, 60);
    defer s.deinit();
    const c = s.canvas();
    c.fill(Rect.init(0, 0, 200, 60), th.bg_panel);
    // 区域 = 1 整行 + 半行：第 2 行既画不下也不可点（与具体 row_h 解耦）
    const half = @divTrunc(row_h, 2);
    const r = Rect.init(0, 0, 200, row_h + half);
    const rows = [_]TreeRow{ .{ .label = "a" }, .{ .label = "b" } };
    var st = TreeState{};
    var hit = tree(c, r, &rows, -1, 0, th, &st, Mouse.atClick(100, row_h + 1));
    try std.testing.expectEqual(@as(i32, -1), hit.index);
    hit = tree(c, r, &rows, -1, 0, th, &st, Mouse.atClick(100, 10));
    try std.testing.expectEqual(@as(i32, 0), hit.index);
    // 半行区域里不应出现第 2 行的文字（bg_panel 保持干净）
    try std.testing.expect(Color.eql(th.bg_panel, s.at(100, row_h + half - 2)));
}

test "problemsList：级别色点 + file:line + 点击" {
    const th = Theme.dark();
    var s = try testSurf(300, 60);
    defer s.deinit();
    const c = s.canvas();
    const r = Rect.init(0, 0, 300, 60);
    const rows = [_]ProblemRow{
        .{ .severity = .err, .file = "a.zig", .line = 9, .message = "boom" },
        .{ .severity = .warn, .file = "b.zig", .line = 4, .message = "meh" },
    };
    var st = ListState{};
    const g = problemRowGeo(r, 0, 1);
    const click = problemsList(c, r, &rows, -1, 0, th, &st, Mouse.atClick(g.row.x + 100, g.row.y + 10));
    try std.testing.expectEqual(@as(i32, 1), click);
    // 两个级别色点都在
    try std.testing.expect(hasColor(&s, th.err));
    try std.testing.expect(hasColor(&s, th.warn));
    // 消息列在 file 列右侧，且 file:line 有内容（text 色点存在）
    try std.testing.expect(g.message.x > g.file.x);
    try std.testing.expect(hasColor(&s, th.text));
}

test "outputView：错误行用 err 色 + 滚动夹紧" {
    const th = Theme.dark();
    var s = try testSurf(300, 110);
    defer s.deinit();
    const c = s.canvas();
    const r = Rect.init(0, 0, 300, 110);
    const lines = [_][]const u8{
        "info: start",
        "error[E0201]: undefined symbol",
        "warning[L0003]: unused local",
        "ok: done",
    };
    var st = ScrollState{};
    outputView(c, r, &lines, th, &st);
    try std.testing.expect(hasColor(&s, th.err));
    try std.testing.expect(hasColor(&s, th.warn));
    try std.testing.expect(hasColor(&s, th.ok));

    // 内容不足一屏 → first 保持 0
    st.first = 5;
    outputView(c, r, &lines, th, &st);
    try std.testing.expectEqual(@as(i32, 0), st.first);

    // 行足够多时（> 3 行视口）能滚动且出现滚动条
    var many: [40][]const u8 = undefined;
    for (&many, 0..) |*m, i| {
        _ = i;
        m.* = "line";
    }
    st.first = 10;
    outputView(c, r, &many, th, &st);
    try std.testing.expectEqual(@as(i32, 10), st.first);
    try std.testing.expect(st.geo.max_first > 0);
    try std.testing.expect(Color.eql(th.scrollbar, s.at(297, 30)));
}

test "textField：placeholder / focused 边框 / 光标矩形" {
    const th = Theme.dark();
    var s = try testSurf(200, 40);
    defer s.deinit();
    const c = s.canvas();
    const r = Rect.init(4, 4, 180, 24);

    const caret = textField(c, r, "", 0, th, .{ .focused = true, .placeholder = "Type here" });
    // placeholder 用 text_faint 画出来了
    try std.testing.expect(hasColor(&s, th.text_faint));
    // focused 边框：左边框像素
    try std.testing.expect(Color.eql(th.border_focus, s.at(r.x, r.y + 8)));
    // 光标（空文本时贴在内边距起点）
    try std.testing.expectEqual(@as(i32, r.x + pad), caret.x);
    try std.testing.expectEqual(@as(i32, 1), caret.w);

    // 有文本 + caret 在末尾
    _ = textField(c, r, "widget", 6, th, .{ .focused = true, .caret_on = false });
    try std.testing.expect(hasColor(&s, th.text));
    // 非聚焦：边框用普通 border 色
    _ = textField(c, r, "x", 1, th, .{});
    try std.testing.expect(Color.eql(th.border, s.at(r.x, r.y + 8)));
}

test "textField：选区画在文字下面 / 长文本硬滚动" {
    const th = Theme.light();
    var s = try testSurf(200, 40);
    defer s.deinit();
    const c = s.canvas();
    const r = Rect.init(4, 4, 180, 24);

    // 选区覆盖全部文本：文字色仍必须可见（选区先画、字在上层）
    _ = textField(c, r, "abcdef", 6, th, .{ .focused = true, .sel = .{ 0, 6 } });
    try std.testing.expect(hasColor(&s, th.selection));
    try std.testing.expect(hasColor(&s, th.text));

    // 很长的一行 + 光标在末尾：光标必须落在内边距范围内
    const long = "a very long single line that will not fit";
    const caret = textField(c, r, long, long.len, th, .{ .focused = true });
    const inner = textFieldInner(r, false);
    try std.testing.expect(caret.x >= inner.x and caret.right() <= inner.right());
    // 末尾几个字符确实画出来了（不会整行被推出去）
    try std.testing.expect(hasColor(&s, th.text));
}

test "menuBar：打开下拉 / hover / 点击返回命令 / 禁用项" {
    const th = Theme.dark();
    var s = try testSurf(400, 160);
    defer s.deinit();
    const c = s.canvas();
    c.fill(Rect.init(0, 0, 400, 160), th.bg);
    const bounds = Rect.init(0, 0, 400, 160);
    const items = [_]MenuItem{
        .{ .label = "New", .shortcut = "Ctrl+N", .command = 7 },
        .{ .kind = .separator },
        .{ .label = "Exit", .enabled = false },
    };
    const menus = [_]Menu{
        .{ .label = "File", .items = &items },
        .{ .label = "Edit", .items = &.{} },
    };
    const bar = Rect.init(0, 0, 400, bar_h);
    var st = MenuState{};

    // 点 "File" → 打开
    var hit = menuBar(c, bar, bounds, &menus, th, &st, Mouse.atClick(12, 12));
    try std.testing.expectEqual(@as(i32, 0), hit.bar);
    try std.testing.expectEqual(@as(i32, 0), st.open);

    // 下拉位置（与控件内部同一套几何）
    const lay = menuBarLayout(c, bar, &menus);
    const pop = popupLayout(c, lay.rects[0].x, lay.rects[0].bottom(), &items, bounds);
    // 下拉底色 = bg_popup
    try std.testing.expect(Color.eql(th.bg_popup, s.at(pop.bg.right() - 4, pop.bg.y + 2)));

    // 点第一项 → 命令 7
    hit = menuBar(c, bar, bounds, &menus, th, &st, Mouse.atClick(pop.rows[0].x + 40, pop.rows[0].y + 10));
    try std.testing.expectEqual(@as(i32, 0), hit.menu);
    try std.testing.expectEqual(@as(i32, 0), hit.item);
    try std.testing.expectEqual(@as(u32, 7), hit.command.?);
    try std.testing.expectEqual(@as(i32, -1), st.open); // 点完自动关闭

    // 悬停禁用项：不产生命令
    st.open = 0;
    hit = menuBar(c, bar, bounds, &menus, th, &st, Mouse.at(pop.rows[2].x + 40, pop.rows[2].y + 10));
    try std.testing.expectEqual(@as(i32, 2), st.hover_item);
    try std.testing.expect(hit.command == null);

    // 点空白处 → dismiss
    hit = menuBar(c, bar, bounds, &menus, th, &st, Mouse.atClick(300, 140));
    try std.testing.expect(hit.dismiss);
    try std.testing.expectEqual(@as(i32, -1), st.open);
}

test "contextMenu：右键菜单命中与 dismiss" {
    const th = Theme.light();
    var s = try testSurf(320, 200);
    defer s.deinit();
    const c = s.canvas();
    c.fill(Rect.init(0, 0, 320, 200), th.bg);
    const bounds = Rect.init(0, 0, 320, 200);
    const items = [_]MenuItem{
        .{ .label = "Cut", .shortcut = "Ctrl+X", .command = 3 },
        .{ .label = "Copy", .shortcut = "Ctrl+C", .command = 4 },
    };
    var st = MenuState{};
    const pop = popupLayout(c, 40, 40, &items, bounds);
    var hit = contextMenu(c, bounds, .{ .x = 40, .y = 40 }, &items, th, &st, Mouse.atClick(pop.rows[1].x + 20, pop.rows[1].y + 10));
    try std.testing.expectEqual(@as(u32, 4), hit.command.?);
    // 下拉确实画在了 bg_popup 上
    try std.testing.expect(Color.eql(th.bg_popup, s.at(pop.bg.x + pop.bg.w - 3, pop.bg.y + 2)));

    // 点菜单外 → dismiss
    hit = contextMenu(c, bounds, .{ .x = 40, .y = 40 }, &items, th, &st, Mouse.atClick(300, 190));
    try std.testing.expect(hit.dismiss);
    try std.testing.expect(hit.command == null);
}

test "palette：输入行 / 结果命中 / 底部说明" {
    const th = Theme.dark();
    var s = try testSurf(600, 300);
    defer s.deinit();
    const c = s.canvas();
    c.fill(Rect.init(0, 0, 600, 300), th.bg);
    const area = Rect.init(0, 0, 600, 300);
    const items = [_]PaletteItem{
        .{ .label = "Z: Format Document", .detail = "run z fmt", .shortcut = "Ctrl+Shift+I" },
        .{ .label = "Z: Build & Run", .detail = "z build then run", .shortcut = "F5" },
    };
    var st = PaletteState{};
    const lay = paletteLayout(c, area, items.len);
    try std.testing.expectEqual(@as(usize, 2), lay.count);
    try std.testing.expect(lay.input.bottom() <= lay.rows[0].y);

    var res = palette(c, area, "zf", &items, 0, th, &st, Mouse.atClick(lay.rows[1].x + 20, lay.rows[1].y + 10));
    try std.testing.expectEqual(@as(i32, 1), res.index);
    try std.testing.expectEqual(@as(i32, 1), st.hover);
    // 选中行底色
    try std.testing.expect(hasColor(&s, th.bg_select));
    // 底部说明区文字（text_faint）存在
    try std.testing.expect(hasColor(&s, th.text_faint));

    // 点输入行
    res = palette(c, area, "zf", &items, 0, th, &st, Mouse.atClick(lay.input.x + 5, lay.input.y + 5));
    try std.testing.expect(res.input);
    try std.testing.expectEqual(@as(i32, -1), res.index);
}

test "fuzzyScore / fuzzyFilter" {
    try std.testing.expect(fuzzyScore("f", "Format") != null);
    try std.testing.expect(fuzzyScore("fd", "Format Document") != null);
    try std.testing.expect(fuzzyScore("zz", "Format Document") == null);
    // 前缀匹配分数 > 中间匹配
    const a = fuzzyScore("for", "format").?;
    const b = fuzzyScore("for", "utf8 format").?;
    try std.testing.expect(a > b);

    const items = [_]PaletteItem{
        .{ .label = "Open File" },
        .{ .label = "Open Folder" },
        .{ .label = "Close Tab" },
    };
    const got = try fuzzyFilter(std.testing.allocator, &items, "opf");
    defer std.testing.allocator.free(got);
    try std.testing.expect(got.len >= 1);
    try std.testing.expect(got[0] == 0 or got[0] == 1);
    const none = try fuzzyFilter(std.testing.allocator, &items, "xyz");
    defer std.testing.allocator.free(none);
    try std.testing.expectEqual(@as(usize, 0), none.len);
}

test "modal：遮罩 / 按钮行命中 / 返回按钮索引" {
    const th = Theme.dark();
    var s = try testSurf(400, 240);
    defer s.deinit();
    const c = s.canvas();
    c.fill(Rect.init(0, 0, 400, 240), th.bg);
    const area = Rect.init(0, 0, 400, 240);
    const btns = [_][]const u8{ "Save", "Cancel" };
    const lay = modalLayout(c, area, "Save changes?", "widgets.zig has unsaved changes.", &btns);
    try std.testing.expectEqual(@as(usize, 2), lay.button_count);
    // 第 0 个（默认）按钮在最左（Windows 习惯：Save / Don't Save / Cancel）
    const b0 = modalButton(&lay, 0);
    const b1 = modalButton(&lay, 1);
    try std.testing.expect(b0.x < b1.x);
    try std.testing.expect(b0.right() <= b1.x);

    var st = ModalState{};
    const idx = modal(c, area, "Save changes?", "widgets.zig has unsaved changes.", &btns, th, &st, Mouse.atClick(b1.x + 10, b1.y + 12));
    try std.testing.expectEqual(@as(i32, 1), idx);
    try std.testing.expectEqual(@as(i32, 1), st.hover_button);
    // 遮罩确实铺满（角落像素不是原背景色）
    try std.testing.expect(!Color.eql(th.bg, s.at(1, 1)));
    // 模态盒底色
    try std.testing.expect(Color.eql(th.bg_popup, s.at(lay.box.x + 4, lay.box.y + 4)));
}

test "statusBar：分段布局在栏内且互不重叠" {
    const th = Theme.light();
    var s = try testSurf(400, 24);
    defer s.deinit();
    const c = s.canvas();
    const r = Rect.init(0, 0, 400, 24);
    c.fill(r, th.bg);
    const segs = [_]Seg{
        .{ .text = "Ln 1, Col 2" },
        .{ .text = "Spaces: 4" },
        .{ .text = "UTF-8" },
        .{ .text = "0 errors", .dot_color = th.ok, .color = th.ok },
    };
    const lay = statusBarLayout(c, r, &segs);
    try std.testing.expectEqual(@as(usize, 4), lay.count);
    var i: usize = 0;
    while (i < lay.count) : (i += 1) {
        const sr = lay.segs[i];
        try std.testing.expect(sr.x >= r.x and sr.right() <= r.right());
        if (i + 1 < lay.count) {
            try std.testing.expect(sr.x >= lay.segs[i + 1].right());
        } else {
            try std.testing.expect(sr.x >= lay.left.x);
        }
    }
    statusBar(c, r, "Z IDE", &segs, th);
    try std.testing.expect(Color.eql(th.bg_bar, s.at(2, 2)));
    try std.testing.expect(hasColor(&s, th.ok));
}

test "toast：浮动提示色块与投影" {
    const th = Theme.dark();
    var s = try testSurf(300, 120);
    defer s.deinit();
    const c = s.canvas();
    const area = Rect.init(0, 0, 300, 120);
    c.fill(area, th.bg);
    const r = toastRect(c, area, "Saved!");
    try std.testing.expect(r.bottom() <= area.bottom() and r.w <= area.w);
    toast(c, area, "Saved!", .ok, th);
    try std.testing.expect(hasColor(&s, th.toast_bg));
    try std.testing.expect(hasColor(&s, th.ok));
    try std.testing.expect(hasColor(&s, th.text));
}

test "tooltip：贴在锚点下方并夹紧在 bounds 内" {
    const th = Theme.dark();
    var s = try testSurf(200, 100);
    defer s.deinit();
    const c = s.canvas();
    const bounds = Rect.init(0, 0, 200, 100);
    c.fill(bounds, th.bg);
    // 锚点靠右下，提示应向翻转/夹紧
    tooltip(c, bounds, Rect.init(150, 70, 40, 20), "detail text", th);
    try std.testing.expect(hasColor(&s, th.bg_popup));
    // 顶部锚点 → 下方绘制
    tooltip(c, bounds, Rect.init(4, 4, 40, 10), "top", th);
    // 提示框从 anchor.bottom() + 4 = 18 开始
    try std.testing.expect(Color.eql(th.bg_popup, s.at(6, 20)));
}

test "breadcrumbs：最后一段高亮 + 分隔符" {
    const th = Theme.dark();
    var s = try testSurf(400, 20);
    defer s.deinit();
    const c = s.canvas();
    const r = Rect.init(0, 0, 400, 20);
    breadcrumbs(c, r, &.{ "src", "ide", "widgets.zig" }, th);
    try std.testing.expect(hasColor(&s, th.text)); // 最后一段
    try std.testing.expect(hasColor(&s, th.text_dim)); // 中间的段
    try std.testing.expect(hasColor(&s, th.text_faint)); // 分隔符 /
    // 面板底色
    try std.testing.expect(Color.eql(th.bg_panel, s.at(399, 1)));
}

test "splitter：拖动改写 pos 并保持拖动状态" {
    const th = Theme.dark();
    var s = try testSurf(400, 100);
    defer s.deinit();
    const c = s.canvas();
    c.fill(Rect.init(0, 0, 400, 100), th.bg);
    const span = Rect.init(0, 0, 400, 100);
    var st = SplitState{};
    var pos: i32 = 200;

    // 未按下：不拖动
    try std.testing.expect(!splitter(c, span, .vertical, &pos, th, &st, Mouse.at(200, 50)));
    try std.testing.expectEqual(@as(i32, 200), pos);

    // 按下并拖动到 x=250（grab = 0）
    var m = Mouse.atClick(200, 50);
    try std.testing.expect(splitter(c, span, .vertical, &pos, th, &st, m));
    m.pos = .{ .x = 250, .y = 50 };
    _ = splitter(c, span, .vertical, &pos, th, &st, m);
    try std.testing.expectEqual(@as(i32, 250), pos);

    // 松开 → 停止拖动，pos 保持不变
    m.down = false;
    m.click = false;
    _ = splitter(c, span, .vertical, &pos, th, &st, m);
    try std.testing.expect(!st.dragging);
    try std.testing.expectEqual(@as(i32, 250), pos);
}

test "demoPng：写出 1280x800 PNG 且内容非空" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const path = "/tmp/z-ide-widgets-demo-test.png";
    const th = Theme.dark();
    try demoPng(arena.allocator(), path, th);
    const st = try std.fs.cwd().statFile(path);
    // 1280*800 未压缩 RGB ≈ 3.07 MB，至少得比这大不少才算图有内容
    try std.testing.expect(st.size > 1280 * 800 * 3 / 2);
    std.fs.cwd().deleteFile(path) catch {};

    // 浅色主题也必须能跑通
    const light_path = "/tmp/z-ide-widgets-demo-light-test.png";
    try demoPng(arena.allocator(), light_path, Theme.light());
    const st2 = try std.fs.cwd().statFile(light_path);
    try std.testing.expect(st2.size > 1024);
    std.fs.cwd().deleteFile(light_path) catch {};
}
