const std = @import("std");
const Allocator = std.mem.Allocator;

const builtin = @import("builtin");

const gt = @import("ghostty-vt");

const GhostelTerm = @import("GhostelTerm.zig");
const GlyphMetricsCache = @import("GlyphMetricsCache.zig");
const KittyRenderer = @import("KittyRenderer.zig");
const SavedBufferMarkers = @import("saved_markers.zig").SavedBufferMarkers;
const emacs = @import("emacs.zig");
const utils = @import("utils.zig");

const style_face = @import("style_face.zig");
pub const CellProps = style_face.CellProps;
pub const LinkId = style_face.LinkId;
pub const Hyperlink = style_face.Hyperlink;
const formatColor = style_face.formatColor;

const Self = @This();

/// Set to true while rendering is in progress
is_rendering: bool = false,

/// Synchronized output (mode 2026) closed since the last redraw.  Lets a
/// redraw through while the mode is open again, so a program that reopens
/// it within one write never looks frozen.
frame_completed: bool = false,

/// Allocator used by renderer-owned state.
alloc: Allocator,

/// Terminal being rendered.
term: *gt.Terminal,

/// Tracked pin of which row to render down from.
active_pin: *gt.Pin,

/// Identity of the screen currently rendered into the buffer.
rendered_screen: ScreenId,

/// Pin of the last rendered cursor position
rendered_cursor: ?gt.Pin,

/// Number of libghostty rows already materialized into the Emacs buffer.
rows_in_buffer: usize = 0,

/// Pending grid resize, committed on the next redraw.
pending_resize: ?ViewportSize = null,

/// Last size applied to the terminal; cell dimensions are logical pixels.
size: ViewportSize = .{ .cols = 1, .rows = 1, .cell_w = 1, .cell_h = 1 },

/// Accumulates adjacent dirty rows before inserting them into Emacs.
span: SpanContent,

/// Graphics layout and image realization, with its own renderer state.
kitty: KittyRenderer,

/// Cached font metrics and rendering parameters that affect glyph layout.
/// When any field changes between redraws the viewport is fully invalidated.
font_info: ?FontInfo = null,

/// Bold text coloring configuration.
bold_config: ?gt.Style.BoldColor = null,

/// Saved positions and pins for various buffer markers. Retained between
/// rendering passes to avoid allocations.
saved_markers: SavedBufferMarkers = .{},

/// Buffer range rewritten by the redraw in progress, or null when it has
/// painted nothing yet. Published so elisp can scan exactly what changed.
repainted: ?BufferRegion = null,
/// Pin the last render started from; every row from here down was walked.
rendered_from: ?gt.Pin = null,

/// Host-buffer region this terminal renders into, or null when it owns the
/// whole buffer.  Elisp installs the markers with `ghostel--set-region' and
/// they are re-read on every redraw, so text inserted above the region shifts
/// it naturally.  Only one live terminal may own a given host buffer.
render_region: ?RegionPos = null,

/// Mapping from screen rows to host-buffer lines for the redraw in progress.
/// The whole-buffer defaults are row 0 / position 1.
row_map: utils.RowMap = .{},

const BufferRegion = struct {
    min: usize,
    max: usize,
};

/// Positional snapshot of `render_region` taken at the start of a redraw.
const RegionPos = struct {
    start: usize,
    end: usize,
};

const ScreenId = struct {
    key: gt.ScreenSet.Key,
    generation: usize,
};

const FontInfo = struct {
    width: u32,
    ascent: u32,
    descent: u32,
    coverage: u32,
    glyph_scale_floor: f64,
    metrics_cache: GlyphMetricsCache = .{},

    pub fn deinit(self: *@This(), alloc: Allocator) void {
        self.metrics_cache.deinit(alloc);
    }
};

pub fn init(alloc: Allocator, env: emacs.Env, term: *gt.Terminal) !Self {
    const s = emacs.sym;

    env.defvarLocal("ghostel--query-font-cache", env.f("make-hash-table", .{
        s.@":test",
        s.eq,
    }));
    env.defvarLocal("ghostel--rendered-font", env.nil());
    // Nil keeps the classic whole-buffer target.  `ghostel--set-region'
    // installs the markers for an embedded terminal.
    env.defvarLocal("ghostel--render-region", env.nil());

    var renderer = Self{
        .alloc = alloc,
        .term = term,
        .active_pin = try term.screens.active.pages.trackPin(
            term.screens.active.pages.getTopLeft(.screen),
        ),
        .rendered_screen = currentScreenId(term),
        .rendered_cursor = null,
        .pending_resize = .{ .cols = term.cols, .rows = term.rows, .cell_w = 1, .cell_h = 1 },
        .span = .{ .alloc = alloc },
        .kitty = .init(alloc, env),
    };
    // Only apply the size here: `commitResize` may erase the render target,
    // and an embedded terminal's host buffer gets its region installed by
    // Elisp after this returns.  Erasing now would destroy host content the
    // terminal is only supposed to add a region to.
    try renderer.applyPendingResize(env);
    return renderer;
}

pub fn deinit(self: *Self) void {
    self.saved_markers.deinit(self.alloc);
    self.span.deinit();
    self.kitty.deinit();
    self.untrackActivePinIfLive();
    if (self.font_info) |*fi| fi.deinit(self.alloc);
}

fn currentScreenId(term: *gt.Terminal) ScreenId {
    return .{
        .key = term.screens.active_key,
        .generation = term.screens.generation(term.screens.active_key),
    };
}

