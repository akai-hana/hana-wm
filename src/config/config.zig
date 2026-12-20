//! Config load, parse, and validation entry points.

const std = @import("std");
const fallback = @import("fallback");
const diagnostics = @import("diagnostics");
const parser = @import("parser");
const composed = @import("composed");
const types = @import("types");
const layout_names = @import("layout_names");
const snapshot_mod = @import("snapshot");
const discover = @import("discover");
const log = std.log.scoped(.config);

// Re-exports keep `config` the single import surface.
pub const canonicalLayoutName = layout_names.canonicalLayoutName;
pub const isLayoutName = layout_names.isLayoutName;
pub const layout_name_grammar = layout_names.layout_name_grammar;
pub const DefaultSource = snapshot_mod.DefaultSource;
pub const deinitGoodSource = snapshot_mod.deinitGoodSource;
pub const reexecSnapshotPathZ = snapshot_mod.reexecSnapshotPathZ;
pub const refreshSnapshot = snapshot_mod.refreshSnapshot;
pub const readFileAlloc = discover.readFileAlloc;
pub const max_file_bytes = discover.max_file_bytes;
pub const max_config_files = discover.max_config_files;

/// Bound for lowering a section name in mis-case diagnostics.
const max_section_name_bytes = 64;

/// Winning user config location for the re-exec snapshot.
const SourceIdentity = struct { path: []const u8, is_dir: bool };

/// Loads `<dir_path>/config.toml` plus its includes only; siblings are inert.
fn loadConfigFromDir(allocator: std.mem.Allocator, dir_path: []const u8) !composed.Config {
    const entry_path = try std.fs.path.join(allocator, &.{ dir_path, discover.entry_file });
    defer allocator.free(entry_path);
    const cfg = parseAndBuild(
        allocator,
        parseDirEntryDoc,
        FileInput{ .path = entry_path, .base_dir = dir_path },
        .{ .path = dir_path, .is_dir = true },
    ) catch |err| switch (err) {
        // FileNotFound means the directory has no entry file; warn about siblings.
        error.FileNotFound => {
            discover.warnEntrylessDir(allocator, dir_path);
            return err;
        },
        else => return err,
    };
    log.info("Loaded config from dir: {s}", .{dir_path});
    return cfg;
}

/// Loads config in priority order: xdg dir, local dir, xdg file, local file,
/// then embedded fallback; `source` reports which won.
/// `allow_pinned_snapshot` admits re-exec's HANA_CONFIG_DIR frozen snapshot.
/// In-place reload MUST pass false so live edits still hot-reload.
pub fn loadConfigDefault(allocator: std.mem.Allocator, source: *DefaultSource, allow_pinned_snapshot: bool) !composed.Config {
    const paths = try discover.searchPaths(allocator);
    defer paths.deinit(allocator);

    // Re-exec pinned snapshot: fall through to normal search if unusable.
    if (allow_pinned_snapshot) {
        if (std.c.getenv("HANA_CONFIG_DIR")) |env_z| {
            const env = std.mem.span(env_z);
            if (loadConfigFromDir(allocator, env)) |cfg| {
                source.* = .user;
                return cfg;
            } else |err| {
                const unusable = err == error.FileNotFound or err == error.NotDir or
                    discover.isFatalLoadError(err);
                if (!unusable) return err;
                log.warn("Re-exec config snapshot {s} unusable ({s}); falling back to the user's config", .{ env, @errorName(err) });
            }
        }
    }

    // Directories first (entry + includes), then single files.
    inline for (discover.search_order) |loc| {
        const path = switch (loc) {
            .xdg_dir => paths.xdg_dir,
            .local_dir => paths.local_dir,
            .xdg_file => paths.xdg_file,
            .local_file => paths.local_file,
        };
        const loader: discover.LoadFn = switch (loc) {
            .xdg_dir, .local_dir => loadConfigFromDir,
            .xdg_file, .local_file => loadConfigSource,
        };
        const err_msg = switch (loc) {
            .xdg_dir, .local_dir => "Config load error from {s}: {}",
            .xdg_file, .local_file => "hana: config file '{s}' found but failed to load: {}; falling back",
        };
        if (try discover.tryLoadOrWarn(loader, allocator, path, err_msg)) |cfg| {
            source.* = .user;
            return cfg;
        }
    }

    log.info("No config found, using fallback with auto-detection", .{});
    source.* = .fallback;
    return try loadFallbackConfig(allocator);
}

/// Loads the config at `path` (single-file entry point).
pub fn loadConfig(allocator: std.mem.Allocator, path: []const u8) !composed.Config {
    return loadConfigImpl(allocator, path, false);
}

/// Single-file loader that also records the winning source for re-exec.
fn loadConfigSource(allocator: std.mem.Allocator, path: []const u8) !composed.Config {
    return loadConfigImpl(allocator, path, true);
}

