//! Action vocabulary and tiling-focus-scaffold gate.

const std = @import("std");
const model = @import("model");

pub const Dir = enum { forward, reverse };
pub const SwapMode = enum { normal, focus_swap };
pub const RestoreOrder = model.RestoreOrder;

pub const Action = union(enum) {
    exec: []const u8,
    close_window,
    reload_config,
    reload_hana,
    cycle_layout: Dir,
    toggle_bar_visibility,
    toggle_bar_position,
    set_master_width: Dir,
    set_master_count: Dir,
    grow_stack: Dir,
    toggle_floating_window,
    toggle_fullscreen,
    swap_master: SwapMode,
    switch_workspace: u8,
    move_to_workspace: u8,
    toggle_tag: u8,
    sequence: []Action,
    parallel: []Action,
    dump_state,
    minimize_window,
    unminimize: RestoreOrder,
    unminimize_all,
    cycle_variants: Dir,
    toggle_prompt,
    all_workspaces,
    pin_window,
    cycle_focus: Dir,
    move_window_next,
    move_window_prev,
    scroll_view: Dir,

    pub fn deinit(self: *Action, allocator: std.mem.Allocator) void {
        switch (self.*) {
            .exec => |cmd| allocator.free(cmd),
            .sequence, .parallel => |acts| {
                for (acts) |*a| a.deinit(allocator);
                allocator.free(acts);
            },
            // No else: new owned variants must be freed explicitly here.
            .all_workspaces,
            .close_window,
            .dump_state,
            .grow_stack,
            .minimize_window,
            .move_to_workspace,
            .move_window_next,
            .move_window_prev,
            .pin_window,
            .reload_config,
            .reload_hana,
            .swap_master,
            .switch_workspace,
            .toggle_bar_position,
            .toggle_bar_visibility,
            .toggle_floating_window,
            .toggle_fullscreen,
            .toggle_prompt,
            .toggle_tag,
            .unminimize,
            .unminimize_all,
            => {},
            .set_master_width, .set_master_count, .cycle_focus, .cycle_layout, .cycle_variants, .scroll_view => {},
        }
    }
};

pub fn needsTilingFocusScaffold(comptime tag: std.meta.Tag(Action)) bool {
    return switch (tag) {
        .toggle_floating_window, .cycle_layout, .cycle_variants => true,
        .set_master_width,
        .set_master_count,
        .grow_stack,
        .swap_master,
        .move_window_next,
        .move_window_prev,
        .scroll_view,
        .toggle_fullscreen,
        .close_window,
        .reload_config,
        .reload_hana,
        .exec,
        .sequence,
        .parallel,
        .dump_state,
        .cycle_focus,
        .switch_workspace,
        .move_to_workspace,
        .toggle_tag,
        .all_workspaces,
        .pin_window,
        .toggle_bar_visibility,
        .toggle_bar_position,
        .toggle_prompt,
        .minimize_window,
        .unminimize,
        .unminimize_all,
        => false,
    };
}