/// Return the host-buffer region this terminal renders into.
///
/// The region is a buffer-local cons of two markers installed by
/// `ghostel--set-region', so edits above or below it move the region with
/// the surrounding text.  Nil means the terminal owns the whole buffer.
///
/// A non-nil value always carries two *attached* markers in the same host
/// buffer: `ghostel--set-region' only stores a complete pair, `finish'
/// clears the variable before the buffer (and therefore the markers) can
/// go away, and a dead buffer cannot redraw.  A nil marker position is
/// therefore treated as "no region"; the debug assertion catches a future
/// caller that breaks that invariant.
fn regionPos(env: emacs.Env) ?RegionPos {
    const val = env.symbolValue("ghostel--render-region");
    if (env.isNil(val)) return null;

    const start_val = env.f("marker-position", .{env.f("car", .{val})});
    const end_val = env.f("marker-position", .{env.f("cdr", .{val})});
    if (env.isNil(start_val) or env.isNil(end_val)) {
        // Unreachable for the lifecycle described above.  Trip in Debug
        // builds if that changes, but keep release behaviour as "no region".
        if (comptime builtin.mode == .debug) std.debug.assert(false);
        return null;
    }

    const start = env.cast(usize, start_val);
    const end = env.cast(usize, end_val);
    if (end < start) return null;
    return .{ .start = start, .end = end };
}

/// Build the row-to-line mapping for REGION, whose start must be a line start.
fn rowMapFor(env: emacs.Env, region: RegionPos) utils.RowMap {
    const saved = env.f("point", .{});
    defer _ = env.f("goto-char", .{saved});

    _ = env.f("goto-char", .{region.start});
    const line = env.cast(usize, env.f("line-number-at-pos", .{}));
    return .{ .row_base = line - 1, .base_pos = region.start };
}

fn untrackActivePinIfLive(self: *Self) void {
    if (self.term.screens.generation(self.rendered_screen.key) != self.rendered_screen.generation) {
        return;
    }

    const screen = self.term.screens.get(self.rendered_screen.key) orelse return;
    screen.pages.untrackPin(self.active_pin);
}

pub fn resize(self: *Self, cols: u16, rows: u16, cell_w: u32, cell_h: u32, pixel_scale: u32) !void {
    if (cols == 0 or rows == 0 or cell_w == 0 or cell_h == 0 or pixel_scale == 0) {
        return error.InvalidSize;
    }

    const physical_w = std.math.mul(u32, cell_w, pixel_scale) catch return error.InvalidSize;
    const physical_h = std.math.mul(u32, cell_h, pixel_scale) catch return error.InvalidSize;
    _ = std.math.mul(u32, cols, physical_w) catch return error.InvalidSize;
    _ = std.math.mul(u32, rows, physical_h) catch return error.InvalidSize;
    const width_px = std.math.mul(u32, self.term.cols, physical_w) catch return error.InvalidSize;
    const height_px = std.math.mul(u32, self.term.rows, physical_h) catch return error.InvalidSize;
    self.pending_resize = .{
        .cols = cols,
        .rows = rows,
        .cell_w = cell_w,
        .cell_h = cell_h,
        .pixel_scale = pixel_scale,
    };

    // Applied now rather than at commit so size reports and kitty placement
    // math see real cells before the first redraw. Not via `Terminal.resize`:
    // that also clears synchronized-output mode.
    self.term.width_px = width_px;
    self.term.height_px = height_px;
}

pub fn redraw(self: *Self, env: emacs.Env, force_full: bool, force_sync: bool) !bool {
    if (!force_sync and !self.frame_completed and self.term.modes.get(.synchronized_output)) return false;
    if (self.is_rendering) return error.ReentrantRedraw;
    self.is_rendering = true;
    defer self.is_rendering = false;
    defer self.span.clear();

    self.repainted = null;

    // Resolve the host-buffer target once per redraw.  The markers keep the
    // region in place while the host buffer is edited above it.
    self.render_region = regionPos(env);
    self.row_map = if (self.render_region) |region| rowMapFor(env, region) else .{};
    defer {
        self.render_region = null;
        self.row_map = .{};
    }

    const screen = self.term.screens.active;
    try self.saved_markers.save(self.alloc, env);
    defer self.saved_markers.restoreAndClear(screen, env, self.row_map);

    if (force_full) try self.clear(env);
    try self.updateFontInfo(env);
    if (!std.meta.eql(self.rendered_screen, currentScreenId(self.term))) {
        try self.clear(env);
    }
    try self.invalidate(env);
    // Eviction uses geometry from the last render, so it must precede resize.
    self.evictScrollback(env);
    self.gotoActiveStart(env);
    try self.commitResize(env);

    const from = if (screen.no_scrollback)
        screen.pages.getTopLeft(.active)
    else
        self.active_pin.*;
    self.rendered_from = from;
    try self.render(env, from);

    try self.renderCursor(env);

    self.active_pin.* = screen.pages.getTopLeft(.active);
    clearPageDirtyFlags(self.active_pin.node);
    self.rows_in_buffer = if (screen.no_scrollback)
        screen.pages.rows
    else
        screen.pages.total_rows;

    if (self.repainted) |r| {
        env.set("ghostel--repainted-region", env.cons(r.min, r.max));
    } else {
        env.set("ghostel--repainted-region", env.nil());
    }
    self.frame_completed = false;
    return true;
}

fn clearPageDirtyFlags(from_node: *gt.PageList.List.Node) void {
    var node: ?*gt.PageList.List.Node = from_node;
    while (node) |n| : (node = n.next) n.page().dirty = false;
}

fn invalidate(self: *Self, env: emacs.Env) !void {
    const scrollback_cleared = self.rows_in_buffer > self.term.rows and
        self.active_pin.eql(self.term.screens.active.pages.getTopLeft(.screen));

    if (scrollback_cleared) {
        try self.clear(env);
    }
}