fn loadConfigImpl(allocator: std.mem.Allocator, path: []const u8, record: bool) !composed.Config {
    const cfg = parseAndBuild(
        allocator,
        parseFileDoc,
        FileInput{ .path = path, .base_dir = std.fs.path.dirname(path) orelse "." },
        if (record) SourceIdentity{ .path = path, .is_dir = false } else null,
    ) catch |err| switch (err) {
        error.ConfigEmpty => {
            log.info("Empty config file: {s}, using fallback", .{path});
            const fallback_cfg = try loadFallbackConfig(allocator);
            if (record) snapshot_mod.rememberGoodSource(allocator, path, false, &.{});
            return fallback_cfg;
        },
        else => return err,
    };
    log.info("Loaded: {s}", .{path});
    return cfg;
}

/// Single config file path and include base directory.
const FileInput = struct { path: []const u8, base_dir: []const u8 };

/// Parses one config file and its includes into an arena document, recording
/// consumed files in `read`. Raw file errors propagate so callers can distinguish
/// missing files from parse errors.
fn parseFileDoc(a: std.mem.Allocator, read: *discover.ReadSet, in: FileInput) !parser.Document {
    var merged = parser.Document.init(a);
    var parsed = try discover.parseTomlFile(a, in.path) orelse return error.ConfigEmpty;
    try discover.mergeAndRecord(a, &merged, read, &parsed.doc, parsed.bytes, in.path, "Merged: {s}");
    try discover.mergeIncludes(a, &merged, &parsed.doc, read, in.base_dir);
    return merged;
}

/// Directory entry parse: like `parseFileDoc`, warns about unincluded siblings.
/// An empty entry file loads defaults rather than continuing the search.
fn parseDirEntryDoc(a: std.mem.Allocator, read: *discover.ReadSet, in: FileInput) !parser.Document {
    const doc = parseFileDoc(a, read, in) catch |err| switch (err) {
        error.ConfigEmpty => parser.Document.init(a),
        else => return err,
    };
    discover.warnInertSiblings(a, in.base_dir, read);
    return doc;
}

/// Embedded fallback TOML input.
const FallbackInput = struct { toml: []const u8 };

/// Parses embedded fallback TOML (contributes no snapshot files).
fn parseFallbackDoc(a: std.mem.Allocator, read: *discover.ReadSet, in: FallbackInput) !parser.Document {
    _ = read;
    var doc = try parser.parse(a, in.toml, types.embedded_fallback_label);
    doc.suppress_lint = true;
    return doc;
}

/// Shared load tail: parse documents in a load-scoped arena, build owned
/// config on the backing allocator, record consumed files before arena death.
fn parseAndBuild(
    allocator: std.mem.Allocator,
    comptime parse: anytype,
    in: anytype,
    record: ?SourceIdentity,
) !composed.Config {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var read: discover.ReadSet = .{};
    var doc = try parse(a, &read, in);
    const cfg = try buildConfigFromDoc(allocator, &doc);
    if (record) |src| snapshot_mod.rememberGoodSource(allocator, src.path, src.is_dir, read.paths.items);
    return cfg;
}

fn loadFallbackConfig(allocator: std.mem.Allocator) !composed.Config {
    // Missing embedded fallback degrades to code defaults instead of boot failure.
    const embedded = fallback.getFallbackToml();
    if (embedded == null) log.warn("Embedded fallback config missing; using the code defaults instead", .{});
    // Same parse path as user configs (auto_terminal stays in parseAction).
    const cfg = try parseAndBuild(
        allocator,
        parseFallbackDoc,
        FallbackInput{ .toml = embedded orelse "" },
        null,
    );
    if (embedded != null) log.info("Loaded fallback configuration with auto-detection", .{});
    return cfg;
}

fn buildConfigFromDoc(allocator: std.mem.Allocator, doc: *parser.Document) !composed.Config {
    // Broken TOML fails the load so reload keeps live config.
    if (doc.had_errors) return error.ConfigParseFailed;
    // Install duplicate-accumulate exemptions before the first document `get`.
    doc.installAccumulateExempt(composed.accumulate_exempt_list);
    // `validate` may fail with InvalidConfig; the lint tail is read-only.
    const cfg = try composed.parse(allocator, doc);
    lintDocument(doc);
    return cfg;
}

/// Read-only document diagnostics: mis-cased sections, inert section families,
/// and keys no parser claimed (usually typos).
fn lintDocument(doc: *parser.Document) void {
    if (doc.suppress_lint) return;
    warnMisCasedSections(doc);
    warnInertSectionFamilies(doc);
    doc.root.warnUnconsumed("<root>");
    var iter = doc.sections.iterator();
    while (iter.next()) |entry|
        entry.value_ptr.warnUnconsumed(entry.key_ptr.*);
}

/// Known exact-case section names from present fragments and core config.
const known_sections = blk: {
    @setEvalBranchQuota(20_000);
    var entries: [composed.known_section_names.len]struct { []const u8, void } = undefined;
    for (composed.known_section_names, 0..) |name, i| entries[i] = .{ name, {} };
    break :blk std.StaticStringMap(void).initComptime(entries);
};

