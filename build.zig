//! hana build configuration: one source walk, generated registries/facade,
//! and universal production import wiring with pure-layer exclusions.
const std = @import("std");
const source_root = "src";
const entry_point_path = source_root ++ "/main.zig";
const fallback_toml_path = "config/fallback.toml";
const max_source_bytes = 4 * 1024 * 1024;
const max_fallback_bytes = 1024 * 1024;
const non_system_dirs = [_][]const u8{ "core", "test", "config" };
const reserved_module_names = [_][]const u8{ "build_options", "fallback_toml", "surfaces", "composed" };
fn lessStrings(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.lessThan(u8, a, b);
}
/// Resolve the build optimization mode. `-Doptimize` is authoritative; the
/// legacy `-Drelease=true` compatibility option maps to `.fast` when
/// `-Doptimize` is absent, and otherwise the runner's release mode is followed
/// with `.fast` as the default shipped profile.
fn resolveOptimize(b: *std.Build) std.builtin.OptimizeMode {
    if (b.option(std.builtin.OptimizeMode, "optimize", "Prioritize performance, safety, or binary size (default: ReleaseFast)")) |mode| return mode;
    if (b.option(bool, "release", "Optimize for end users (same as --release=fast)") orelse false) return .fast;
    return switch (b.graph.release_mode) {
        .off, .any, .fast => .fast,
        .safe => .safe,
        .small => .small,
    };
}
const Area = enum { pure, other, tests };
const Import = struct { name: []const u8, module: *std.Build.Module };
const CModules = struct { libc: *std.Build.Module, xcb: *std.Build.Module, xkb: *std.Build.Module };
const UsrDirs = struct { lib: bool, include: bool };
const SourceFile = struct {
    rel: []const u8,
    name: []const u8,
    mod: *std.Build.Module,
    area: Area,
    system: ?[]const u8,
    pub_module: bool = false,
    pub_segments: bool = false,
    pub_sub: bool = false,
    pub_binding: bool = false,
    gate: ?[]const u8 = null,
    x_gated: bool = false,
};