fn updateFontInfo(self: *Self, env: emacs.Env) !void {
    const new_font = getDefaultFont(env);
    const current_font = env.symbolValue("ghostel--rendered-font");

    const raw_floor = env.symbolValue("ghostel-glyph-scale-floor");
    const floor = std.math.clamp(env.asFloat(raw_floor, 0.0), 0.0, 1.0);

    // Fast path: nothing changed since last redraw.
    if (env.eq(new_font, current_font) and
        (self.font_info == null or self.font_info.?.glyph_scale_floor == floor))
    {
        return;
    }

    _ = env.set("ghostel--rendered-font", new_font);

    if (self.font_info) |*fi| {
        fi.deinit(self.alloc);
        self.font_info = null;
    }

    if (env.isNotNil(new_font)) {
        const default_font_info = self.queryFont(env, new_font);
        // The value is a vector:
        // [ NAME FILENAME PIXEL-SIZE SIZE ASCENT DESCENT SPACE-WIDTH AVERAGE-WIDTH
        //   CAPABILITY ]
        const cell_ascent = env.cast(u32, env.vecGet(default_font_info, 4));
        const cell_descent = env.cast(u32, env.vecGet(default_font_info, 5));

        self.font_info = .{
            .width = env.cast(u32, env.vecGet(default_font_info, 6)),
            .ascent = cell_ascent,
            .descent = cell_descent,
            .coverage = probeCoverage(env, new_font),
            .glyph_scale_floor = floor,
        };
    }

    try self.clear(env);
}

fn getDefaultFont(env: emacs.Env) emacs.Value {
    const s = emacs.sym;

    const probe = env.f("propertize", .{ " ", s.face, s.default });
    const remapped_font = env.f("font-at", .{ 0, env.f("selected-window", .{}), probe });
    if (env.isNotNil(env.f("fontp", .{ remapped_font, s.@"font-object" }))) {
        return remapped_font;
    }

    const font = env.f("face-attribute", .{ s.default, s.@":font" });
    if (env.isNil(env.f("fontp", .{ font, s.@"font-object" }))) return env.nil();
    return font;
}

fn queryFont(_: *Self, env: emacs.Env, font: emacs.Value) emacs.Value {
    const cache = env.symbolValue("ghostel--query-font-cache");
    const cached = env.f("gethash", .{ font, cache });
    if (env.isNotNil(cached)) return cached;

    return env.f("puthash", .{
        font,
        env.f("query-font", .{font}),
        cache,
    });
}

fn probeCoverage(env: emacs.Env, font: emacs.Value) u32 {
    const start_probe: u32 = 0xFF;
    const max_probe: u32 = 0x300;
    for (start_probe..max_probe) |x| {
        const has_char = env.isNotNil(env.f("font-has-char-p", .{ font, x }));
        if (!has_char) return @intCast(x);
    }

    return max_probe;
}

/// Emacs-supplied grid, logical cell dimensions, and backing density.
const ViewportSize = struct {
    cols: u16,
    rows: u16,
    cell_w: u32,
    cell_h: u32,
    pixel_scale: u32 = 1,
};

/// Resolve a page-local hyperlink id to the URI and stable link id we store
/// on Emacs text properties. Returned slices borrow from `page` memory; callers
/// must copy them into Emacs values during the current render pass.
fn resolveHyperlink(page: *const gt.page.Page, local_id: gt.size.HyperlinkCountInt) ?Hyperlink {
    if (local_id == 0) return null;

    const entry = page.hyperlink_set.get(page.memory, local_id);
    const link_id: LinkId = switch (entry.id) {
        .explicit => |slice| .{ .explicit = slice.slice(page.memory) },
        .implicit => |v| .{ .implicit = @intCast(v) },
    };

    return .{
        .id = link_id,
        .uri = entry.uri.slice(page.memory),
    };
}

/// Apply text properties to a region of the buffer.
fn applyProps(
    self: *Self,
    env: emacs.Env,
    start: usize,
    end: usize,
    node: *gt.PageList.List.Node,
    prop_key: *const CellPropKey,
) !void {
    if (start >= end) return;
    const s = emacs.sym;

    const start_val = env.makeValue(start);
    const end_val = env.makeValue(end);

    if (try self.getFace(env, node, prop_key)) |face| {
        _ = env.f("put-text-property", .{
            start_val,
            end_val,
            s.face,
            face,
        });
    }

    const hyperlink = resolveHyperlink(node.page(), prop_key.hyperlink_id);
    if (hyperlink) |link| {
        _ = env.f("put-text-property", .{
            start_val,
            end_val,
            s.@"help-echo",
            env.makeString(link.uri),
        });
        _ = env.f(
            "put-text-property",
            .{
                start_val,
                end_val,
                s.@"mouse-face",
                s.highlight,
            },
        );
        _ = env.f(
            "put-text-property",
            .{
                start_val,
                end_val,
                s.keymap,
                env.symbolValue("ghostel-link-map"),
            },
        );

        // Stored as a string (explicit) or integer (implicit), so elisp `equal' returns true
        // only when both kind and value match. A user-supplied explicit id like "42" never
        // collides with an implicit counter of 42.
        const id_val: emacs.Value = switch (link.id) {
            .explicit => |str| env.makeString(str),
            .implicit => |n| env.makeInteger(@intCast(n)),
        };
        _ = env.f("put-text-property", .{
            start_val,
            end_val,
            s.@"ghostel-link-id",
            id_val,
        });
    }

    switch (prop_key.semantic_content) {
        .prompt => _ = env.f("put-text-property", .{
            start_val,
            end_val,
            s.@"ghostel-prompt",
            env.t(),
        }),
        .input => _ = env.f("put-text-property", .{
            start_val,
            end_val,
            s.@"ghostel-input",
            env.t(),
        }),
        else => {},
    }
}

fn getFace(
    self: *Self,
    env: emacs.Env,
    node: *gt.PageList.List.Node,
    key: *const CellPropKey,
) !?emacs.Value {
    return if (key.style_id != 0)
        try style_face.buildFacePlist(
            env,
            node.page().styles.get(node.page().memory, key.style_id),
            &self.term.colors.palette.current,
            self.bold_config,
        )
    else if (key.bg_color.tag != .none)
        try style_face.buildFacePlist(
            env,
            &gt.Style{ .bg_color = key.bg_color },
            &self.term.colors.palette.current,
            self.bold_config,
        )
    else
        null;
}

