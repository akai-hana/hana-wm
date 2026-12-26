//! Bar visibility policy: show/hide decisions as pure functions over the model and fullscreen/prompt state.

const build_options = @import("build_options");
const model = @import("model");

pub fn barForcedHiddenByFullscreen(m: *const model.Model, ws: u8) bool {
    return if (build_options.has_fullscreen)
        model.coveringOccupantOn(m, model.WSId.fromIndex(ws), .anchored_or_visible) != null
    else
        false;
}

pub fn shouldBeVisible(is_globally_visible: bool, forced_hidden_by_fullscreen: bool) bool {
    return !forced_hidden_by_fullscreen and is_globally_visible;
}

pub const Reason = enum { user_and_workspace, user_hidden, fullscreen_claims_screen, drag_holds_bar };

const DesiredVisibility = struct { should_be_visible: bool, reason: Reason };

pub fn desiredVisibility(m: *const model.Model, ws: u8, is_globally_visible: bool) DesiredVisibility {
    // Skip the model walk when the user toggle already hides the bar:
    // `user_hidden` wins by definition, so a fullscreen reason would never
    // be consumed.
    const forced_hidden = is_globally_visible and barForcedHiddenByFullscreen(m, ws);
    return .{ .should_be_visible = shouldBeVisible(is_globally_visible, forced_hidden), .reason = if (!is_globally_visible)
        Reason.user_hidden
    else if (forced_hidden)
        Reason.fullscreen_claims_screen
    else
        Reason.user_and_workspace };
}

pub fn desiredVisibilityWithDrag(m: *const model.Model, ws: u8, is_globally_visible: bool, drag_holds_bar: bool) DesiredVisibility {
    const base = desiredVisibility(m, ws, is_globally_visible);
    if (drag_holds_bar and base.reason == .fullscreen_claims_screen)
        return .{ .should_be_visible = true, .reason = .drag_holds_bar };
    return base;
}

pub fn withinBar(x: i16, y: i16, width: u16, height: u16) bool {
    return x >= 0 and y >= 0 and @as(i32, x) < @as(i32, width) and @as(i32, y) < @as(i32, height);
}

pub fn keepPromptOverride(m: *const model.Model, ws: u8, is_globally_visible: bool) bool {
    return desiredVisibility(m, ws, is_globally_visible).should_be_visible;
}