/// Records generated Zig sources under `.zig-cache/generated/` when
/// `-Ddump-generated` is passed, so build failures in generated code can be
/// inspected without reading the in-memory templates.
const GeneratedDump = struct {
    enabled: bool = false,
    dir_ready: bool = false,
    manifest: std.ArrayList(u8) = .empty,

    fn record(self: *GeneratedDump, b: *std.Build, filename: []const u8, module_name: []const u8, generator: []const u8, source: []const u8) void {
        if (!self.enabled) return;
        const io = b.graph.io;
        const root = b.root.root_dir.handle;
        if (!self.dir_ready) {
            root.createDirPath(io, ".zig-cache/generated") catch |err| {
                std.debug.print("build: -Ddump-generated could not create .zig-cache/generated: {}\n", .{err});
                self.enabled = false;
                return;
            };
            self.dir_ready = true;
        }
        const rel = std.fmt.allocPrint(b.allocator, ".zig-cache/generated/{s}", .{filename}) catch return;
        root.writeFile(io, .{ .sub_path = rel, .data = source }) catch |err| {
            std.debug.print("build: -Ddump-generated could not write {s}: {}\n", .{ rel, err });
            return;
        };
        self.manifest.appendSlice(b.allocator, std.fmt.allocPrint(b.allocator, "{s}\t{s}\t{s}\n", .{ module_name, rel, generator }) catch return) catch {};
    }

    fn finish(self: *GeneratedDump, b: *std.Build) void {
        if (!self.enabled or !self.dir_ready) return;
        const path = ".zig-cache/generated/manifest.txt";
        b.root.root_dir.handle.writeFile(b.graph.io, .{ .sub_path = path, .data = self.manifest.items }) catch |err| {
            std.debug.print("build: -Ddump-generated could not write {s}: {}\n", .{ path, err });
            return;
        };
        std.debug.print("build: generated modules written to .zig-cache/generated/ (manifest: {s})\n", .{path});
    }
};
var generated_dump: GeneratedDump = .{};
const Package = struct { owner: []const u8, core: []const u8, subs: std.ArrayList([]const u8) = .empty, has_segments: bool = false };
const Discovery = struct {
    files: []const SourceFile,
    by_name: std.StringHashMap(usize),
    owners: std.StringHashMap(std.ArrayList([]const u8)),
    packages: []const Package,
    fn has(self: *const Discovery, name: []const u8) bool {
        return self.by_name.contains(name);
    }
    fn mod(self: *const Discovery, name: []const u8) !*std.Build.Module {
        const idx = self.by_name.get(name) orelse {
            std.debug.print("build: required module '{s}' was not discovered\n", .{name});
            return error.MissingModule;
        };
        return self.files[idx].mod;
    }
};
const ConfigFragment = struct { owner: []const u8, stem: []const u8, local: []const u8 };
const known_features = [_][]const u8{
    "tiling",         "floating",   "minimize",  "fullscreen",   "workspaces", "borders",
    "bar",            "vim",        "seg_clock", "seg_carousel", "seg_prompt", "seg_systatus",
    "seg_brightness", "seg_slider", "seg_title", "level",        "volume",     "layout_scroll",
};
fn hasNamed(d: *const Discovery, prefix: []const u8, stem: []const u8) bool {
    var buf: [96]u8 = undefined;
    const name = std.fmt.bufPrint(&buf, "{s}.{s}", .{ prefix, stem }) catch return false;
    return d.has(name);
}
fn featureOn(d: *const Discovery, name: []const u8) bool {
    if (std.mem.eql(u8, name, "tiling")) return d.has("tiling");
    if (std.mem.eql(u8, name, "bar")) return d.has("bar");
    if (std.mem.eql(u8, name, "layout_scroll")) return d.has("tiling.scroll");
    if (std.mem.startsWith(u8, name, "seg_")) return hasNamed(d, "bar", name["seg_".len..]);
    if (std.mem.eql(u8, name, "vim") or std.mem.eql(u8, name, "level") or std.mem.eql(u8, name, "volume"))
        return hasNamed(d, "bar", name);
    return hasNamed(d, "window", name);
}
fn featureGate(d: *const Discovery, name: []const u8) ?bool {
    for (known_features) |known| if (std.mem.eql(u8, known, name)) return featureOn(d, name);
    return null;
}
pub fn build(b: *std.Build) !void {
    const target = b.standardTargetOptions(.{ .default_target = .{ .cpu_model = .native } });
    const optimize = resolveOptimize(b);
    if (target.result.os.tag != .linux) {
        std.debug.print("Fatal: hana only supports Linux (xcb, xkbcommon-x11, pango/cairo).\n", .{});
        return error.UnsupportedTarget;
    }
    const profile_key = b.option(bool, "profile-key", "Instrument key dispatch latency") orelse false;
    const strict_grabs = b.option(bool, "strict-grabs", "Keep grab-depth invariant checks in every build profile") orelse true;
    const config_warn = b.option(bool, "config-warn", "Retain warn diagnostics for config scopes in release builds") orelse false;
    const bench_enabled = b.option(bool, "bench", "Run benchmark tests with full iteration counts") orelse false;
    const cursor_enabled = b.option(bool, "cursor", "Theme the root cursor via xcb-util-cursor") orelse true;
    const dump_generated = b.option(bool, "dump-generated", "Write generated modules to .zig-cache/generated/ for inspection") orelse false;
    generated_dump = .{ .enabled = dump_generated };
    const test_filter = b.option([]const u8, "test-filter", "Run only this *_test file (e.g. model_test)");
    const discovery = try discover(b, target, optimize);
    if (!featureOn(&discovery, "tiling") and !featureOn(&discovery, "floating")) @panic("hana requires at least one windowing paradigm: src/tiling/ or src/window/modules/floating.zig");
    const build_opts = b.addOptions();
    build_opts.addOption(bool, "profile_key", profile_key);
    build_opts.addOption(bool, "strict_grabs", strict_grabs);
    build_opts.addOption(bool, "config_warn", config_warn);
    build_opts.addOption(bool, "bench", bench_enabled);
    build_opts.addOption(bool, "has_cursor", cursor_enabled);
    build_opts.addOption(bool, "has_tiling", featureOn(&discovery, "tiling"));
    build_opts.addOption(bool, "has_floating", featureOn(&discovery, "floating"));
    build_opts.addOption(bool, "has_minimize", featureOn(&discovery, "minimize"));
    build_opts.addOption(bool, "has_fullscreen", featureOn(&discovery, "fullscreen"));
    build_opts.addOption(bool, "has_workspaces", featureOn(&discovery, "workspaces"));
    build_opts.addOption(bool, "has_bar", featureOn(&discovery, "bar"));
    build_opts.addOption(bool, "has_layout_scroll", featureOn(&discovery, "layout_scroll"));
    const has_usr: UsrDirs = .{ .lib = pathExists(b.root.root_dir.handle, b.graph.io, "/usr/lib"), .include = pathExists(b.root.root_dir.handle, b.graph.io, "/usr/include") };
    const c_modules = buildCModules(b, target, optimize, has_usr);
    const fallback_mod = buildFallbackTomlModule(b, readFallbackToml(b), target, optimize);
    finalizeModule(fallback_mod, optimize, has_usr);
    const build_opts_mod = build_opts.createModule();
    finalizeModule(build_opts_mod, optimize, has_usr);
    var generated = std.StringHashMap(*std.Build.Module).init(b.allocator);
    try addGenerated(&discovery, &generated, "build_options", build_opts_mod);
    try addGenerated(&discovery, &generated, "fallback_toml", fallback_mod);
    try addGenerated(&discovery, &generated, "surfaces", try buildSurfacesModule(b, &discovery, build_opts_mod, target, optimize));
    try addGenerated(&discovery, &generated, "layout_provider", try buildLayoutProviderModule(b, &discovery, build_opts_mod, target, optimize));
    try generateOwnerRegistries(b, &discovery, target, optimize, &generated);
    try generateSubsRegistries(b, &discovery, target, optimize, &generated);
    try addGenerated(&discovery, &generated, "composed", try buildComposedModule(b, &discovery, target, optimize));
    generated_dump.finish(b);
    var gen_it = generated.valueIterator();
    while (gen_it.next()) |m| finalizeModule(m.*, optimize, has_usr);
    for (discovery.files) |*f| finalizeModuleLinked(f.mod, optimize, has_usr);
    const root_mod = b.createModule(.{ .root_source_file = b.path(entry_point_path), .target = target, .optimize = optimize, .link_libc = true });
    finalizeModule(root_mod, optimize, has_usr);
    try SystemLibraries.loadLinks(b);
    SystemLibraries.link(root_mod, featureOn(&discovery, "bar"), cursor_enabled);
    var gen_names: std.ArrayList([]const u8) = .empty;
    var git = generated.keyIterator();
    while (git.next()) |k| try gen_names.append(b.allocator, k.*);
    std.mem.sort([]const u8, gen_names.items, {}, lessStrings);
    for (discovery.files) |f| if (f.area != .tests) root_mod.addImport(f.name, f.mod);
    for (gen_names.items) |name| root_mod.addImport(name, generated.get(name).?);
    root_mod.addImport("c_libc", c_modules.libc);
    root_mod.addImport("c_xcb", c_modules.xcb);
    root_mod.addImport("c_xkb", c_modules.xkb);
    try wireSourceModules(b, &discovery, &generated, gen_names.items, c_modules);
    const unit_test_step = try wireUnitTests(b, &discovery, cursor_enabled, test_filter);
    const exe = b.addExecutable(.{ .name = "hana", .root_module = root_mod });
    b.installArtifact(exe);
    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    b.step("run", "Run hana").dependOn(&run_cmd.step);
    const bench_step = b.step("bench", "Run latency/benchmark tests (requires -Dbench=true)");
    if (bench_enabled) {
        bench_step.dependOn(unit_test_step);
    } else {
        bench_step.dependOn(&b.addFail("zig build bench requires -Dbench=true").step);
    }
    const check_exe = b.addExecutable(.{ .name = "hana-check", .root_module = root_mod });
    const check_step = b.step("check", "Type-check + wire-layer guards");
    check_step.dependOn(&check_exe.step);
    check_step.dependOn(&b.addSystemCommand(&.{"./dev/scripts/check-layers.sh"}).step);
    const check_modularity = b.step("check-modularity", "Build each feature-deletion scenario");
    check_modularity.dependOn(&b.addSystemCommand(&.{"./dev/scripts/check-modularity.sh"}).step);
}
fn discover(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) !Discovery {
    var paths: std.ArrayList([]const u8) = .empty;
    var module_dirs = std.StringHashMap(void).init(b.allocator);
    try walkSource(b, source_root, &paths, &module_dirs);
    std.mem.sort([]const u8, paths.items, {}, lessStrings);
    var files: std.ArrayList(SourceFile) = .empty;
    var by_name = std.StringHashMap(usize).init(b.allocator);
    for (paths.items) |rel| {
        const name = try moduleNameFor(b, rel);
        for (reserved_module_names) |reserved| {
            if (std.mem.eql(u8, name, reserved)) {
                std.debug.print("Error: module name '{s}' ({s}) is reserved.\n", .{ name, rel });
                return error.ReservedModuleName;
            }
        }
        if (by_name.contains(name)) {
            const other = files.items[by_name.get(name).?].rel;
            std.debug.print("Error: module name collision '{s}'\n  first:  {s}\n  second: {s}\n", .{ name, other, rel });
            return error.ModuleNameCollision;
        }
        const src = try b.root.root_dir.handle.readFileAlloc(b.graph.io, rel, b.allocator, .limited(max_source_bytes));
        var info = SourceFile{
            .rel = rel,
            .name = name,
            .mod = b.createModule(.{ .root_source_file = b.path(rel), .target = target, .optimize = optimize }),
            .area = areaOf(rel),
            .system = systemOf(rel),
        };
        var lines = std.mem.splitScalar(u8, src, '\n');
        var in_block_comment = false;
        while (lines.next()) |raw| {
            var line = std.mem.trim(u8, raw, " \t\r");
            if (std.mem.startsWith(u8, line, "// build-gate:")) {
                if (info.gate == null) info.gate = std.mem.trim(u8, line["// build-gate:".len..], " \t");
                continue;
            }
            if (std.mem.startsWith(u8, line, "// x-gated:")) {
                const value = std.mem.trim(u8, line["// x-gated:".len..], " \t");
                if (std.mem.eql(u8, value, "true")) {
                    info.x_gated = true;
                } else if (!std.mem.eql(u8, value, "false")) {
                    std.debug.print("Error: {s} has malformed x-gated directive '{s}' (expected true or false).\n", .{ rel, value });
                    return error.InvalidXGatedDirective;
                }
                continue;
            }
            if (in_block_comment) {
                const close = std.mem.indexOf(u8, line, "*/") orelse continue;
                line = std.mem.trim(u8, line[close + 2 ..], " \t\r");
                in_block_comment = false;
                if (line.len == 0) continue;
            }
            if (std.mem.startsWith(u8, line, "/*")) {
                if (std.mem.indexOf(u8, line[2..], "*/")) |close| {
                    line = std.mem.trim(u8, line[2 + close + 2 ..], " \t\r");
                    if (line.len == 0) continue;
                } else {
                    in_block_comment = true;
                    continue;
                }
            }
            if (std.mem.startsWith(u8, line, "//")) continue;
            if (declares(line, "module")) info.pub_module = true;
            if (declares(line, "segments")) info.pub_segments = true;
            if (declares(line, "sub")) info.pub_sub = true;
            if (declares(line, "Binding")) info.pub_binding = true;
        }
        try by_name.put(name, files.items.len);
        try files.append(b.allocator, info);
    }
    var owners = std.StringHashMap(std.ArrayList([]const u8)).init(b.allocator);
    var mit = module_dirs.keyIterator();
    while (mit.next()) |k| try owners.put(k.*, .empty);
    for (files.items) |f| {
        if (!f.pub_module) continue;
        if (modulesPath(f.rel)) |mp| {
            if (owners.getPtr(mp.owner)) |list| try list.append(b.allocator, f.name);
        }
    }
    var oit = owners.valueIterator();
    while (oit.next()) |list| std.mem.sort([]const u8, list.items, {}, lessStrings);
    const PkgAgg = struct { owner: []const u8, core: ?usize = null, siblings: std.ArrayList([]const u8) = .empty };
    var pkg_map = std.StringHashMap(PkgAgg).init(b.allocator);
    for (files.items, 0..) |f, idx| {
        const mp = modulesPath(f.rel) orelse continue;
        const pkg = mp.pkg orelse continue;
        const key = try std.fmt.allocPrint(b.allocator, "{s}.{s}", .{ mp.owner, pkg });
        const gop = try pkg_map.getOrPut(key);
        if (!gop.found_existing) gop.value_ptr.* = .{ .owner = mp.owner };
        if (std.mem.eql(u8, mp.stem, pkg)) {
            gop.value_ptr.core = idx;
        } else {
            try gop.value_ptr.siblings.append(b.allocator, f.name);
        }
    }
    var packages: std.ArrayList(Package) = .empty;
    var pit = pkg_map.iterator();
    while (pit.next()) |entry| {
        const package_name = entry.key_ptr.*;
        const agg = entry.value_ptr;
        var has_sub_siblings = false;
        for (agg.siblings.items) |sib_name| {
            const si = by_name.get(sib_name) orelse continue;
            if (files.items[si].pub_sub) has_sub_siblings = true;
        }
        const ci = agg.core orelse {
            // Deletion builds may remove only a package core while leaving
            // addon files behind; those addons are inert without the core.
            if (has_sub_siblings) std.debug.print("build: warning: package '{s}' has `pub const sub` files but no core module; ignoring orphaned add-ons\n", .{package_name});
            continue;
        };
        const core = files.items[ci];
        if (!core.pub_binding) {
            if (has_sub_siblings) {
                std.debug.print("Error: package core '{s}' has sub modules but does not declare `pub const Binding`.\n", .{core.rel});
                return error.MissingPackageBinding;
            }
            continue;
        }
        var pkg = Package{ .owner = agg.owner, .core = core.name, .has_segments = core.pub_segments };
        for (agg.siblings.items) |sib_name| {
            const si = by_name.get(sib_name) orelse continue;
            if (files.items[si].pub_sub) try pkg.subs.append(b.allocator, sib_name);
        }
        std.mem.sort([]const u8, pkg.subs.items, {}, lessStrings);
        try packages.append(b.allocator, pkg);
    }
    std.mem.sort(Package, packages.items, {}, struct {
        fn less(_: void, a: Package, b_: Package) bool {
            return std.mem.lessThan(u8, a.core, b_.core);
        }
    }.less);
    return .{
        .files = try files.toOwnedSlice(b.allocator),
        .by_name = by_name,
        .owners = owners,
        .packages = try packages.toOwnedSlice(b.allocator),
    };
}
fn walkSource(b: *std.Build, dir_path: []const u8, paths: *std.ArrayList([]const u8), module_dirs: *std.StringHashMap(void)) !void {
    var dir = try b.root.root_dir.handle.openDir(b.graph.io, dir_path, .{ .iterate = true });
    defer dir.close(b.graph.io);
    var iter = dir.iterate();
    while (try iter.next(b.graph.io)) |entry| {
        switch (entry.kind) {
            .directory => {
                if (std.mem.startsWith(u8, entry.name, ".")) continue;
                const sub = try std.fs.path.join(b.allocator, &.{ dir_path, entry.name });
                if (std.mem.eql(u8, entry.name, "modules")) {
                    const owner = std.fs.path.basename(dir_path);
                    const parent = std.fs.path.dirname(dir_path) orelse "";
                    if (owner.len != 0 and std.mem.eql(u8, parent, source_root)) try module_dirs.put(owner, {});
                }
                try walkSource(b, sub, paths, module_dirs);
            },
            .file => {
                if (!std.mem.endsWith(u8, entry.name, ".zig")) continue;
                const rel = try std.fs.path.join(b.allocator, &.{ dir_path, entry.name });
                if (!std.mem.eql(u8, rel, entry_point_path)) try paths.append(b.allocator, rel);
            },
            else => {},
        }
    }
}
/// Discovery convention: a hilariously small source scanner recognizes
/// top-level declarations of the form
/// `pub const module|segments|sub|Binding` followed by whitespace, `:`, or `=`
/// on a trimmed, comment-free line. These opt a file into the generated
/// owner/packages registries; helper files without such a declaration stay
/// ordinary modules. Comment lines (`//`) and block comments (`/* ... */`) are
/// ignored, and `// build-gate:` / `// x-gated:` directives live in line
/// comments near the top of a file.
fn declares(line: []const u8, comptime name: []const u8) bool {
    const needle = "pub const " ++ name;
    if (!std.mem.startsWith(u8, line, needle)) return false;
    if (line.len == needle.len) return true;
    const c = line[needle.len];
    return c == ':' or c == ' ' or c == '=' or c == '\t';
}
fn moduleNameFor(b: *std.Build, rel_path: []const u8) ![]const u8 {
    const stem = std.fs.path.stem(std.fs.path.basename(rel_path));
    const dir = std.fs.path.dirname(rel_path) orelse return stem;
    if (std.mem.eql(u8, std.fs.path.basename(dir), "core")) {
        const system_dir = std.fs.path.dirname(dir) orelse return stem;
        if (!std.mem.eql(u8, std.fs.path.dirname(system_dir) orelse "", source_root)) return stem;
        const system = std.fs.path.basename(system_dir);
        if (system.len == 0) return stem;
        for (non_system_dirs) |d| if (std.mem.eql(u8, d, system)) return stem;
        if (std.mem.eql(u8, stem, system)) return stem;
        const prefix = try std.fmt.allocPrint(b.allocator, "{s}_", .{system});
        if (std.mem.startsWith(u8, stem, prefix)) {
            std.debug.print("Error: core/ file '{s}' repeats its system prefix '{s}'; name it '{s}.zig'.\n", .{ rel_path, prefix, stem[prefix.len..] });
            return error.RedundantCorePrefix;
        }
        return std.fmt.allocPrint(b.allocator, "{s}.{s}", .{ system, stem });
    }
    if (std.mem.indexOf(u8, rel_path, "/modules/")) |at| {
        const system_dir = rel_path[0..at];
        if (!std.mem.eql(u8, std.fs.path.dirname(system_dir) orelse "", source_root)) return stem;
        const system = std.fs.path.basename(system_dir);
        if (system.len == 0) return stem;
        for (non_system_dirs) |d| if (std.mem.eql(u8, d, system)) return stem;
        return std.fmt.allocPrint(b.allocator, "{s}.{s}", .{ system, stem });
    }
    return stem;
}
const ModulesPath = struct { owner: []const u8, pkg: ?[]const u8, stem: []const u8 };
fn modulesPath(rel: []const u8) ?ModulesPath {
    const at = std.mem.indexOf(u8, rel, "/modules/") orelse return null;
    const system_dir = rel[0..at];
    if (!std.mem.eql(u8, std.fs.path.dirname(system_dir) orelse "", source_root)) return null;
    const owner = std.fs.path.basename(system_dir);
    if (owner.len == 0) return null;
    for (non_system_dirs) |d| if (std.mem.eql(u8, d, owner)) return null;
    const rest = rel[at + "/modules/".len ..];
    const stem = std.fs.path.stem(std.fs.path.basename(rel));
    if (std.mem.indexOfScalar(u8, rest, '/')) |slash| {
        const pkg = rest[0..slash];
        if (pkg.len == 0) return null;
        return .{ .owner = owner, .pkg = pkg, .stem = stem };
    }
    return .{ .owner = owner, .pkg = null, .stem = stem };
}
fn areaOf(rel: []const u8) Area {
    if (std.mem.startsWith(u8, rel, "src/test/")) return .tests;
    if (std.mem.eql(u8, rel, "src/core/model.zig") or
        std.mem.eql(u8, rel, "src/core/display/scaling.zig") or
        std.mem.eql(u8, rel, "src/core/architecture/layout_port.zig") or
        std.mem.eql(u8, rel, "src/core/input/masks.zig") or
        std.mem.startsWith(u8, rel, "src/core/pure/") or
        std.mem.startsWith(u8, rel, "src/tiling/")) return .pure;
    if (std.mem.startsWith(u8, rel, "src/config/")) {
        if (std.mem.eql(u8, rel, "src/config/reload.zig") or std.mem.eql(u8, rel, "src/config/model_config.zig")) return .other;
        return .pure;
    }
    return .other;
}
fn systemOf(rel: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, rel, "src/")) return null;
    const start = "src/".len;
    const end = std.mem.indexOfScalarPos(u8, rel, start, '/') orelse return null;
    const system = rel[start..end];
    for (non_system_dirs) |d| if (std.mem.eql(u8, d, system)) return null;
    return system;
}
fn addGenerated(d: *const Discovery, generated: *std.StringHashMap(*std.Build.Module), name: []const u8, mod: *std.Build.Module) !void {
    if (d.has(name)) {
        std.debug.print("Error: module name '{s}' collides with a build-generated module.\n", .{name});
        return error.ReservedModuleName;
    }
    if (generated.contains(name)) {
        std.debug.print("Error: generated module '{s}' produced twice.\n", .{name});
        return error.DuplicateGeneratedModule;
    }
    try generated.put(name, mod);
}
/// Builds a generated module from an embedded Zig template. The prelude names
/// the generating function so a compile error points back to build.zig, and
/// `-Ddump-generated` records the exact source under `.zig-cache/generated/`.
fn makeGeneratedModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    filename: []const u8,
    source: []const u8,
    generator: []const u8,
    imports: []const Import,
) *std.Build.Module {
    const decorated = std.fmt.allocPrint(b.allocator, "//! Generated by build.zig ({s}); inspect with -Ddump-generated.\n{s}", .{ generator, source }) catch source;
    generated_dump.record(b, filename, std.fs.path.stem(filename), generator, decorated);
    const write = b.addWriteFiles();
    const mod = b.createModule(.{ .root_source_file = write.add(filename, decorated), .target = target, .optimize = optimize });
    for (imports) |imp| mod.addImport(imp.name, imp.module);
    return mod;
}
fn buildSurfacesModule(b: *std.Build, d: *const Discovery, build_opts: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) !*std.Build.Module {
    const source =
        \\const build_options = @import("build_options");
        \\pub const Surfaces = if (build_options.has_bar) @import("bar").surfaces else @import("no_surfaces").surfaces;
        \\
    ;
    var imports: std.ArrayList(Import) = .empty;
    try imports.append(b.allocator, .{ .name = "build_options", .module = build_opts });
    if (d.by_name.get("bar")) |idx| try imports.append(b.allocator, .{ .name = "bar", .module = d.files[idx].mod });
    if (d.by_name.get("no_surfaces")) |idx| try imports.append(b.allocator, .{ .name = "no_surfaces", .module = d.files[idx].mod });
    return makeGeneratedModule(b, target, optimize, "surfaces.zig", source, "buildSurfacesModule", imports.items);
}
fn buildLayoutProviderModule(b: *std.Build, d: *const Discovery, build_opts: *std.Build.Module, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) !*std.Build.Module {
    const source =
        \\const build_options = @import("build_options");
        \\const port = @import("layout_port");
        \\pub const provider: port.Provider = if (build_options.has_tiling) @import("tiling").provider else port.null_provider;
        \\
    ;
    var imports: std.ArrayList(Import) = .empty;
    try imports.append(b.allocator, .{ .name = "build_options", .module = build_opts });
    try imports.append(b.allocator, .{ .name = "layout_port", .module = try d.mod("layout_port") });
    if (d.by_name.get("tiling")) |idx| try imports.append(b.allocator, .{ .name = "tiling", .module = d.files[idx].mod });
    return makeGeneratedModule(b, target, optimize, "layout_provider.zig", source, "buildLayoutProviderModule", imports.items);
}
fn generateOwnerRegistries(b: *std.Build, d: *const Discovery, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, generated: *std.StringHashMap(*std.Build.Module)) !void {
    const owner_names = [_][]const u8{ "bar", "tiling", "window" };
    for (owner_names) |owner| {
        const list_ptr = d.owners.getPtr(owner) orelse continue;
        const is_bar = std.mem.eql(u8, owner, "bar");
        const owner_type: []const u8 = if (std.mem.eql(u8, owner, "window")) "WindowModule" else if (is_bar) "Segment" else "Layout";
        const contract_stem = try std.fmt.allocPrint(b.allocator, "{s}.contract", .{owner});
        if (!d.has(contract_stem)) {
            std.debug.print("Error: owner '{s}' has modules but no contract module '{s}'.\n", .{ owner, contract_stem });
            return error.MissingOwnerContract;
        }
        var src: std.ArrayList(u8) = .empty;
        try src.print(b.allocator, "const contract = @import(\"{s}\");\n", .{contract_stem});
        if (is_bar) {
            try src.appendSlice(b.allocator, "pub const modules = contract.collect(.{\n");
            for (list_ptr.items) |name| try src.print(b.allocator, "    @import(\"{s}\").module,\n", .{name});
            for (d.packages) |pkg| {
                if (pkg.has_segments and std.mem.eql(u8, pkg.owner, "bar")) try src.print(b.allocator, "    @import(\"{s}\").segments,\n", .{pkg.core});
            }
            try src.appendSlice(b.allocator, "});\n");
        } else {
            try src.print(b.allocator, "pub const modules = [_]contract.{s}{{\n", .{owner_type});
            for (list_ptr.items) |name| try src.print(b.allocator, "    @import(\"{s}\").module,\n", .{name});
            try src.appendSlice(b.allocator, "};\n");
        }
        const registry_name = try std.fmt.allocPrint(b.allocator, "{s}_modules", .{owner});
        var imports: std.ArrayList(Import) = .empty;
        try imports.append(b.allocator, .{ .name = contract_stem, .module = try d.mod(contract_stem) });
        var added = std.StringHashMap(void).init(b.allocator);
        for (list_ptr.items) |name| {
            if (added.contains(name)) continue;
            try added.put(name, {});
            try imports.append(b.allocator, .{ .name = name, .module = try d.mod(name) });
        }
        if (is_bar) {
            for (d.packages) |pkg| {
                if (!pkg.has_segments or !std.mem.eql(u8, pkg.owner, "bar") or added.contains(pkg.core)) continue;
                try added.put(pkg.core, {});
                try imports.append(b.allocator, .{ .name = pkg.core, .module = try d.mod(pkg.core) });
            }
        }
        const mod = makeGeneratedModule(b, target, optimize, b.fmt("{s}.zig", .{registry_name}), src.items, "generateOwnerRegistries", imports.items);
        try addGenerated(d, generated, registry_name, mod);
    }
}
fn generateSubsRegistries(b: *std.Build, d: *const Discovery, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, generated: *std.StringHashMap(*std.Build.Module)) !void {
    for (d.packages) |pkg| {
        var src: std.ArrayList(u8) = .empty;
        try src.print(b.allocator, "const package = @import(\"{s}\");\npub const subs = [_]package.Binding{{\n", .{pkg.core});
        for (pkg.subs.items) |sib| try src.print(b.allocator, "    @import(\"{s}\").sub,\n", .{sib});
        try src.appendSlice(b.allocator, "};\n");
        const registry_name = try std.fmt.allocPrint(b.allocator, "{s}_subs", .{pkg.core});
        var imports: std.ArrayList(Import) = .empty;
        try imports.append(b.allocator, .{ .name = pkg.core, .module = try d.mod(pkg.core) });
        for (pkg.subs.items) |sib| try imports.append(b.allocator, .{ .name = sib, .module = try d.mod(sib) });
        const mod = makeGeneratedModule(b, target, optimize, b.fmt("{s}.zig", .{registry_name}), src.items, "generateSubsRegistries", imports.items);
        try addGenerated(d, generated, registry_name, mod);
    }
}
fn discoverFragments(b: *std.Build, d: *const Discovery) ![]ConfigFragment {
    var list: std.ArrayList(ConfigFragment) = .empty;
    for (d.files) |f| {
        if (f.area == .tests) continue;
        const suffix = if (std.mem.endsWith(u8, f.name, ".config")) ".config" else if (std.mem.endsWith(u8, f.name, "_config")) "_config" else continue;
        if (std.mem.eql(u8, f.name, "composed") or std.mem.eql(u8, f.name, "core_config") or std.mem.eql(u8, f.name, "model_config")) continue;
        const base = f.name[0 .. f.name.len - suffix.len];
        if (base.len == 0) continue;
        if (!d.has(base)) {
            std.debug.print("Error: config fragment '{s}' ({s}) has no owning module '{s}'.\n", .{ f.name, f.rel, base });
            return error.OrphanConfigFragment;
        }
        const dot = std.mem.lastIndexOfScalar(u8, base, '.');
        const owner = if (dot) |idx| base[idx + 1 ..] else base;
        if (owner.len == 0) continue;
        for (list.items) |other| {
            if (std.mem.eql(u8, other.owner, owner)) {
                std.debug.print("Error: config fragments '{s}' and '{s}' both map to composed field '{s}'.\n", .{ other.stem, f.name, owner });
                return error.DuplicateConfigOwner;
            }
        }
        const local = try b.allocator.dupe(u8, f.name);
        for (local) |*c| if (c.* == '.' or c.* == '-') {
            c.* = '_';
        };
        try list.append(b.allocator, .{ .owner = try b.allocator.dupe(u8, owner), .stem = try b.allocator.dupe(u8, f.name), .local = local });
    }
    std.mem.sort(ConfigFragment, list.items, {}, struct {
        fn less(_: void, a: ConfigFragment, b_: ConfigFragment) bool {
            return std.mem.lessThan(u8, a.owner, b_.owner);
        }
    }.less);
    return list.toOwnedSlice(b.allocator);
}
fn buildComposedModule(b: *std.Build, d: *const Discovery, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) !*std.Build.Module {
    const fragments = try discoverFragments(b, d);
    var src: std.ArrayList(u8) = .empty;
    try src.appendSlice(b.allocator, "const std = @import(\"std\");\n" ++
        "const types = @import(\"types\");\n" ++
        "const parser = @import(\"parser\");\n" ++
        "const color = @import(\"color\");\n" ++
        "const knob = @import(\"knob\");\n" ++
        "const core_config = @import(\"core_config\");\n\n");
    for (fragments) |f| try src.print(b.allocator, "const {s} = @import(\"{s}\");\n", .{ f.local, f.stem });
    try src.appendSlice(b.allocator, "\npub const Config = struct {\n    core: types.CoreConfig = .{},\n");
    for (fragments) |f| try src.print(b.allocator, "    {s}: {s}.Config = .{{}},\n", .{ f.owner, f.local });
    try src.appendSlice(b.allocator, "    pub fn deinit(self: *Config, allocator: std.mem.Allocator) void {\n" ++
        "        self.core.deinit(allocator);\n");
    for (fragments) |f| try src.print(b.allocator, "        self.{s}.deinit(allocator);\n", .{f.owner});
    try src.appendSlice(b.allocator, "    }\n};\n\n" ++
        "pub fn parse(allocator: std.mem.Allocator, doc: *parser.Document) !Config {\n" ++
        "    var cfg: Config = .{};\n" ++
        "    errdefer cfg.deinit(allocator);\n" ++
        "    color.collectPalette(doc);\n" ++
        "    cfg.core = try core_config.parse(allocator, doc);\n" ++
        "    try core_config.validate(&cfg.core);\n");
    for (fragments) |f| try src.print(b.allocator, "    cfg.{0s} = try {1s}.parse(allocator, doc);\n" ++
        "    try {1s}.validate(&cfg.{0s});\n" ++
        "    if (@hasDecl({1s}, \"validateDocument\")) try {1s}.validateDocument(doc);\n", .{ f.owner, f.local });
    try src.appendSlice(b.allocator, "    return cfg;\n}\n" ++
        "pub const knob_schema = knob.collectSchema(&.{\n" ++
        "    .{ .root = types.CoreConfig, .knobs = if (@hasDecl(core_config, \"knobs\")) &core_config.knobs else &[_]knob.Knob{} },\n");
    for (fragments) |f| try src.print(b.allocator, "    .{{ .root = {0s}.Config, .knobs = if (@hasDecl({0s}, \"knobs\")) &{0s}.knobs else &[_]knob.Knob{{}} }},\n", .{f.local});
    try src.appendSlice(b.allocator, "});\n" ++
        "pub const knob_schema_json = knob.schemaJson(knob_schema);\n" ++
        "fn aggregate(comptime decl: []const u8, comptime T: type) []const T {\n" ++
        "    @setEvalBranchQuota(50_000);\n" ++
        "    const frags = .{ core_config");
    for (fragments) |f| try src.print(b.allocator, ", {s}", .{f.local});
    try src.appendSlice(b.allocator, " };\n" ++
        "    var out: []const T = &.{};\n" ++
        "    for (frags) |frag| {\n" ++
        "        if (@hasDecl(frag, decl)) out = out ++ @field(frag, decl);\n" ++
        "    }\n" ++
        "    return out;\n}\n" ++
        "pub const known_section_names = aggregate(\"sections\", []const u8);\n" ++
        "pub const known_section_prefix_names = aggregate(\"section_prefixes\", []const u8);\n" ++
        "pub const inert_family_list = aggregate(\"inert_families\", types.InertFamily);\n" ++
        "pub const accumulate_exempt_list = aggregate(\"accumulate_exempt\", types.SectionKey);\n");
    var imports: std.ArrayList(Import) = .empty;
    for ([_][]const u8{ "types", "parser", "color", "knob", "core_config" }) |name| try imports.append(b.allocator, .{ .name = name, .module = try d.mod(name) });
    for (fragments) |f| try imports.append(b.allocator, .{ .name = f.stem, .module = try d.mod(f.stem) });
    return makeGeneratedModule(b, target, optimize, "composed.zig", src.items, "buildComposedModule", imports.items);
}
fn wireSourceModules(b: *std.Build, d: *const Discovery, generated: *const std.StringHashMap(*std.Build.Module), gen_names: []const []const u8, c: CModules) !void {
    const pure_generated = [_][]const u8{ "build_options", "fallback_toml", "composed", "layout_provider", "tiling_modules" };
    for (d.files) |*f| {
        if (f.area == .tests) {
            addAllProduction(f.mod, d);
            addAllTests(f.mod, d);
            addGeneratedAll(f.mod, generated, gen_names);
            addC(f.mod, c);
        } else if (f.area == .pure) {
            addPureSet(f.mod, d);
            for (pure_generated) |name| {
                if (generated.get(name)) |m| f.mod.addImport(name, m);
            }
        } else {
            addAllProduction(f.mod, d);
            addGeneratedAll(f.mod, generated, gen_names);
            addC(f.mod, c);
        }
        if (f.system) |sys| {
            const aliases = try systemAliases(b, d, d.by_name.get(f.name).?, generated, sys);
            for (aliases) |a| {
                if (!f.mod.import_table.contains(a.name)) f.mod.addImport(a.name, a.module);
            }
        }
    }
}
fn addPureSet(mod: *std.Build.Module, d: *const Discovery) void {
    for (d.files) |f| {
        if (f.mod == mod or (f.area != .pure and !std.mem.eql(u8, f.name, "keymap"))) continue;
        mod.addImport(f.name, f.mod);
    }
}
fn addAllProduction(mod: *std.Build.Module, d: *const Discovery) void {
    for (d.files) |f| if (f.area != .tests and f.mod != mod) mod.addImport(f.name, f.mod);
}
fn addAllTests(mod: *std.Build.Module, d: *const Discovery) void {
    for (d.files) |f| if (f.area == .tests and f.mod != mod) mod.addImport(f.name, f.mod);
}
fn addGeneratedAll(mod: *std.Build.Module, generated: *const std.StringHashMap(*std.Build.Module), names: []const []const u8) void {
    for (names) |name| mod.addImport(name, generated.get(name).?);
}
fn addC(mod: *std.Build.Module, c: CModules) void {
    mod.addImport("c_libc", c.libc);
    mod.addImport("c_xcb", c.xcb);
    mod.addImport("c_xkb", c.xkb);
}
fn systemAliases(b: *std.Build, d: *const Discovery, self_idx: usize, generated: *const std.StringHashMap(*std.Build.Module), system: []const u8) ![]Import {
    var out: std.ArrayList(Import) = .empty;
    const mod_self = d.files[self_idx].mod;
    for (d.files) |candidate| {
        if (candidate.area == .tests or !std.mem.startsWith(u8, candidate.name, system)) continue;
        if (candidate.name.len <= system.len or candidate.name[system.len] != '.') continue;
        const short = candidate.name[system.len + 1 ..];
        if (d.has(short) or generated.contains(short) or std.mem.eql(u8, short, "std") or std.mem.eql(u8, short, "builtin") or candidate.mod == mod_self) continue;
        try out.append(b.allocator, .{ .name = short, .module = candidate.mod });
    }
    return out.items;
}
fn wireUnitTests(b: *std.Build, d: *const Discovery, cursor_enabled: bool, test_filter: ?[]const u8) !*std.Build.Step {
    const unit_test_step = b.step("test", "Run unit tests");
    // X-gated test files declare `// x-gated: true` near the top; they
    // serialize behind each other because each drives the same X server.
    var x_gated_run: ?*std.Build.Step = null;
    var filter_matched = false;
    for (d.files) |f| {
        if (f.area != .tests or !std.mem.endsWith(u8, f.rel, "_test.zig")) continue;
        const stem = std.fs.path.stem(std.fs.path.basename(f.rel));
        var on = true;
        if (f.gate) |gate_text| {
            var names = std.mem.tokenizeAny(u8, gate_text, " ,\t");
            while (names.next()) |name| {
                const value = featureGate(d, name) orelse {
                    std.debug.print("build: {s} declares build-gate feature '{s}', which is not a known feature name\n", .{ f.rel, name });
                    return error.UnknownBuildGateFeature;
                };
                if (!value) on = false;
            }
        }
        if (!on) continue;
        if (test_filter) |want| {
            if (!std.mem.eql(u8, stem, want)) continue;
            filter_matched = true;
        }
        SystemLibraries.link(f.mod, featureOn(d, "bar"), cursor_enabled);
        if (d.by_name.get("diagnostics")) |di| f.mod.addImport("diagnostics", d.files[di].mod);
        const t = b.addTest(.{ .root_module = f.mod, .test_runner = .{ .path = b.path("dev/scripts/test_runner.zig"), .mode = .server } });
        const run = b.addRunArtifact(t);
        const one_name = std.fmt.allocPrint(b.allocator, "test.{s}", .{stem}) catch @panic("oom");
        const one_desc = std.fmt.allocPrint(b.allocator, "Run only {s}.zig", .{stem}) catch @panic("oom");
        b.step(one_name, one_desc).dependOn(&run.step);
        unit_test_step.dependOn(&run.step);
        if (f.x_gated) {
            if (x_gated_run) |prev| run.step.dependOn(prev);
            x_gated_run = &run.step;
        }
    }
    if (test_filter != null and !filter_matched) {
        std.debug.print("build: -Dtest-filter='{s}' matched no discovered, ungated *_test module\n", .{test_filter.?});
        return error.NoSuchTestFilter;
    }
    return unit_test_step;
}
fn readFallbackToml(b: *std.Build) ?[]const u8 {
    return b.root.root_dir.handle.readFileAlloc(b.graph.io, fallback_toml_path, b.allocator, .limited(max_fallback_bytes)) catch |err| switch (err) {
        error.FileNotFound => null,
        else => {
            std.debug.print("Warning: couldn't read {s}: {}\n", .{ fallback_toml_path, err });
            return null;
        },
    };
}
fn buildFallbackTomlModule(b: *std.Build, content: ?[]const u8, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode) *std.Build.Module {
    const write = b.addWriteFiles();
    if (content) |toml| _ = write.add("fallback.toml", toml);
    const stub = if (content != null) "pub const content: []const u8 = @embedFile(\"fallback.toml\");\n" else "pub const content: []const u8 = \"\";\n";
    generated_dump.record(b, "fallback_toml.zig", "fallback_toml", "buildFallbackTomlModule", stub);
    return b.createModule(.{ .root_source_file = write.add("fallback_toml.zig", stub), .target = target, .optimize = optimize });
}
fn buildCModules(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.builtin.OptimizeMode, has_usr: UsrDirs) CModules {
    const headers = [_][]const u8{ "src/c/libc.h", "src/c/xcb.h", "src/c/xkb.h" };
    var modules: [headers.len]*std.Build.Module = undefined;
    for (headers, 0..) |header, i| {
        const translate = b.addTranslateC(.{ .root_source_file = b.path(header), .target = target, .optimize = optimize });
        if (has_usr.include) translate.addSystemIncludePath(.{ .cwd_relative = "/usr/include" });
        const mod = translate.createModule();
        finalizeModuleLinked(mod, optimize, has_usr);
        modules[i] = mod;
    }
    return .{ .libc = modules[0], .xcb = modules[1], .xkb = modules[2] };
}
fn pathExists(root: std.Io.Dir, io: anytype, rel_path: []const u8) bool {
    if (root.openFile(io, rel_path, .{})) |*f| {
        f.close(io);
        return true;
    } else |_| {}
    if (root.openDir(io, rel_path, .{})) |*dir| {
        dir.close(io);
        return true;
    } else |_| {}
    return false;
}
fn finalizeModule(mod: *std.Build.Module, optimize: std.builtin.OptimizeMode, has_usr: UsrDirs) void {
    if (optimize == .fast or optimize == .small) mod.strip = true;
    if (has_usr.lib) mod.addLibraryPath(.{ .cwd_relative = "/usr/lib" });
    if (has_usr.include) mod.addIncludePath(.{ .cwd_relative = "/usr/include" });
}
fn finalizeModuleLinked(mod: *std.Build.Module, optimize: std.builtin.OptimizeMode, has_usr: UsrDirs) void {
    mod.link_libc = true;
    finalizeModule(mod, optimize, has_usr);
}
// build.zig.zon is parsed locally only for the system-library list: the build
// API has no direct access to the manifest's `.links`, so we mirror just the
// fields this build consumes. Field mismatches or malformed TOML fail through
// std.zon's diagnostics; an empty `.links` list is rejected by loadLinks.
const SystemLibraries = struct {
    var links: []const []const u8 = &.{};
    const Name = enum { hana };
    const Zon = struct { name: Name, fingerprint: u64, version: []const u8, minimum_zig_version: []const u8, paths: []const []const u8, links: []const []const u8 };
    fn loadLinks(b: *std.Build) !void {
        const src = try b.root.root_dir.handle.readFileAlloc(b.graph.io, "build.zig.zon", b.allocator, .limited(1 << 16));
        var diag: std.zon.parse.Diagnostics = undefined;
        const parsed = std.zon.parse.fromSlice(Zon, .{ .gpa = b.allocator, .arena = b.allocator, .source = try b.allocator.dupeSentinel(u8, src, 0), .diagnostics = &diag }) catch |err| {
            std.debug.print("SystemLibraries: build.zig.zon `.links` unparsable:\n{f}\n", .{diag.fmt("build.zig.zon")});
            return err;
        };
        if (parsed.links.len == 0) return error.EmptyLinksDeclaration;
        links = parsed.links;
    }
    fn link(root: *std.Build.Module, has_bar: bool, cursor_enabled: bool) void {
        for (links) |lib| {
            if (!has_bar and std.mem.eql(u8, lib, "pangocairo-1.0")) continue;
            if (!cursor_enabled and std.mem.eql(u8, lib, "xcb-cursor")) continue;
            root.linkSystemLibrary(lib, .{});
        }
    }
};