// TODO: Style ID type is not exported from ghostty-vt for some reason.
//       We should file an issue.
const StyleId = @FieldType(gt.page.Cell, "style_id");

/// Compact key for deciding where Emacs text-property runs begin and end.
const CellPropKey = struct {
    style_id: StyleId,
    hyperlink_id: gt.size.HyperlinkCountInt,
    semantic_content: gt.page.Cell.SemanticContent,
    bg_color: gt.Style.Color,

    fn create(page: *const gt.Page, cell: *const gt.page.Cell) ?CellPropKey {
        const hyperlink_id = if (cell.hyperlink) page.lookupHyperlink(cell) else null;
        const bg_color: gt.Style.Color = switch (cell.content_tag) {
            .bg_color_palette => .palette(cell.content.color_palette.data),
            .bg_color_rgb => .rgb(.{
                .r = cell.content.color_rgb.r,
                .g = cell.content.color_rgb.g,
                .b = cell.content.color_rgb.b,
            }),
            else => .none,
        };

        if (cell.style_id == 0 and
            hyperlink_id == null and
            cell.semantic_content == .output and
            bg_color.tag == .none)
        {
            return null;
        }

        return .{
            .style_id = cell.style_id,
            .hyperlink_id = hyperlink_id orelse 0,
            .semantic_content = cell.semantic_content,
            .bg_color = bg_color,
        };
    }

    /// Whether a space with this key looks different from a plain space.
    fn spaceVisiblyStyled(self: *const CellPropKey, page: *const gt.Page) bool {
        if (self.bg_color.tag != .none) return true;
        if (self.style_id == 0) return false;
        const style = page.styles.get(page.memory, self.style_id);
        const f = style.flags;
        return style.bg_color.tag != .none or f.inverse or f.strikethrough or
            f.overline or f.underline != .none;
    }
};