comptime {
    // Section names must be pairwise distinct (map keys collapse duplicates).
    @setEvalBranchQuota(20_000);
    for (composed.known_section_names, 0..) |ea, i| {
        for (composed.known_section_names, 0..) |eb, j| {
            if (i != j and std.mem.eql(u8, ea, eb)) @compileError(
                "known_sections: section name '" ++ ea ++ "' is listed twice " ++
                    "(two section_* constants or two fragments collapsed to the same spelling)",
            );
        }
    }
}

/// Section families whose parent section must exist for knobs to apply.
const known_section_prefixes = composed.known_section_prefix_names;

fn warnMisCasedSections(doc: *parser.Document) void {
    var iter = doc.sections.iterator();
    while (iter.next()) |entry| {
        const name = entry.key_ptr.*;
        if (known_sections.has(name)) continue;
        var buf: [max_section_name_bytes]u8 = undefined;
        const lowered = types.lowerSlice(buf.len, &buf, name) orelse continue;
        if (!std.mem.eql(u8, lowered, name) and known_sections.has(lowered)) {
            log.warn("Section [{s}] is mis-cased; hana recognizes [{s}], ignoring the section", .{ name, lowered });
            continue;
        }
        for (known_section_prefixes) |pfx| {
            if (name.len > pfx.len and std.ascii.startsWithIgnoreCase(name, pfx) and
                !std.mem.startsWith(u8, name, pfx))
            {
                log.warn("Section [{s}] is mis-cased; hana recognizes the [{s}...] family (all lowercase), ignoring", .{ name, pfx });
                break;
            }
        }
    }
}

/// Warns once per orphaned section family (present without its parent).
fn warnInertSectionFamilies(doc: *parser.Document) void {
    for (composed.inert_family_list) |fam| {
        if (doc.getSection(fam.parent) != null) continue;
        var iter = doc.sections.iterator();
        while (iter.next()) |entry| {
            const name = entry.key_ptr.*;
            const child = (fam.child_prefix.len > 0 and std.mem.startsWith(u8, name, fam.child_prefix)) or
                (fam.child_exact.len > 0 and std.mem.eql(u8, name, fam.child_exact));
            if (!child) continue;
            // Exact child names itself; prefix family shows as `prefix*`.
            var display_buf: [max_section_name_bytes]u8 = undefined;
            const display = if (fam.child_exact.len > 0) fam.child_exact else std.fmt.bufPrint(
                &display_buf,
                "{s}*",
                .{fam.child_prefix},
            ) catch fam.child_prefix;
            log.warn("[{s}] present but [{s}] is missing; their knobs are inert", .{ display, fam.parent });
            break;
        }
    }
}

/// Runs the real load path with diagnostics captured into `diag`, then discards
/// the config. Backs `hana --check-config` (no X server needed).
pub fn checkConfig(allocator: std.mem.Allocator, diag: *diagnostics.Diagnostics) !void {
    const saved = diagnostics.diagnostics;
    diagnostics.diagnostics = diag;
    defer diagnostics.diagnostics = saved;
    // Read-only: a check must not write the re-exec snapshot.
    var cfg = try loadFor(allocator, false);
    cfg.deinit(allocator);
}

pub fn load(allocator: std.mem.Allocator) !composed.Config {
    return loadFor(allocator, true);
}

/// `load` with snapshot writing explicit (`false` for read-only callers).
fn loadFor(allocator: std.mem.Allocator, snapshot: bool) !composed.Config {
    var source: DefaultSource = .fallback;
    // Unusable user config at boot degrades to embedded fallback.
    const cfg = loadConfigDefault(allocator, &source, true) catch |err| switch (err) {
        // Reload propagates these instead (keeps live config).
        error.ConfigParseFailed, error.TooManyConfigFiles, error.TooManyConfigBytes, error.InvalidConfig => blk2: {
            // `log.err` survives release builds (entire config replaced).
            log.err("Unusable config at startup ({s}); using the embedded fallback", .{@errorName(err)});
            break :blk2 try loadFallbackConfig(allocator);
        },
        else => return err,
    };
    // Snapshot only a successful load (never overwrite good with fallback).
    if (snapshot) refreshSnapshot(allocator);
    return cfg;
}

/// Reload change detection for the key-pair layout (skip unchanged regrab).
/// Bar and tiling rebuild unconditionally because they borrow swapped config.
pub const ConfigChanges = struct {
    keys: bool = false,
};

/// Compares binding pairs only (actions excluded; changing an action needs no regrab).
fn keysChanged(old: *const composed.Config, new: *const composed.Config) bool {
    if (old.core.keybindings.items.len != new.core.keybindings.items.len) return true;
    for (old.core.keybindings.items, new.core.keybindings.items) |a, b| {
        if (a.modifiers != b.modifiers or a.keysym != b.keysym) return true;
    }
    if (old.core.mouse_bindings.items.len != new.core.mouse_bindings.items.len) return true;
    for (old.core.mouse_bindings.items, new.core.mouse_bindings.items) |a, b| {
        if (a.modifiers != b.modifiers or a.button != b.button) return true;
    }
    return false;
}

/// Gate key regrab on `.keys`; everything else rebuilds unconditionally.
pub fn detectChanges(old: *const composed.Config, new: *const composed.Config) ConfigChanges {
    return .{ .keys = keysChanged(old, new) };
}