pub const SpanContent = struct {
    const Run = struct {
        start_char: usize,
        end_char: usize,
        key: ?CellPropKey,
        image: ?emacs.Value,
    };

    const RowMetadata = struct {
        offset: usize,
        flags: packed struct {
            wrap: bool = false,
            prompt_continuation: bool = false,
        },
    };

    const CellInfo = struct {
        col: usize,
        char_start: usize,
        char_end: usize,
        text_start: usize,
        text_end: usize,
        wide: bool,
        page_serial: u64,
        style_id: StyleId,

        fn precedingByte(self: *const @This(), buf: []const u8) ?u8 {
            return if (self.text_start == 0) null else buf[self.text_start - 1];
        }

        fn followingByte(self: *const @This(), buf: []const u8) ?u8 {
            // -1, excluding newline
            return if (self.text_end < buf.len - 1) buf[self.text_end] else null;
        }

        fn followingCellProtected(self: *const @This(), span: *const SpanContent) bool {
            const pos = self.char_end;
            if (span.cursor_char_pos) |cursor_pos| {
                if (cursor_pos == pos) return true;
            }
            for (span.runs.items) |run| {
                if (pos >= run.start_char and pos < run.end_char) {
                    if (run.image != null) return true;
                    const key = run.key orelse return false;
                    return key.spaceVisiblyStyled(span.node.?.page());
                }
            }
            return false;
        }

        fn metricsKey(self: *const @This(), buf: []const u8) GlyphMetricsCache.Key {
            return .{
                .page_serial = self.page_serial,
                .style_id = self.style_id,
                .utf8 = .{ .borrowed = buf[self.text_start..self.text_end] },
            };
        }
    };

    alloc: Allocator,

    /// UTF-8 text for the accumulated rows.
    text: std.ArrayList(u8) = .empty,

    /// Row flags and their newline character offsets, separate from cell runs.
    row_metadata: std.ArrayList(RowMetadata) = .empty,

    /// Cells whose glyph metrics need display-property adjustment.
    adjust_cells: std.ArrayList(CellInfo) = .empty,

    /// The number of codepoints (as opposed to bytes) in the text. Emacs
    /// treats each codepoint as a separate character for buffer positions, even
    /// if it doesn't necessarily render as such.
    char_len: usize = 0,

    /// A list of continuous property runs
    runs: std.ArrayList(Run) = .empty,

    /// The character position of the cursor
    cursor_char_pos: ?usize = null,

    /// The node this span comes from
    node: ?*gt.PageList.List.Node = null,

    pub fn addRow(
        self: *SpanContent,
        env: emacs.Env,
        renderer: *Self,
        row_pin: gt.Pin,
        adjustment_threshold: u32,
    ) !usize {
        return if (try renderer.kitty.getRow(env, renderer.term, row_pin)) |image_row|
            self.addRowImpl(env, renderer, row_pin, adjustment_threshold, image_row, true)
        else
            self.addRowImpl(env, renderer, row_pin, adjustment_threshold, undefined, false);
    }

    fn addRowImpl(
        self: *SpanContent,
        env: emacs.Env,
        renderer: *Self,
        row_pin: gt.Pin,
        adjustment_threshold: u32,
        image_row: KittyRenderer.Row,
        comptime with_images: bool,
    ) !usize {
        if (self.node) |n| std.debug.assert(n == row_pin.node);
        self.node = row_pin.node;

        const term = renderer.term;
        const screen = term.screens.active;

        const row_start = self.char_len;
        // Position at the end of the last non-blank cell; final row length
        // is trimmed back to this. Any run of blank cells past the end is
        // discarded along with their default-style trailing padding.
        var trim_byte_len: usize = self.text.items.len;
        var trim_char_len: usize = self.char_len;

        const cursor_col = if (isSameRow(row_pin, screen.cursor.page_pin.*))
            screen.cursor.page_pin.x
        else
            null;

        const page = row_pin.node.page();
        const row = row_pin.rowAndCell().row;
        var current_prop_key: ?CellPropKey = null;
        var current_image: ?emacs.Value = null;
        var first_cell = true;
        var images: KittyRenderer.Row.Iterator = if (with_images)
            image_row.iterator(env)
        else
            undefined;
        for (page.getCells(row), 0..) |*cell, col| {
            const has_cursor = @as(u16, @intCast(col)) == cursor_col;
            if (has_cursor) self.cursor_char_pos = self.char_len;

            if (cell.wide == .spacer_tail) continue;
            const image = if (with_images) images.imageAt(col) else null;
            const has_image = image != null;
            if (cell.wide == .spacer_head and !has_image) continue;

            const prop_key = CellPropKey.create(page, cell);
            if (first_cell or !std.meta.eql(prop_key, current_prop_key) or
                (with_images and !imagesEqual(env, image, current_image)))
            {
                try self.runs.append(self.alloc, .{
                    .start_char = self.char_len,
                    .end_char = self.char_len,
                    .key = prop_key,
                    .image = image,
                });
                current_prop_key = prop_key;
                current_image = image;
                first_cell = false;
            }

            const byte_start = self.text.items.len;
            const char_start = self.char_len;

            var codepoint: u21 = if (cell.hasText()) cell.codepoint() else ' ';
            var has_grapheme = cell.hasGrapheme();
            if (codepoint == gt.kitty.graphics.unicode.placeholder) {
                codepoint = ' ';
                has_grapheme = false;
            }
            try self.appendCodepoints(&[1]u21{codepoint});
            if (has_grapheme) {
                try self.appendCodepoints(page.lookupGrapheme(cell).?);
            }

            // If this is a grapheme cluster, or if the char is not covered by
            // the default font, we register it as needing font glyph adjustment
            // to fit into the monospace grid.
            if (!has_image and (has_grapheme or codepoint >= adjustment_threshold)) {
                try self.adjust_cells.append(self.alloc, .{
                    .col = @intCast(col),
                    .char_start = @intCast(char_start),
                    .char_end = @intCast(self.char_len),
                    .text_start = byte_start,
                    .text_end = self.text.items.len,
                    .wide = cell.wide == .wide,
                    .page_serial = row_pin.node.serial,
                    .style_id = if (current_prop_key) |key| key.style_id else 0,
                });
            }

            const last_run = &self.runs.items[self.runs.items.len - 1];
            last_run.end_char = self.char_len;

            // We trim cells that neither have content nor styling. A blank
            // cursor cell only requires enough whitespace to place point at
            // the cursor column, not an extra rendered space under it.
            if (has_image or cell.hasText() or last_run.key != null) {
                trim_byte_len = self.text.items.len;
                trim_char_len = self.char_len;
            } else if (has_cursor) {
                trim_byte_len = byte_start;
                trim_char_len = char_start;
            }
        }

        // Check display construction once per row, before committing it.
        if (with_images) try env.checkNonLocalExit();

        // Trim trailing blank cells. Style runs extending past the trim point
        // are clipped when properties are applied.
        self.text.shrinkRetainingCapacity(trim_byte_len);
        self.char_len = trim_char_len;
        self.runs.items[self.runs.items.len - 1].end_char = trim_char_len;

        const metadata: RowMetadata = .{
            .offset = self.char_len,
            .flags = .{
                .wrap = row.wrap,
                .prompt_continuation = row.semantic_prompt == .prompt_continuation,
            },
        };
        if (!std.meta.eql(metadata.flags, .{}))
            try self.row_metadata.append(self.alloc, metadata);
        try self.appendCodepoints(&[1]u21{'\n'});

        return self.char_len - row_start;
    }

    fn imagesEqual(env: emacs.Env, a: ?emacs.Value, b: ?emacs.Value) bool {
        return a == b or (a != null and b != null and env.eq(a.?, b.?));
    }

    fn appendCodepoints(self: *SpanContent, cluster: []const u21) !void {
        for (cluster) |cp| {
            const slice = try self.text.addManyAsSlice(
                self.alloc,
                try std.unicode.utf8CodepointSequenceLength(cp),
            );
            _ = try std.unicode.utf8Encode(cp, slice);
            self.char_len += 1;
        }
    }

    pub fn clear(self: *SpanContent) void {
        self.text.clearRetainingCapacity();
        self.row_metadata.clearRetainingCapacity();
        self.adjust_cells.clearRetainingCapacity();
        self.runs.clearRetainingCapacity();
        self.char_len = 0;
        self.cursor_char_pos = null;
        self.node = null;
    }

    pub fn deinit(self: *SpanContent) void {
        self.text.deinit(self.alloc);
        self.row_metadata.deinit(self.alloc);
        self.adjust_cells.deinit(self.alloc);
        self.runs.deinit(self.alloc);
    }
};

fn adjustGlyphs(
    self: *Self,
    env: emacs.Env,
    span_start: usize,
) !void {
    if (self.span.adjust_cells.items.len == 0) return;
    if (self.font_info == null) return;
    const window = env.f("selected-window", .{});
    if (env.isNil(window)) return;
    // Metrics come from `font-at', which signals unless WINDOW displays the
    // buffer being rendered.  A redraw of a buffer no window shows (the final
    // flush when a `ghostel-compile' run ends hidden) has no such window, so
    // leave the glyphs at their default size rather than fail the render.
    if (!env.eq(env.f("window-buffer", .{window}), env.f("current-buffer", .{}))) return;

    for (self.span.adjust_cells.items) |*cell| {
        try self.adjustGlyph(env, window, span_start, cell);
    }
}

fn adjustGlyph(
    self: *Self,
    env: emacs.Env,
    window: emacs.Value,
    span_start: usize,
    cell: *const SpanContent.CellInfo,
) !void {
    const s = emacs.sym;
    const default_font_info = self.font_info.?;

    const start_val = env.makeValue(span_start + cell.char_start);
    const end_val = env.makeValue(span_start + cell.char_end);
    const metrics = try self.getGlyphMetrics(env, window, span_start, cell) orelse return;

    // Skip adjustments if size already matches perfectly
    const native_char_width: i64 = if (cell.wide) 2 else 1;
    const native_slot_width = default_font_info.width * native_char_width;
    if (metrics.width == native_slot_width and
        metrics.ascent == default_font_info.ascent and
        metrics.descent == default_font_info.descent) return;

    const char_width = self.adjustWidth(env, span_start, cell, metrics);
    const slot_width = default_font_info.width * char_width;

    // Height is clamped per side, not on the sum: the row realizes
    // max(ascent) + max(descent) across all glyphs sharing the baseline, so a
    // glyph grows the row if either its ascent exceeds the default ascent or
    // its descent exceeds the default descent.  Scaling by the sum ratio
    // (default_height / glyph_height) can leave one side over the line — e.g. a
    // glyph that is tall above the baseline but shallow below it.  Bounding
    // each side independently is the exact clamp.
    const scale_width = @as(f64, @floatFromInt(slot_width)) /
        @as(f64, @floatFromInt(metrics.width));
    const scale_ascent = @as(f64, @floatFromInt(default_font_info.ascent)) /
        @as(f64, @floatFromInt(metrics.ascent));
    const scale_descent = @as(f64, @floatFromInt(default_font_info.descent)) /
        @as(f64, @floatFromInt(metrics.descent));
    const computed_scale = @min(scale_width, @min(scale_ascent, scale_descent));
    const scale = @max(computed_scale, default_font_info.glyph_scale_floor);

    // Display height is applied as a scale to the pixel size of the font. In
    // order to not have it be rounded up by Emacs and have the cell overflow,
    // explicitly floor it.
    const pixel_size: f64 = @floatFromInt(metrics.pixel_size);
    const quantized_scale = @floor(pixel_size * scale) / pixel_size;

    const min_width_spec = env.list(.{ s.@"min-width", env.list(.{env.list(.{slot_width})}) });
    const scale_spec = env.list(.{ s.height, quantized_scale });
    const display_spec = env.list(.{ min_width_spec, scale_spec });
    _ = env.f("put-text-property", .{
        start_val,
        end_val,
        s.display,
        display_spec,
    });
}

fn adjustWidth(
    self: *Self,
    env: emacs.Env,
    span_start: usize,
    cell: *const SpanContent.CellInfo,
    metrics: GlyphMetricsCache.Metrics,
) i64 {
    const s = emacs.sym;
    const default_font_info = self.font_info.?;

    if (cell.wide) {
        // Cell is already wide
        return 2;
    }

    // Let's check if we can claim some space after the glyph to be able to render
    // it larger than the cell size while still maintaining alignment.
    const cell_aspect = @as(f64, @floatFromInt(default_font_info.width)) /
        @as(f64, @floatFromInt(default_font_info.ascent + default_font_info.descent));
    const glyph_aspect = @as(f64, @floatFromInt(metrics.width)) /
        @as(f64, @floatFromInt(metrics.ascent + metrics.descent));

    if (glyph_aspect < cell_aspect) {
        // We don't even need more space
        return 1;
    }

    if (cell.col + 1 >= self.term.cols) {
        // Can't claim out of bounds
        return 1;
    }

    // We don't let glyphs claim space unless it truly stands alone with space
    // on both sides since otherwise it leads to visually inconsistent sizing.
    // A newline is a span-local row boundary, equivalent to no neighboring cell.
    const preceding = cell.precedingByte(self.span.text.items);
    const following = cell.followingByte(self.span.text.items);
    const empty_before = preceding == null or preceding.? == ' ' or preceding.? == '\n';
    const empty_after = following == null or following.? == ' ' or following.? == '\n';
    if (!empty_before or !empty_after) return 1;
    if (cell.followingCellProtected(&self.span)) return 1;

    // We can claim the space after, but if it's a space, we must first hide it.
    if (following) |c| {
        if (c == ' ') {
            const claim_pos = span_start + cell.char_end;
            _ = env.f("put-text-property", .{
                claim_pos,
                claim_pos + 1,
                s.display,
                env.cons(s.space, env.list(.{ s.@":width", 0 })),
            });
        }
    }

    return 2;
}

fn getGlyphMetrics(
    self: *Self,
    env: emacs.Env,
    window: emacs.Value,
    span_start: usize,
    cell: *const SpanContent.CellInfo,
) !?GlyphMetricsCache.Metrics {
    const key = cell.metricsKey(self.span.text.items);
    if (self.font_info) |*fi| {
        if (fi.metrics_cache.get(key)) |metrics| return metrics;
    }

    const gstring = findGlyphString(env, window, span_start, cell) orelse {
        return null;
    };
    // gstring is:
    // [HEADER ID GLYPH ...]
    const header = env.vecGet(gstring, 0);
    const glyph = env.vecGet(gstring, 2);

    // header is:
    // [FONT-OBJECT CHAR ...]
    const font = env.vecGet(header, 0);
    const font_info = self.queryFont(env, font);

    // font_info is:
    // [ NAME FILENAME PIXEL-SIZE SIZE ASCENT DESCENT SPACE-WIDTH AVERAGE-WIDTH
    //   CAPABILITY ]
    // Keep ascent and descent separate: the line height is max(ascent) +
    // max(descent) over the row, so a glyph fits only when its ascent and
    // descent each fit the default font's — the sum is not enough.
    const pixel_size = env.cast(u16, env.vecGet(font_info, 2));
    const ascent = env.cast(u16, env.vecGet(font_info, 4));
    const descent = env.cast(u16, env.vecGet(font_info, 5));

    // Each element is a vector containing information of a glyph in this format:
    // [FROM-IDX TO-IDX C CODE WIDTH LBEARING RBEARING ASCENT DESCENT ADJUSTMENT]
    const width = env.cast(u16, env.vecGet(glyph, 4));

    const metrics = GlyphMetricsCache.Metrics{
        .width = width,
        .ascent = ascent,
        .descent = descent,
        .pixel_size = pixel_size,
    };
    if (self.font_info) |*fi| {
        try fi.metrics_cache.put(self.alloc, key, metrics);
    }

    return metrics;
}

fn findGlyphString(
    env: emacs.Env,
    window: emacs.Value,
    span_start: usize,
    cell: *const SpanContent.CellInfo,
) ?emacs.Value {
    const start_val = env.makeValue(span_start + cell.char_start);
    const end_val = env.makeValue(span_start + cell.char_end);
    const composition = env.f("find-composition", .{ start_val, end_val, env.nil(), env.t() });
    if (env.isNotNil(composition)) {
        const gstring = env.f("nth", .{ 2, composition });
        if (env.isNotNil(gstring)) return gstring;
    }

    const font = env.f("font-at", .{ start_val, window });
    // TODO: Maybe we should replace the cell with something else if there
    //       is no font. Today, it will just show the missing char glyph,
    //       which will push the line size bigger. This is rare, though.
    //       Most chars are covered by SOME font on the system.
    if (env.isNil(font)) return null;
    var gstring = env.f("composition-get-gstring", .{ start_val, end_val, font, env.nil() });
    gstring = env.f("font-shape-gstring", .{ gstring, env.nil() });
    return if (env.isNil(gstring)) null else gstring;
}

fn addRowToSpan(self: *Self, env: emacs.Env, row_pin: gt.Pin) !usize {
    return try self.span.addRow(
        env,
        self,
        row_pin,
        if (self.font_info) |f| f.coverage else std.math.maxInt(u32),
    );
}

fn flushSpan(self: *Self, env: emacs.Env) !void {
    if (self.span.text.items.len == 0) return;

    const span_start = env.cast(usize, env.f("point", .{}));
    _ = env.f("insert", .{env.makeUtf8String(self.span.text.items)});

    const span_end = span_start + self.span.char_len;
    self.repainted = if (self.repainted) |r| .{
        .min = @min(r.min, span_start),
        .max = @max(r.max, span_end),
    } else .{ .min = span_start, .max = span_end };

    for (self.span.runs.items) |*run| {
        const prop_start = span_start + run.start_char;
        const prop_end = span_start + run.end_char;
        if (prop_start >= prop_end) continue;
        if (run.key) |*key| try self.applyProps(env, prop_start, prop_end, self.span.node.?, key);
        if (run.image) |image| {
            _ = env.f("add-text-properties", .{
                prop_start,
                prop_end,
                env.list(.{ emacs.sym.display, image, emacs.sym.@"ghostel-kitty", env.t() }),
            });
        }
    }

    try self.adjustGlyphs(env, span_start);

    for (self.span.row_metadata.items) |metadata| {
        const pos = span_start + metadata.offset;
        if (metadata.flags.wrap) {
            _ = env.f("put-text-property", .{
                pos,
                pos + 1,
                emacs.sym.@"ghostel-wrap",
                env.t(),
            });
        }
        if (metadata.flags.prompt_continuation) {
            _ = env.f("put-text-property", .{
                pos,
                pos + 1,
                emacs.sym.@"ghostel-prompt-continuation",
                env.t(),
            });
        }
    }

    if (self.span.cursor_char_pos) |pos| {
        env.set(
            "ghostel--cursor-char-pos",
            @as(usize, @intCast(span_start)) + pos,
        );
    }
}

fn isSameRow(a: gt.Pin, b: gt.Pin) bool {
    return a.node == b.node and a.y == b.y;
}

fn isRowDirty(self: *Self, pin: gt.Pin) !bool {
    if (pin.isDirty() or try self.kitty.isRowDirty(self.term, pin)) return true;

    const cursor: ?gt.Pin = self.term.screens.active.cursor.page_pin.*;

    // Cursor movement requires rebuilding both the previous and current cursor rows.
    if (!std.meta.eql(cursor, self.rendered_cursor)) {
        if (cursor) |c| if (isSameRow(c, pin)) return true;
        if (self.rendered_cursor) |c| if (isSameRow(c, pin)) return true;
    }

    return false;
}

/// Whether point has reached the end of the embedded render region.
///
/// The end marker is re-read instead of cached: rendering rewrites rows
/// in place, and the marker is the only position that stays correct while
/// text before it grows or shrinks.
fn atRenderEnd(env: emacs.Env) bool {
    const region = regionPos(env) orelse return true;
    return env.cast(usize, env.f("point", .{})) >= region.end;
}

/// Renders rows from `start_pin` to end into the buffer at current point.
/// Consumes row dirty flags but not page dirty flags. The latter is the
/// responsibility of the caller.
fn render(
    self: *Self,
    env: emacs.Env,
    start_pin: gt.Pin,
) !void {
    try self.kitty.prepare(
        env,
        self.term,
        self.size.cell_w,
        self.size.cell_h,
        self.size.pixel_scale,
        if (self.font_info) |font| font.ascent else null,
    );

    var eob = false;
    var current_span: ?struct {
        start_val: emacs.Value,
        node: *const gt.PageList.List.Node,
        adjusted_line_start: usize,
    } = null;

    var it = start_pin.rowIterator(.right_down, null);
    while (it.next()) |row_pin| {
        const row = row_pin.rowAndCell().row;
        if (self.render_region != null) {
            // An embedded terminal stops at the region end, never at the
            // host buffer's end.
            eob = eob or atRenderEnd(env);
        } else {
            eob = eob or env.isNotNil(env.f("eobp", .{}));
        }

        const clean = !eob and !(try self.isRowDirty(row_pin));
        if (current_span) |*span| {
            // Style and hyperlink ids are page-local, so flush before
            // crossing a page boundary.
            if (clean or span.node != row_pin.node) {
                _ = env.f("delete-region", .{ span.start_val, env.f("point", .{}) });
                try self.flushSpan(env);
                current_span = null;
            }
        }

        const line_start_val = env.f("point", .{});
        if (!eob) _ = env.f("forward-line", .{1});
        const old_line_end_val = env.f("point", .{});

        if (!clean) {
            if (current_span == null) {
                current_span = .{
                    .start_val = line_start_val,
                    .node = row_pin.node,
                    .adjusted_line_start = env.cast(usize, line_start_val),
                };
                self.span.clear();
            }

            const new_line_len = try self.addRowToSpan(env, row_pin);
            const line_start = env.cast(usize, line_start_val);
            const old_line_len = env.cast(usize, old_line_end_val) - line_start;
            if (old_line_len > 0) {
                self.saved_markers.adjustRegion(
                    current_span.?.adjusted_line_start,
                    old_line_len,
                    new_line_len,
                );
                current_span.?.adjusted_line_start += new_line_len;
            }
        }

        row.dirty = false;
    }

    if (current_span) |*span| {
        _ = env.f("delete-region", .{ span.start_val, env.f("point", .{}) });
        try self.flushSpan(env);
    }
}

fn renderCursor(self: *Self, env: emacs.Env) !void {
    const screen = self.term.screens.active;
    _ = env.set("ghostel--cursor-pos", env.cons(screen.cursor.x, screen.cursor.y));
    self.rendered_cursor = screen.cursor.page_pin.*;

    if (self.term.modes.get(.cursor_visible)) {
        env.set(
            "ghostel--cursor-style",
            @backingInt(screen.cursor.cursor_style),
        );
    } else {
        env.set("ghostel--cursor-style", env.nil());
    }

    _ = env.set("ghostel--cursor-blinking", if (self.term.modes.get(.cursor_blinking))
        env.t()
    else
        env.nil());
}

fn commitResize(self: *Self, env: emacs.Env) !void {
    if (self.pending_resize) |rz| {
        const cols_changed = rz.cols != self.term.cols;
        // `bufferPosToPin` reads row numbers from the buffer;
        // an erased one (`rows_in_buffer` 0) maps every position to row 0.
        if (self.rows_in_buffer > 0) {
            self.saved_markers.pin(self.term.screens.active, env, self.row_map);
        }

        try self.applyPendingResize(env);

        const total_rows_changed = self.rows_in_buffer != self.term.screens.active.pages.total_rows;
        if (cols_changed or
            total_rows_changed or
            self.term.screens.active.no_scrollback)
        {
            try self.clear(env);
        }
    }
}

/// Commit `pending_resize` to the terminal and publish the new grid size.
/// Never touches the buffer; callers that need a full repaint call `clear`.
fn applyPendingResize(self: *Self, env: emacs.Env) !void {
    const rz = self.pending_resize orelse return;

    // `Terminal.resize` also clears synchronized output; keep the frame
    // held until the program closes the mode itself.
    const synchronized = self.term.modes.get(.synchronized_output);
    try self.term.resize(self.alloc, .{
        .cols = rz.cols,
        .rows = rz.rows,
        .cell_size_px = .{
            .width = try std.math.mul(u32, rz.cell_w, rz.pixel_scale),
            .height = try std.math.mul(u32, rz.cell_h, rz.pixel_scale),
        },
    });
    self.term.modes.set(.synchronized_output, synchronized);
    self.size = rz;
    self.pending_resize = null;

    env.set("ghostel--term-rows", self.term.rows);
    env.set("ghostel--term-cols", self.term.cols);
}

/// Position the Emacs point at the start of the active area: `self.term.rows`
/// lines back from the end of the render target (the region end for an
/// embedded terminal, `point-max` otherwise).
fn gotoActiveStart(self: *Self, env: emacs.Env) void {
    if (regionPos(env)) |region| {
        _ = env.f("goto-char", .{region.end});
        _ = env.f("forward-line", .{-@as(i64, @intCast(self.term.rows))});
        if (env.cast(usize, env.f("point", .{})) < region.start) {
            _ = env.f("goto-char", .{region.start});
        }
        return;
    }

    _ = env.f("goto-char", .{env.f("point-max", .{})});
    _ = env.f("forward-line", .{-@as(i64, @intCast(self.term.rows))});
}

fn clear(self: *Self, env: emacs.Env) !void {
    // An embedded terminal only owns its region; everything around it
    // belongs to the host buffer.  `render_region` was resolved at the start
    // of this redraw, so the inner lookup is only a defensive re-check: if
    // the markers vanished since then, skip the delete rather than fall
    // through to `erase-buffer`.
    if (self.render_region != null) {
        if (regionPos(env)) |region| {
            if (region.end > region.start) {
                _ = env.f("delete-region", .{ region.start, region.end });
            }
        }
    } else {
        _ = env.f("erase-buffer", .{});
    }
    self.rows_in_buffer = 0;

    const screen = self.term.screens.active;
    const active_pin = try screen.pages.trackPin(screen.pages.getTopLeft(.screen));

    self.untrackActivePinIfLive();
    self.active_pin = active_pin;
    self.rendered_screen = currentScreenId(self.term);
}

fn evictScrollback(self: *Self, env: emacs.Env) void {
    const screen = self.term.screens.active;
    if (screen.no_scrollback or self.rows_in_buffer <= self.term.rows) return;

    // Rows above `active_pin` are immutable.  Its screen row is therefore
    // the number of materialized scrollback rows that still exist natively;
    // rows between that prefix and the trailing rewrite region are stale.
    const pin_point = screen.pages.pointFromPin(.screen, self.active_pin.*) orelse return;
    const keep = @as(usize, pin_point.screen.y) + self.term.rows;
    if (self.rows_in_buffer <= keep) return;
    const evicted = self.rows_in_buffer - keep;

    const base: usize = if (self.render_region != null)
        (regionPos(env) orelse return).start
    else
        1;

    _ = env.f("goto-char", .{base});
    _ = env.f("forward-line", .{evicted});
    const end = env.cast(usize, env.f("point", .{}));
    if (end > base) {
        _ = env.f("delete-region", .{ base, end });
        self.saved_markers.adjustRegion(base, end - base, 0);
    }
    self.rows_in_buffer -= evicted;
}
