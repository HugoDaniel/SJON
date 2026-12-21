//! Host unit tests.
//!
//! D0 fixed the contract types and four diagnostic codes; D1 wires
//! `Host.validateDocument` against an inline-manifest source. The D0
//! constructibility tests stay so the audit script keeps registering
//! coverage on the manifest-load / resolution codes whose first real
//! emission paths are still gated on D2/D3.

const std = @import("std");
const build_options = @import("build_options");
const sjon = @import("root.zig");
const Ast = sjon.Ast;
const Edit = sjon.Edit;
const Host = sjon.Host;
const Lowering = sjon.Lowering;
const Lowering_test_hooks = sjon.Lowering_test_hooks;
const Expr = sjon.Expr;
const Resolver = sjon.Resolver;

fn diagWith(code: Ast.Diagnostic.Code) Ast.Diagnostic {
    return .{
        .code = code,
        .span = .{ .start = 0, .end = 0 },
        .severity = .err,
        .message = "stub",
        .path = &.{},
    };
}

test "D0: invalid_manifest code is constructible" {
    const d = diagWith(.invalid_manifest);
    try std.testing.expectEqual(Ast.Diagnostic.Code.invalid_manifest, d.code);
}

test "D0: unresolved_plugin code is constructible" {
    const d = diagWith(.unresolved_plugin);
    try std.testing.expectEqual(Ast.Diagnostic.Code.unresolved_plugin, d.code);
}

test "D0: plugin_version_mismatch code is constructible" {
    const d = diagWith(.plugin_version_mismatch);
    try std.testing.expectEqual(Ast.Diagnostic.Code.plugin_version_mismatch, d.code);
}

test "D0: plugin_hash_mismatch code is constructible" {
    const d = diagWith(.plugin_hash_mismatch);
    try std.testing.expectEqual(Ast.Diagnostic.Code.plugin_hash_mismatch, d.code);
}

test "D0: HostOptions defaults are sane" {
    const opts: Host.HostOptions = .{};
    try std.testing.expectEqual(Host.FailurePolicy.lenient, opts.failure_policy);
    try std.testing.expectEqual(@as(?[]const u8, null), opts.project_root);
    try std.testing.expectEqual(@as(usize, 0), opts.plugin_search_roots.len);
    try std.testing.expect(opts.resolver == null);
}

test "D0: Resolver.Resolution variants are constructible" {
    const decl_only: Resolver.Resolution = .{ .manifest = .{ .source = "stub" } };
    const with_wasm: Resolver.Resolution = .{ .manifest = .{ .source = "stub", .wasm = &.{} } };
    const failure: Resolver.Resolution = .{
        .failure = .{ .code = .unresolved_plugin, .detail = "stub" },
    };
    try std.testing.expect(decl_only == .manifest);
    try std.testing.expect(decl_only.manifest.wasm == null);
    try std.testing.expect(with_wasm == .manifest);
    try std.testing.expect(with_wasm.manifest.wasm != null);
    try std.testing.expect(failure == .failure);
}

// ---------------------------------------------------------------------------
// D1: Host.validateDocument coverage.
// ---------------------------------------------------------------------------

const SRC_CLEAN_INLINE =
    \\(plugin :name probe :version "1.0.0"
    \\  (form :name widget
    \\    (key :name name :type symbol :optional false)
    \\    (key :name size :type number :optional true)))
    \\
    \\(widget :name w0 :size 4)
    \\
;

test "D1: clean inline document yields zero diagnostics" {
    const a = std.testing.allocator;
    var r = try Host.validateDocument(a, SRC_CLEAN_INLINE, .{});
    defer r.deinit();

    try std.testing.expect(!r.hasErrors());
    try std.testing.expectEqual(@as(usize, 1), r.declarations.len);
    try std.testing.expectEqual(@as(usize, 1), r.data_forest.len);
    try std.testing.expectEqual(@as(usize, 0), r.references.len);
    try std.testing.expectEqual(@as(usize, 1), r.plugins.len);
    try std.testing.expectEqualStrings("probe", r.plugins[0].name);
    try std.testing.expectEqual(@as(usize, 1), r.schema.plugins.len);
    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);
}

test "D1: data only without declarations emits unknown_form per data form" {
    const a = std.testing.allocator;
    const src: [:0]const u8 = "(widget :name w0)\n";
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 0), r.declarations.len);
    try std.testing.expectEqual(@as(usize, 1), r.data_forest.len);
    try std.testing.expectEqual(@as(usize, 0), r.plugins.len);
    try std.testing.expect(r.hasErrors());

    var unknown_form_count: usize = 0;
    for (r.diagnostics) |d| {
        try std.testing.expectEqual(Host.Phase.validation, d.phase);
        if (d.code == .unknown_form) unknown_form_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), unknown_form_count);
}

test "D1: declaration only with no data forest yields zero diagnostics" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name solo :version "1.0.0"
        \\  (form :name w (key :name name :type symbol :optional false)))
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 1), r.declarations.len);
    try std.testing.expectEqual(@as(usize, 0), r.data_forest.len);
    try std.testing.expectEqual(@as(usize, 1), r.plugins.len);
    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);
    try std.testing.expect(!r.hasErrors());
}

test "D1: invalid declaration emits manifest-phase diagnostics with declaration_span" {
    const a = std.testing.allocator;
    // Missing required `:name` on the plugin form — meta-validator
    // emits `missing_required_key` against the plugin declaration.
    const src: [:0]const u8 =
        \\(plugin :version "1.0.0"
        \\  (form :name w (key :name name :type symbol :optional false)))
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 1), r.declarations.len);
    // Broken declaration must NOT contribute to plugins/schema.
    try std.testing.expectEqual(@as(usize, 0), r.plugins.len);
    try std.testing.expect(r.hasErrors());

    var manifest_errs: usize = 0;
    for (r.diagnostics) |d| {
        if (d.severity != .err) continue;
        if (d.phase != .manifest) continue;
        try std.testing.expect(d.declaration_span != null);
        try std.testing.expectEqual(d.code, .missing_required_key);
        manifest_errs += 1;
    }
    try std.testing.expect(manifest_errs >= 1);
}

test "D1: declaration plus data error yields a single validation-phase diagnostic" {
    const a = std.testing.allocator;
    // `widget` requires `:name`; data form omits it.
    const src: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (form :name widget
        \\    (key :name name :type symbol :optional false)))
        \\
        \\(widget)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 1), r.plugins.len);
    var validation_errs: usize = 0;
    for (r.diagnostics) |d| {
        if (d.severity != .err) continue;
        try std.testing.expectEqual(Host.Phase.validation, d.phase);
        try std.testing.expectEqual(Ast.Diagnostic.Code.missing_required_key, d.code);
        validation_errs += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), validation_errs);
}

test "D1: two declarations — one good, one bad" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name good :version "1.0.0"
        \\  (form :name widget
        \\    (key :name name :type symbol :optional false)))
        \\
        \\(plugin :version "1.0.0"
        \\  (form :name other (key :name name :type symbol :optional false)))
        \\
        \\(widget :name w0)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    // Good plugin loads; bad plugin's diagnostics arrive in manifest phase.
    try std.testing.expectEqual(@as(usize, 2), r.declarations.len);
    try std.testing.expectEqual(@as(usize, 1), r.plugins.len);
    try std.testing.expectEqualStrings("good", r.plugins[0].name);

    var has_manifest_err = false;
    var validation_err_count: usize = 0;
    for (r.diagnostics) |d| {
        if (d.severity != .err) continue;
        switch (d.phase) {
            .manifest => has_manifest_err = true,
            .validation => validation_err_count += 1,
            else => {},
        }
    }
    try std.testing.expect(has_manifest_err);
    // Data form `(widget :name w0)` validates cleanly against `good`.
    try std.testing.expectEqual(@as(usize, 0), validation_err_count);
}

test "D1: two declarations colliding on form name surface ambiguous_form at data" {
    const a = std.testing.allocator;
    // Both plugins declare `(form :name widget …)`. A bare `(widget …)`
    // at validation time sees two claimants — `ambiguous_form`.
    const src: [:0]const u8 =
        \\(plugin :name pa :version "1.0.0"
        \\  (form :name widget
        \\    (key :name name :type symbol :optional false)))
        \\
        \\(plugin :name pb :version "1.0.0"
        \\  (form :name widget
        \\    (key :name name :type symbol :optional false)))
        \\
        \\(widget :name w0)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 2), r.plugins.len);

    var saw_ambiguous_form = false;
    for (r.diagnostics) |d| {
        if (d.code == .ambiguous_form) {
            try std.testing.expectEqual(Host.Phase.validation, d.phase);
            saw_ambiguous_form = true;
        }
    }
    try std.testing.expect(saw_ambiguous_form);
}

test "D1: data form following a declaration anchors path at the form head" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (form :name widget
        \\    (key :name name :type symbol :optional false)))
        \\
        \\(widget)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    var saw = false;
    for (r.diagnostics) |d| {
        if (d.phase != .validation) continue;
        if (d.code != .missing_required_key) continue;
        try std.testing.expect(d.path.len >= 1);
        try std.testing.expectEqualStrings("widget", d.path[0]);
        saw = true;
    }
    try std.testing.expect(saw);
}

test "D1: HostResult.deinit releases every arena under testing.allocator" {
    const a = std.testing.allocator;
    // Run a few times to make a leak across the per-plugin / tree / host
    // arena release sequence reliably trip testing.allocator's checker.
    var i: usize = 0;
    while (i < 4) : (i += 1) {
        var r = try Host.validateDocument(a, SRC_CLEAN_INLINE, .{});
        r.deinit();
    }
}

test "D1: hasErrors fires for manifest, aggregate, and validation phases" {
    const a = std.testing.allocator;

    // Manifest phase — invalid plugin declaration.
    {
        const src: [:0]const u8 =
            \\(plugin :version "1.0.0"
            \\  (form :name w (key :name name :type symbol :optional false)))
            \\
        ;
        var r = try Host.validateDocument(a, src, .{});
        defer r.deinit();
        try std.testing.expect(r.hasErrors());
        var saw_manifest = false;
        for (r.diagnostics) |d| if (d.severity == .err and d.phase == .manifest) {
            saw_manifest = true;
        };
        try std.testing.expect(saw_manifest);
    }

    // Aggregate phase — `:cross-ref :target` names a form that the
    // schema does not declare (`unknown_cross_ref_target`).
    {
        const src: [:0]const u8 =
            \\(plugin :name agg :version "1.0.0"
            \\  (value-kind :name phrase-name
            \\    :underlying symbol
            \\    :description "ref"
            \\    :cross-ref (cross-ref :target nonexistent))
            \\  (form :name track
            \\    (key :name target :type phrase-name :optional false)))
            \\
        ;
        var r = try Host.validateDocument(a, src, .{});
        defer r.deinit();
        try std.testing.expect(r.hasErrors());
        var saw_aggregate = false;
        for (r.diagnostics) |d| if (d.severity == .err and d.phase == .aggregate) {
            saw_aggregate = true;
        };
        try std.testing.expect(saw_aggregate);
    }

    // Validation phase — clean plugin, broken data.
    {
        const src: [:0]const u8 =
            \\(plugin :name probe :version "1.0.0"
            \\  (form :name w (key :name name :type symbol :optional false)))
            \\
            \\(w)
            \\
        ;
        var r = try Host.validateDocument(a, src, .{});
        defer r.deinit();
        try std.testing.expect(r.hasErrors());
        var saw_validation = false;
        for (r.diagnostics) |d| if (d.severity == .err and d.phase == .validation) {
            saw_validation = true;
        };
        try std.testing.expect(saw_validation);
    }
}

// ---------------------------------------------------------------------------
// D3: `(use-plugin …)` resolver loop coverage.
// ---------------------------------------------------------------------------

const SHAPES_MANIFEST =
    \\(plugin :name shapes :version "1.0.0"
    \\  (form :name circle
    \\    (key :name r :type number :optional false)))
    \\
;

/// Mock resolver that returns whichever Resolution it was constructed
/// with, ignoring the reference. `served` counts calls so tests can
/// assert "resolver was / wasn't invoked."
const MockResolver = struct {
    response: Resolver.Resolution,
    served: u32 = 0,

    fn resolve(
        ctx: *anyopaque,
        ref: Resolver.Reference,
        arena: std.mem.Allocator,
    ) std.mem.Allocator.Error!Resolver.Resolution {
        _ = ref;
        const self: *MockResolver = @ptrCast(@alignCast(ctx));
        self.served += 1;
        // Re-allocate any byte-carrying variant into the caller arena so
        // the host's lifetime expectations hold (the contract says the
        // arena owns the returned bytes).
        return switch (self.response) {
            .manifest => |m| .{ .manifest = .{
                .source = try arena.dupe(u8, m.source),
                .wasm = if (m.wasm) |w| try arena.dupe(u8, w) else null,
            } },
            .failure => |f| .{ .failure = .{
                .code = f.code,
                .detail = try arena.dupe(u8, f.detail),
            } },
        };
    }

    fn handle(self: *MockResolver) Resolver.Resolver {
        return .{ .ctx = self, .resolve = resolve };
    }
};

test "D3: (use-plugin …) with no resolver emits unresolved_plugin" {
    const a = std.testing.allocator;
    const src: [:0]const u8 = "(use-plugin \"shapes\")\n";
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 0), r.declarations.len);
    try std.testing.expectEqual(@as(usize, 1), r.references.len);
    try std.testing.expectEqual(@as(usize, 0), r.plugins.len);
    try std.testing.expect(r.hasErrors());

    var saw = false;
    for (r.diagnostics) |d| if (d.code == .unresolved_plugin) {
        try std.testing.expectEqual(Host.Phase.manifest, d.phase);
        try std.testing.expect(d.declaration_span != null);
        saw = true;
    };
    try std.testing.expect(saw);
}

test "D3: resolver returning a declarative manifest envelope contributes a plugin" {
    const a = std.testing.allocator;
    var mock = MockResolver{ .response = .{ .manifest = .{ .source = SHAPES_MANIFEST } } };

    const src: [:0]const u8 =
        \\(use-plugin "shapes")
        \\(circle :r 4)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(u32, 1), mock.served);
    try std.testing.expectEqual(@as(usize, 1), r.references.len);
    try std.testing.expectEqual(@as(usize, 1), r.plugins.len);
    try std.testing.expectEqualStrings("shapes", r.plugins[0].name);
    try std.testing.expect(!r.hasErrors());
}

test "D3: resolver manifest with wrong :name surfaces plugin_name_mismatch" {
    const a = std.testing.allocator;
    // Manifest's :name is `shapes`, but the reference asked for `circles`.
    var mock = MockResolver{ .response = .{ .manifest = .{ .source = SHAPES_MANIFEST } } };

    const src: [:0]const u8 = "(use-plugin \"circles\")\n";
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(u32, 1), mock.served);
    try std.testing.expectEqual(@as(usize, 0), r.plugins.len);
    try std.testing.expect(r.hasErrors());

    var saw = false;
    for (r.diagnostics) |d| if (d.code == .plugin_name_mismatch) {
        try std.testing.expectEqual(Host.Phase.manifest, d.phase);
        saw = true;
    };
    try std.testing.expect(saw);
}

test "D3: matching (use-plugin … :version) pin resolves cleanly" {
    const a = std.testing.allocator;
    var mock = MockResolver{ .response = .{ .manifest = .{ .source = SHAPES_MANIFEST } } };

    const src: [:0]const u8 =
        \\(use-plugin "shapes" :version "1.0.0")
        \\(circle :r 4)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 1), r.plugins.len);
    try std.testing.expect(!r.hasErrors());
}

test "D3: mismatched (use-plugin … :version) pin surfaces plugin_version_mismatch" {
    const a = std.testing.allocator;
    var mock = MockResolver{ .response = .{ .manifest = .{ .source = SHAPES_MANIFEST } } };

    const src: [:0]const u8 = "(use-plugin \"shapes\" :version \"9.9.9\")\n";
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 1), mock.served);
    try std.testing.expectEqual(@as(usize, 0), r.plugins.len);
    try std.testing.expect(r.hasErrors());

    var saw = false;
    for (r.diagnostics) |d| if (d.code == .plugin_version_mismatch) {
        try std.testing.expectEqual(Host.Phase.manifest, d.phase);
        try std.testing.expect(std.mem.indexOf(u8, d.message, "9.9.9") != null);
        try std.testing.expect(std.mem.indexOf(u8, d.message, "1.0.0") != null);
        saw = true;
    };
    try std.testing.expect(saw);
}

test "D3: a (use-plugin … :version) pin against an unversioned manifest is plugin_version_mismatch" {
    // `:version` is optional on the manifest. A pin is a claim about a
    // version the manifest declares, so pinning an unversioned plugin
    // fails the same way a wrong pin does — and the message says the
    // manifest declares none rather than quoting an empty string.
    const a = std.testing.allocator;
    const unversioned =
        \\(plugin :name shapes
        \\  (form :name circle
        \\    (key :name r :type number :optional false)))
        \\
    ;
    var mock = MockResolver{ .response = .{ .manifest = .{ .source = unversioned } } };

    const src: [:0]const u8 = "(use-plugin \"shapes\" :version \"1.0.0\")\n";
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 0), r.plugins.len);
    try std.testing.expect(r.hasErrors());

    var saw = false;
    for (r.diagnostics) |d| if (d.code == .plugin_version_mismatch) {
        try std.testing.expectEqual(Host.Phase.manifest, d.phase);
        try std.testing.expect(std.mem.indexOf(u8, d.message, "declares no :version") != null);
        saw = true;
    };
    try std.testing.expect(saw);
}

test "D3: an unversioned manifest resolves cleanly when nothing pins it" {
    const a = std.testing.allocator;
    const unversioned =
        \\(plugin :name shapes
        \\  (form :name circle
        \\    (key :name r :type number :optional false)))
        \\
    ;
    var mock = MockResolver{ .response = .{ .manifest = .{ .source = unversioned } } };

    const src: [:0]const u8 =
        \\(use-plugin "shapes")
        \\(circle :r 4)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 1), r.plugins.len);
    try std.testing.expect(!r.hasErrors());
    try std.testing.expectEqualStrings("", r.plugins[0].version);
}

test "D3: matching (use-plugin … :hash) pin resolves cleanly" {
    // Test premise: the hash-pin path verifies bytes BEFORE any
    // runtime instantiation. Under `-Dplugin-exec=true` the same path
    // continues into pre-flight, which (correctly) rejects the
    // arbitrary `fake-wasm` payload. To keep this test scoped to the
    // hash-pin semantics, skip it on plugin-exec builds; the conformance
    // corpus's `use-plugin-hash-mismatch` case exercises the full
    // hash + pre-flight chain against real wasm bytes.
    if (build_options.plugin_exec) return;

    const a = std.testing.allocator;
    const wasm_bytes = "fake-wasm";
    var hash: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(wasm_bytes, &hash, .{});
    const hex = std.fmt.bytesToHex(hash, .lower);

    var mock = MockResolver{ .response = .{ .manifest = .{
        .source = SHAPES_MANIFEST,
        .wasm = wasm_bytes,
    } } };

    const src = try a.printSentinel(
        "(use-plugin \"shapes\" :hash \"sha256-{s}\")\n(circle :r 4)\n",
        .{hex},
        0,
    );
    defer a.free(src);

    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 1), r.plugins.len);
    try std.testing.expect(!r.hasErrors());
}

test "D3: mismatched (use-plugin … :hash) pin surfaces plugin_hash_mismatch" {
    const a = std.testing.allocator;
    var mock = MockResolver{ .response = .{ .manifest = .{
        .source = SHAPES_MANIFEST,
        .wasm = "fake-wasm",
    } } };

    const src: [:0]const u8 =
        "(use-plugin \"shapes\" :hash \"sha256-0000000000000000000000000000000000000000000000000000000000000000\")\n";
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 0), r.plugins.len);
    var saw = false;
    for (r.diagnostics) |d| if (d.code == .plugin_hash_mismatch) {
        try std.testing.expectEqual(Host.Phase.manifest, d.phase);
        try std.testing.expect(std.mem.indexOf(u8, d.message, "does not match") != null);
        saw = true;
    };
    try std.testing.expect(saw);
}

test "D3: malformed :hash pin surfaces plugin_hash_mismatch" {
    const a = std.testing.allocator;
    var mock = MockResolver{ .response = .{ .manifest = .{
        .source = SHAPES_MANIFEST,
        .wasm = "fake-wasm",
    } } };

    // `md5-…` is not a recognised algorithm; resolver should reject.
    const src: [:0]const u8 = "(use-plugin \"shapes\" :hash \"md5-deadbeef\")\n";
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 0), r.plugins.len);
    var saw = false;
    for (r.diagnostics) |d| if (d.code == .plugin_hash_mismatch) {
        try std.testing.expect(std.mem.indexOf(u8, d.message, "malformed") != null);
        saw = true;
    };
    try std.testing.expect(saw);
}

test "D3: :hash pin with no wasm surfaces plugin_hash_mismatch" {
    const a = std.testing.allocator;
    // Manifest only — no sidecar wasm. Pinning a hash on a declarative
    // manifest is meaningless and fails fast with a discriminating
    // detail.
    var mock = MockResolver{ .response = .{ .manifest = .{
        .source = SHAPES_MANIFEST,
    } } };

    const src: [:0]const u8 =
        "(use-plugin \"shapes\" :hash \"sha256-0000000000000000000000000000000000000000000000000000000000000000\")\n";
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 0), r.plugins.len);
    var saw = false;
    for (r.diagnostics) |d| if (d.code == .plugin_hash_mismatch) {
        try std.testing.expect(std.mem.indexOf(u8, d.message, "no wasm") != null);
        saw = true;
    };
    try std.testing.expect(saw);
}

test "D3: resolver returning structured failure preserves the failure code" {
    const a = std.testing.allocator;
    var mock = MockResolver{ .response = .{ .failure = .{
        .code = .plugin_version_mismatch,
        .detail = "needed 2.x, got 1.0",
    } } };

    const src: [:0]const u8 = "(use-plugin \"shapes\" :version \"2.x\")\n";
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(u32, 1), mock.served);
    try std.testing.expectEqual(@as(usize, 0), r.plugins.len);

    var saw = false;
    for (r.diagnostics) |d| if (d.code == .plugin_version_mismatch) {
        try std.testing.expectEqual(Host.Phase.manifest, d.phase);
        try std.testing.expect(std.mem.indexOf(u8, d.message, "needed 2.x") != null);
        saw = true;
    };
    try std.testing.expect(saw);
}

test "D3: resolver returning manifest+wasm bytes loads declaratively in Zig native" {
    // Test premise documented in the old `docs/executable-plugin-abi.md`
    // §15.1 wording (now superseded): "Zig native loads manifest
    // declarations but does not instantiate the sidecar". With the
    // native runtime adapter shipped (`-Dplugin-exec=true` default),
    // arbitrary `fake-wasm` bytes get pre-flighted and rejected as
    // `plugin_abi_mismatch`. The declarative-only stance survives as a
    // build-option fallback; this test only verifies it in that mode.
    // Cross-host pre-flight coverage moved to the conformance corpus
    // (`plugin-exec-*` cases) which uses real fixture wasm.
    if (build_options.plugin_exec) return;

    const a = std.testing.allocator;
    var mock = MockResolver{ .response = .{ .manifest = .{
        .source = SHAPES_MANIFEST,
        .wasm = "fake-wasm",
    } } };

    const src: [:0]const u8 = "(use-plugin \"shapes\")\n";
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(u32, 1), mock.served);
    try std.testing.expectEqual(@as(usize, 1), r.plugins.len);
    try std.testing.expectEqualStrings("shapes", r.plugins[0].name);
    try std.testing.expect(!r.hasErrors());
}

test "D7-exec: resolver returning pre-flight failure code lands at .manifest phase" {
    const a = std.testing.allocator;
    // Mirror of the cross-host pre-flight path: a host whose resolver
    // bridge instantiated the plugin and found ABI 99 returns a
    // Resolution.failure with `plugin_abi_mismatch`. Host.validateDocument
    // surfaces it at the (use-plugin …) reference span under
    // `phase: .manifest`.
    var mock = MockResolver{ .response = .{ .failure = .{
        .code = .plugin_abi_mismatch,
        .detail = "shapes.wasm reports ABI 99; host implements 1",
    } } };

    const src: [:0]const u8 = "(use-plugin \"shapes\")\n";
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(u32, 1), mock.served);
    try std.testing.expectEqual(@as(usize, 0), r.plugins.len);

    var saw = false;
    for (r.diagnostics) |d| if (d.code == .plugin_abi_mismatch) {
        try std.testing.expectEqual(Host.Phase.manifest, d.phase);
        try std.testing.expect(std.mem.indexOf(u8, d.message, "ABI 99") != null);
        try std.testing.expect(d.declaration_span != null);
        saw = true;
    };
    try std.testing.expect(saw);
}

test "D7: manifest declares wasm:* impl but resolver returned no wasm → plugin_wasm_required" {
    const a = std.testing.allocator;
    // Manifest declares one `:impl "wasm:double"` expr-func, resolver
    // returns the manifest only (no paired wasm). Without the loud
    // diagnostic the plugin would load as declaration-only and the
    // failure would surface as a generic `PluginFuncNotImplemented` at
    // eval time.
    const WASM_REFERENCING_MANIFEST =
        \\(plugin :name math2 :version "1.0.0"
        \\  (expr-func :name double
        \\    :params [number]
        \\    :result number
        \\    :impl "wasm:double"))
        \\
    ;
    var mock = MockResolver{ .response = .{ .manifest = .{ .source = WASM_REFERENCING_MANIFEST } } };

    const src: [:0]const u8 = "(use-plugin \"math2\")\n";
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(u32, 1), mock.served);
    // Manifest still loads (declaration-only); the diagnostic is the
    // load-time signal that the executable side is missing.
    try std.testing.expectEqual(@as(usize, 1), r.plugins.len);
    try std.testing.expectEqualStrings("math2", r.plugins[0].name);

    var saw_wasm_required = false;
    var saw_unresolved = false;
    for (r.diagnostics) |d| switch (d.code) {
        .plugin_wasm_required => {
            try std.testing.expectEqual(Host.Phase.manifest, d.phase);
            try std.testing.expect(std.mem.indexOf(u8, d.message, "wasm:") != null);
            saw_wasm_required = true;
        },
        .unresolved_plugin => saw_unresolved = true,
        else => {},
    };
    try std.testing.expect(saw_wasm_required);
    // The deferral diagnostic only fires when wasm bytes ARE present;
    // the missing-wasm path is plugin_wasm_required's job.
    try std.testing.expect(!saw_unresolved);
}

test "D3: malformed (use-plugin) skips the resolver entirely" {
    const a = std.testing.allocator;
    var mock = MockResolver{ .response = .{ .manifest = .{ .source = SHAPES_MANIFEST } } };

    const src: [:0]const u8 = "(use-plugin)\n";
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(u32, 0), mock.served);
    var saw_invalid = false;
    for (r.diagnostics) |d| if (d.code == .invalid_manifest) {
        saw_invalid = true;
    };
    try std.testing.expect(saw_invalid);
}

test "D3: two references for the same name dedupe via duplicate_plugin_name" {
    const a = std.testing.allocator;
    // Two `(use-plugin "shapes")` references resolve to the same plugin
    // name. Without dedupe, `Schema.lookupForm` would see two claimants
    // for every form name and return `ambiguous_form` for any bare
    // invocation. Dedupe is loud (duplicate_plugin_name) rather than
    // silent so resolvers returning inconsistent content for the same
    // name aren't masked.
    var mock = MockResolver{ .response = .{ .manifest = .{ .source = SHAPES_MANIFEST } } };

    const src: [:0]const u8 =
        \\(use-plugin "shapes")
        \\(use-plugin "shapes")
        \\(circle :r 4)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    // Resolver still gets called for both references (parsing + lookup
    // happens before the dedupe check); only the schema-level duplicate
    // is suppressed.
    try std.testing.expectEqual(@as(u32, 2), mock.served);
    try std.testing.expectEqual(@as(usize, 1), r.plugins.len);
    try std.testing.expectEqualStrings("shapes", r.plugins[0].name);

    var saw_dup = false;
    var saw_ambiguous = false;
    for (r.diagnostics) |d| switch (d.code) {
        .duplicate_plugin_name => {
            try std.testing.expectEqual(Host.Phase.manifest, d.phase);
            try std.testing.expect(std.mem.indexOf(u8, d.message, "shapes") != null);
            saw_dup = true;
        },
        .ambiguous_form => saw_ambiguous = true,
        else => {},
    };
    try std.testing.expect(saw_dup);
    // The bare `(circle :r 4)` data form must resolve cleanly — the
    // dedupe leaves only one claimant in the schema.
    try std.testing.expect(!saw_ambiguous);
}

test "D3: inline (plugin …) and (use-plugin …) compose into one schema" {
    const a = std.testing.allocator;
    var mock = MockResolver{ .response = .{ .manifest = .{ .source = SHAPES_MANIFEST } } };

    const src: [:0]const u8 =
        \\(plugin :name local :version "1.0.0"
        \\  (form :name probe (key :name name :type symbol :optional false)))
        \\(use-plugin "shapes")
        \\
        \\(probe :name p)
        \\(circle :r 1)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 1), r.declarations.len);
    try std.testing.expectEqual(@as(usize, 1), r.references.len);
    try std.testing.expectEqual(@as(usize, 2), r.plugins.len);
    try std.testing.expect(!r.hasErrors());
}

test "D3: D0 constructibility — three new project-resolution codes" {
    try std.testing.expectEqual(
        Ast.Diagnostic.Code.duplicate_plugin_name,
        diagWith(.duplicate_plugin_name).code,
    );
    try std.testing.expectEqual(
        Ast.Diagnostic.Code.plugin_name_mismatch,
        diagWith(.plugin_name_mismatch).code,
    );
    try std.testing.expectEqual(
        Ast.Diagnostic.Code.project_file_not_found,
        diagWith(.project_file_not_found).code,
    );
}

// ---------------------------------------------------------------------------
// D8-lower: validateLowering runs as part of the aggregate phase.
// ---------------------------------------------------------------------------

test "D8-lower: unknown :produces head emits aggregate unknown_form" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name low :version "1.0.0"
        \\  (form :name pass-foo
        \\    :lowering (lowering :hook pass :produces [no-such-form])))
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();
    try std.testing.expect(r.hasErrors());
    var saw: bool = false;
    for (r.diagnostics) |d| {
        if (d.severity == .err and d.phase == .aggregate and
            d.code == .unknown_form)
        {
            saw = true;
        }
    }
    try std.testing.expect(saw);
}

test "D8-lower: every :produces head resolves cleanly → no aggregate diagnostics" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name low :version "1.0.0"
        \\  (form :name circle
        \\    (key :name r :type number :optional false))
        \\  (form :name pass-circle
        \\    :lowering (lowering :hook pass :produces [circle])))
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();
    var aggregate_errors: usize = 0;
    for (r.diagnostics) |d| {
        if (d.severity == .err and d.phase == .aggregate) aggregate_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), aggregate_errors);
}

// Claimant-producer pin fixtures: each hook emits one contentless form with a
// fixed head, so the bare and the qualified spelling of the filed shape can
// both be driven through `Host.validateDocument`.
fn lowerProducesTarget(
    arena: std.mem.Allocator,
    input: *const Lowering.LoweringInput,
    out: *Lowering.LoweringOutput,
) Lowering.LoweringError!void {
    try out.append(arena, .{
        .head = try arena.dupe(u8, "target"),
        .source_form_idx = input.form_idx,
    });
}

const produces_target_v1: Lowering.LoweringHook = .{
    .id = "test/produces-target-v1",
    .lower = lowerProducesTarget,
};

fn lowerProducesQualifiedTarget(
    arena: std.mem.Allocator,
    input: *const Lowering.LoweringInput,
    out: *Lowering.LoweringOutput,
) Lowering.LoweringError!void {
    try out.append(arena, .{
        .head = try arena.dupe(u8, "b/target"),
        .source_form_idx = input.form_idx,
    });
}

const produces_qualified_target_v1: Lowering.LoweringHook = .{
    .id = "test/produces-qualified-target-v1",
    .lower = lowerProducesQualifiedTarget,
};

test "D8-lower: the manifest check and the final forest pass agree on the filed shape" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, produces_target_v1);

    // Plugins `a` and `b` both declare a global `target`; `b` declares
    // `draw-graph`, whose hook emits a bare `(target)`. `b`'s own declaration
    // gives its bare entry no priority: the aggregate check reports the
    // collision on the manifest entry (collected, not fatal) and the final
    // forest pass reports it again on the emitted head. A drift where either
    // phase stops agreeing with the other fails one of the two assertions.
    const src: [:0]const u8 =
        \\(plugin :name a :version "1.0.0"
        \\  (form :name target :open true))
        \\(plugin :name b :version "1.0.0"
        \\  (form :name target :open true)
        \\  (form :name draw-graph :open true
        \\    :lowering (lowering :hook test/produces-target-v1 :produces [target])))
        \\(draw-graph)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();

    var aggregate: usize = 0;
    var validation: usize = 0;
    for (r.diagnostics) |d| {
        if (d.severity != .err or d.code != .ambiguous_form) continue;
        if (d.phase == .aggregate) {
            if (d.path.len == 3 and
                std.mem.eql(u8, d.path[0], "b") and
                std.mem.eql(u8, d.path[1], "draw-graph") and
                std.mem.eql(u8, d.path[2], "lowering"))
            {
                aggregate += 1;
            }
        } else if (d.phase == .validation) {
            try std.testing.expect(std.mem.indexOf(u8, d.message, "target") != null);
            try std.testing.expect(std.mem.indexOf(u8, d.message, "[a, b]") != null);
            validation += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), aggregate);
    try std.testing.expectEqual(@as(usize, 1), validation);
}

test "D8-lower: the qualified spelling of the filed shape validates clean end to end" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, produces_qualified_target_v1);

    // Companion: `b` lists the qualified spelling and the hook emits the
    // matching head byte for byte. Nothing collides: the aggregate check
    // resolves the entry in `b` alone, and the emitted `(b/target)` resolves
    // just as cleanly in the final forest pass.
    const src: [:0]const u8 =
        \\(plugin :name a :version "1.0.0"
        \\  (form :name target :open true))
        \\(plugin :name b :version "1.0.0"
        \\  (form :name target :open true)
        \\  (form :name draw-graph :open true
        \\    :lowering (lowering :hook test/produces-qualified-target-v1 :produces [b/target])))
        \\(draw-graph)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());

    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    try std.testing.expectEqual(@as(usize, 1), lt.root.len);
    // `emitFormIntoTree` splits the qualified head at the slash, so the
    // materialized form carries `target` in `b`'s namespace.
    const hdr = lt.formHeader(lt.root[0]);
    try std.testing.expectEqualStrings("target", hdr.head);
    try std.testing.expect(hdr.namespace != null);
    try std.testing.expectEqualStrings("b", hdr.namespace.?);
}

// ---------------------------------------------------------------------------
// D8-defaults: validateDefaults runs as part of the aggregate phase.
// Expression-shaped defaults retain both cheap head metadata and a
// one-root Binary IR program. The aggregate phase resolves the metadata
// via the same Validator helpers D8-types built and emits
// `wrong_underlying` on a `.no` verdict.
// ---------------------------------------------------------------------------

test "D8-defaults: expression default with mismatched result emits aggregate wrong_underlying" {
    const a = std.testing.allocator;
    // Declare a 0-arity expression head returning `string`, then bind it
    // as the default for a `number`-typed key — mismatch, must emit.
    const src: [:0]const u8 =
        \\(plugin :name p :version "1.0.0"
        \\  (expr-func :name lbl :arity (fixed 0) :result string)
        \\  (form :name scene
        \\    (key :name fps :type number :default (lbl))))
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();
    try std.testing.expect(r.hasErrors());
    var saw: bool = false;
    for (r.diagnostics) |d| {
        if (d.severity == .err and d.phase == .aggregate and
            d.code == .wrong_underlying and d.path.len == 4 and
            std.mem.eql(u8, d.path[3], "default"))
        {
            saw = true;
        }
    }
    try std.testing.expect(saw);
}

test "D8-defaults: expression default with matching result yields zero aggregate errors" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name p :version "1.0.0"
        \\  (expr-func :name nx :arity (fixed 0) :result number)
        \\  (form :name scene
        \\    (key :name fps :type number :default (nx))))
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();
    var aggregate_errors: usize = 0;
    for (r.diagnostics) |d| {
        if (d.severity == .err and d.phase == .aggregate) aggregate_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), aggregate_errors);
}

// ---------------------------------------------------------------------------
// Default materialization — `Host.validateDocument` populates
// `HostResult.materialized_defaults` for omitted defaulted keys on every
// known data form, and surfaces `default_eval_failed` at .validation
// phase when an expression default fails to evaluate.
// ---------------------------------------------------------------------------

fn firstDataForm(r: *const Host.HostResult) ?Ast.NodeIndex {
    for (r.data_forest) |idx| {
        if (r.tree.tagOf(idx) == .form) return idx;
    }
    return null;
}

test "default materialization: literal default lands on the overlay for an omitted key" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name p :version "1.0.0"
        \\  (form :name scene
        \\    (key :name fps :type number :default 60)))
        \\(scene)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    try std.testing.expect(!r.hasErrors());

    const form_idx = firstDataForm(&r) orelse return error.TestNoDataForm;
    const entry = r.materialized_defaults.defaultFor(form_idx, "fps") orelse
        return error.TestMissingDefaultEntry;
    try std.testing.expectEqual(@as(f64, 60), entry.value.toF64().?);
    try std.testing.expectEqual(sjon.MaterializedDefaults.Origin.literal_default, entry.origin);
}

test "default materialization: explicit author kvpair suppresses the overlay entry" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name p :version "1.0.0"
        \\  (form :name scene
        \\    (key :name fps :type number :default 60)))
        \\(scene :fps 30)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    try std.testing.expect(!r.hasErrors());

    const form_idx = firstDataForm(&r) orelse return error.TestNoDataForm;
    try std.testing.expect(r.materialized_defaults.defaultFor(form_idx, "fps") == null);
}

test "default materialization: expression default whose func has no impl emits default_eval_failed at .validation" {
    const a = std.testing.allocator;
    // `nope` is a declared expr-func with no `:impl` — aggregate phase
    // is happy (the result type matches the key type) but runtime
    // evaluation of `(nope)` fails, which is exactly the
    // `default_eval_failed` path.
    const src: [:0]const u8 =
        \\(plugin :name p :version "1.0.0"
        \\  (expr-func :name nope :arity (fixed 0) :result number)
        \\  (form :name scene
        \\    (key :name fps :type number :default (nope))))
        \\(scene)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    var saw: bool = false;
    for (r.diagnostics) |d| {
        if (d.severity == .err and d.phase == .validation and
            d.code == .default_eval_failed)
        {
            saw = true;
        }
    }
    try std.testing.expect(saw);

    const form_idx = firstDataForm(&r) orelse return error.TestNoDataForm;
    // Failed evaluation contributes no overlay entry — the negative
    // cache suppresses both the entry and any duplicate diagnostic
    // emission on repeated instances.
    try std.testing.expect(r.materialized_defaults.defaultFor(form_idx, "fps") == null);
}

test "default materialization: failed expression default fires once across many form instances" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name p :version "1.0.0"
        \\  (expr-func :name nope :arity (fixed 0) :result number)
        \\  (form :name scene
        \\    (key :name fps :type number :default (nope))))
        \\(scene)
        \\(scene)
        \\(scene)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    var fail_count: usize = 0;
    for (r.diagnostics) |d| {
        if (d.code == .default_eval_failed) fail_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), fail_count);
}

test "phase-reorder regression guard: validator diags precede materializer diags within .validation phase" {
    const a = std.testing.allocator;
    // Two .validation-phase emissions on the same document: the validator
    // sees `:radius "huh"` and emits `wrong_underlying`; the materializer
    // sees the omitted `:fps (nope)` default and emits `default_eval_failed`.
    // Validator diagnostic must come first — that's the pre-reorder order
    // the conformance corpus is pinned to.
    const src: [:0]const u8 =
        \\(plugin :name p :version "1.0.0"
        \\  (expr-func :name nope :arity (fixed 0) :result number)
        \\  (form :name scene
        \\    (key :name fps :type number :default (nope))
        \\    (key :name radius :type number)))
        \\(scene :radius "huh")
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    var validator_pos: ?usize = null;
    var materializer_pos: ?usize = null;
    for (r.diagnostics, 0..) |d, i| {
        if (d.phase != .validation) continue;
        if (d.code == .wrong_underlying and validator_pos == null) validator_pos = i;
        if (d.code == .default_eval_failed and materializer_pos == null) materializer_pos = i;
    }
    try std.testing.expect(validator_pos != null);
    try std.testing.expect(materializer_pos != null);
    try std.testing.expect(validator_pos.? < materializer_pos.?);
}

// ---------------------------------------------------------------------------
// JSON exposure — `wasm_host_json.writeHostResult` emits a
// `materializedDefaults` array so cross-host consumers (Web, Rust) can
// read effective values without re-running materialization.
// ---------------------------------------------------------------------------

const wasm_host_json = @import("wasm_host_json.zig");

fn parseMaterializedField(a: std.mem.Allocator, json_text: []const u8) !std.json.Parsed(std.json.Value) {
    return try std.json.parseFromSlice(std.json.Value, a, json_text, .{});
}

// JSON numbers come back as `.integer` for whole-valued inputs (e.g. `60`)
// and `.float` for fractional inputs. Pull either arm uniformly.
fn jsonNumber(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => unreachable,
    };
}

test "writeHostResult JSON: literal default emits one entry with origin=literal_default" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name p :version "1.0.0"
        \\  (form :name scene
        \\    (key :name fps :type number :default 60)))
        \\(scene)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    const json_text = try wasm_host_json.writeHostResult(a, r);
    defer a.free(json_text);

    var parsed = try parseMaterializedField(a, json_text);
    defer parsed.deinit();

    const obj = parsed.value.object;
    const arr = obj.get("materializedDefaults").?.array;
    try std.testing.expectEqual(@as(usize, 1), arr.items.len);

    const entry = arr.items[0].object;
    const path = entry.get("path").?.array;
    try std.testing.expectEqual(@as(usize, 2), path.items.len);
    try std.testing.expectEqualStrings("scene", path.items[0].string);
    try std.testing.expectEqualStrings("fps", path.items[1].string);
    try std.testing.expectEqualStrings("fps", entry.get("key").?.string);
    try std.testing.expectEqualStrings("literal_default", entry.get("origin").?.string);
    try std.testing.expectEqual(@as(f64, 60), jsonNumber(entry.get("value").?));
}

test "writeHostResult JSON: expression default emits origin=expression_default" {
    const a = std.testing.allocator;
    // `(if ...)` is a special form dispatched by the evaluator before
    // any schema lookup, so it materializes without needing `core` to
    // be loaded into the document's schema.
    const src: [:0]const u8 =
        \\(plugin :name p :version "1.0.0"
        \\  (form :name scene
        \\    (key :name fps :type number :default (if true 60 0))))
        \\(scene)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    const json_text = try wasm_host_json.writeHostResult(a, r);
    defer a.free(json_text);

    var parsed = try parseMaterializedField(a, json_text);
    defer parsed.deinit();

    const arr = parsed.value.object.get("materializedDefaults").?.array;
    try std.testing.expectEqual(@as(usize, 1), arr.items.len);
    const entry = arr.items[0].object;
    try std.testing.expectEqualStrings("expression_default", entry.get("origin").?.string);
    try std.testing.expectEqual(@as(f64, 60), jsonNumber(entry.get("value").?));
}

test "writeHostResult JSON: explicit author kvpair suppresses overlay entry" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name p :version "1.0.0"
        \\  (form :name scene
        \\    (key :name fps :type number :default 60)))
        \\(scene :fps 30)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    const json_text = try wasm_host_json.writeHostResult(a, r);
    defer a.free(json_text);

    var parsed = try parseMaterializedField(a, json_text);
    defer parsed.deinit();

    const arr = parsed.value.object.get("materializedDefaults").?.array;
    try std.testing.expectEqual(@as(usize, 0), arr.items.len);
}

test "writeHostResult JSON: failed expression default yields no entry" {
    const a = std.testing.allocator;
    // `(nope)` has no `:impl` — runtime materialization fails and the
    // negative-cache path emits one `default_eval_failed` diagnostic
    // and zero overlay entries.
    const src: [:0]const u8 =
        \\(plugin :name p :version "1.0.0"
        \\  (expr-func :name nope :arity (fixed 0) :result number)
        \\  (form :name scene
        \\    (key :name fps :type number :default (nope))))
        \\(scene)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    const json_text = try wasm_host_json.writeHostResult(a, r);
    defer a.free(json_text);

    var parsed = try parseMaterializedField(a, json_text);
    defer parsed.deinit();

    const arr = parsed.value.object.get("materializedDefaults").?.array;
    try std.testing.expectEqual(@as(usize, 0), arr.items.len);
}

test "writeHostResult JSON: evaluatedResults field is always present" {
    const a = std.testing.allocator;
    // No expr-funcs evaluated → field is present but empty. Web + Rust
    // decoders can therefore unconditionally read the array.
    var r = try Host.validateDocument(a, SRC_CLEAN_INLINE, .{});
    defer r.deinit();

    const json_text = try wasm_host_json.writeHostResult(a, r);
    defer a.free(json_text);

    var parsed = try parseMaterializedField(a, json_text);
    defer parsed.deinit();

    const arr = parsed.value.object.get("evaluatedResults").?.array;
    try std.testing.expectEqual(@as(usize, 0), arr.items.len);
}

// -- identities serialization (P5 Task 3) ------------------------------------
//
// The five tests below parse the whole payload with `std.json` and read
// the `identities` array the way the Web/Rust hosts will: named fields,
// structural keys, no internal state. Fixtures and the `ScopeWant` key
// helper are the P5 Task 2 ones further down this file.

/// True when a parsed `scope` JSON value encodes exactly the wanted
/// outermost-first `{registry, symbol}` prefix chain.
fn jsonScopePrefixMatches(scope_val: std.json.Value, want: []const ScopeWant) bool {
    if (scope_val != .array) return false;
    const items = scope_val.array.items;
    if (items.len != want.len) return false;
    for (items, want) |got, w| {
        if (got != .object) return false;
        const o = got.object;
        const reg = o.get("registry") orelse return false;
        const sym = o.get("symbol") orelse return false;
        if (reg != .string or !std.mem.eql(u8, reg.string, w.registry)) return false;
        if (sym != .string or !std.mem.eql(u8, sym.string, w.symbol)) return false;
    }
    return true;
}

/// Find one parsed identity row by its structural key. Null when the
/// key is absent — the consumer's "not found".
fn findJsonIdentity(
    rows: std.json.Value,
    registry: []const u8,
    scope: []const ScopeWant,
    symbol: []const u8,
) ?std.json.Value {
    for (rows.array.items) |row| {
        const o = row.object;
        const reg = o.get("registry") orelse continue;
        const sym = o.get("symbol") orelse continue;
        if (reg != .string or !std.mem.eql(u8, reg.string, registry)) continue;
        if (sym != .string or !std.mem.eql(u8, sym.string, symbol)) continue;
        if (!jsonScopePrefixMatches(o.get("scope") orelse continue, scope)) continue;
        return row;
    }
    return null;
}

test "writeHostResult JSON: identities is always present" {
    const a = std.testing.allocator;
    // Schema-free empty document: nothing qualifies, so the field is an
    // empty array — never absent, which would make "no identities"
    // indistinguishable from "this host predates identities".
    var r = try Host.validateDocument(a, "", .{});
    defer r.deinit();

    const json_text = try wasm_host_json.writeHostResult(a, r);
    defer a.free(json_text);

    var parsed = try parseMaterializedField(a, json_text);
    defer parsed.deinit();

    try std.testing.expect(parsed.value.object.get("identities") != null);
    const arr = parsed.value.object.get("identities").?.array;
    try std.testing.expectEqual(@as(usize, 0), arr.items.len);
}

test "writeHostResult JSON: resolved identity emits stable key and action address" {
    const a = std.testing.allocator;
    // One custom `:name-key id` fixture: a root target, a keyword child,
    // and a vector element — root path, string step, integer steps.
    const src: [:0]const u8 = IDENTITY_ID_MANIFEST ++
        \\(kernel :id flow)
        \\(wrap :kw (kernel :id kwchild) [9 (kernel :id vecchild)])
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);

    const json_text = try wasm_host_json.writeHostResult(a, r);
    defer a.free(json_text);

    var parsed = try parseMaterializedField(a, json_text);
    defer parsed.deinit();

    const arr = parsed.value.object.get("identities").?.array;
    try std.testing.expectEqual(@as(usize, 3), arr.items.len);

    const flow_root = try rootIndexByNameValue(&r, "id", "flow");
    const wrap_root = try rootIndexOf(&r, "wrap");

    // Root target: document scope, empty path.
    const flow = findJsonIdentity(parsed.value.object.get("identities").?, "probe/kernel", &.{}, "flow").?;
    {
        const o = flow.object;
        try std.testing.expectEqualStrings("probe/kernel", o.get("registry").?.string);
        try std.testing.expectEqual(@as(usize, 0), o.get("scope").?.array.items.len);
        try std.testing.expectEqualStrings("resolved", o.get("status").?.string);
        const addr = o.get("address").?.object;
        try std.testing.expectEqual(@as(i64, flow_root), addr.get("root").?.integer);
        try std.testing.expectEqual(@as(usize, 0), addr.get("path").?.array.items.len);
    }

    // Keyword child: one string path step.
    const kw = findJsonIdentity(parsed.value.object.get("identities").?, "probe/kernel", &.{}, "kwchild").?;
    {
        const addr = kw.object.get("address").?.object;
        try std.testing.expectEqual(@as(i64, wrap_root), addr.get("root").?.integer);
        const path = addr.get("path").?.array.items;
        try std.testing.expectEqual(@as(usize, 1), path.len);
        try std.testing.expect(path[0] == .string);
        try std.testing.expectEqualStrings("kw", path[0].string);
    }

    // Vector element: integer path steps only.
    const vec = findJsonIdentity(parsed.value.object.get("identities").?, "probe/kernel", &.{}, "vecchild").?;
    {
        const addr = vec.object.get("address").?.object;
        try std.testing.expectEqual(@as(i64, wrap_root), addr.get("root").?.integer);
        const path = addr.get("path").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), path.len);
        try std.testing.expect(path[0] == .integer);
        try std.testing.expectEqual(@as(i64, 0), path[0].integer);
        try std.testing.expect(path[1] == .integer);
        try std.testing.expectEqual(@as(i64, 1), path[1].integer);
    }

    // The row is exactly the five public fields — no internal state
    // leaks into the wire shape.
    for ([_][]const u8{ "registry", "scope", "symbol", "status", "address" }) |field| {
        try std.testing.expect(flow.object.get(field) != null);
    }
    try std.testing.expectEqual(@as(usize, 5), flow.object.count());
    for ([_][]const u8{ "ScopeId", "tree_idx", "node_idx", "name_key" }) |leak| {
        try std.testing.expect(std.mem.indexOf(u8, json_text, leak) == null);
    }
}

test "writeHostResult JSON: ambiguous identity has null address" {
    const a = std.testing.allocator;
    // Two-site duplicate: first-wins cross-ref lookup still reports its
    // pre-existing diagnostic, and the single public row is ambiguous
    // with a literal null address — no fallback position.
    const src: [:0]const u8 = IDENTITY_NAME_MANIFEST ++
        \\(kernel :name flow)
        \\(kernel :name flow)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    const json_text = try wasm_host_json.writeHostResult(a, r);
    defer a.free(json_text);

    var parsed = try parseMaterializedField(a, json_text);
    defer parsed.deinit();

    const arr = parsed.value.object.get("identities").?.array;
    try std.testing.expectEqual(@as(usize, 1), arr.items.len);

    const row = findJsonIdentity(parsed.value.object.get("identities").?, "probe/kernel", &.{}, "flow").?;
    const o = row.object;
    try std.testing.expectEqualStrings("probe/kernel", o.get("registry").?.string);
    try std.testing.expectEqualStrings("ambiguous", o.get("status").?.string);
    try std.testing.expect(o.get("address") != null);
    try std.testing.expect(o.get("address").? == .null);

    // The pre-existing duplicate report is intact on the wire.
    var dup_count: usize = 0;
    for (parsed.value.object.get("diagnostics").?.array.items) |d| {
        const code = d.object.get("code").?.string;
        if (std.mem.eql(u8, code, "duplicate_cross_ref_target")) dup_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), dup_count);
}

test "writeHostResult JSON: lexical scope is a stable prefix array" {
    const a = std.testing.allocator;
    // Nested scopes stack outermost-first as `{registry, symbol}`
    // objects — never a ScopeId/AST-offset integer encoding.
    const src: [:0]const u8 = IDENTITY_SCOPE_MANIFEST ++
        \\(piece :title outer (piece :title inner (phrase :name p0)))
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);

    const json_text = try wasm_host_json.writeHostResult(a, r);
    defer a.free(json_text);

    var parsed = try parseMaterializedField(a, json_text);
    defer parsed.deinit();

    const nested = [_]ScopeWant{
        .{ .registry = "music/piece", .symbol = "outer" },
        .{ .registry = "music/piece", .symbol = "inner" },
    };
    const outer_scope = [_]ScopeWant{.{ .registry = "music/piece", .symbol = "outer" }};
    const rows = parsed.value.object.get("identities").?;
    try std.testing.expectEqual(@as(usize, 3), rows.array.items.len);

    const p0 = findJsonIdentity(rows, "music/phrase", &nested, "p0").?;
    const scope = p0.object.get("scope").?.array.items;
    try std.testing.expectEqual(@as(usize, 2), scope.len);
    for (scope, 0..) |link, i| {
        // Each prefix is an object with exactly the two key fields —
        // an integer (ScopeId/offset) encoding fails here.
        try std.testing.expect(link == .object);
        try std.testing.expectEqual(@as(usize, 2), link.object.count());
        const reg = link.object.get("registry").?;
        const sym = link.object.get("symbol").?;
        try std.testing.expect(reg == .string);
        try std.testing.expect(sym == .string);
        try std.testing.expectEqualStrings("music/piece", reg.string);
        try std.testing.expectEqualStrings(if (i == 0) "outer" else "inner", sym.string);
    }
    try std.testing.expect(p0.object.get("address") != null);
    try std.testing.expect(p0.object.get("address").? != .null);

    // The inner piece itself carries the one-link outer prefix.
    const inner = findJsonIdentity(rows, "music/piece", &outer_scope, "inner").?;
    try std.testing.expect(jsonScopePrefixMatches(inner.object.get("scope").?, &outer_scope));

    try std.testing.expect(std.mem.indexOf(u8, json_text, "ScopeId") == null);
}

test "writeHostResult JSON: identity strings needing escaping round-trip unchanged" {
    const a = std.testing.allocator;

    // Leg 1 — reachable surface. Symbols draw from a lexer alphabet
    // (`/ # < > & ?` …) whose bytes are all JSON-safe, so the densest
    // punctuation a real document can declare still has to survive the
    // writer byte-for-byte.
    {
        const src: [:0]const u8 = IDENTITY_NAME_MANIFEST ++
            \\(kernel :name a/b#c<d>&e?)
            \\
        ;
        var r = try Host.validateDocument(a, src, .{});
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);

        const json_text = try wasm_host_json.writeHostResult(a, r);
        defer a.free(json_text);

        var parsed = try parseMaterializedField(a, json_text);
        defer parsed.deinit();

        const rows = parsed.value.object.get("identities").?;
        const row = findJsonIdentity(rows, "probe/kernel", &.{}, "a/b#c<d>&e?").?;
        try std.testing.expectEqualStrings("a/b#c<d>&e?", row.object.get("symbol").?.string);
    }

    // Leg 2 — writer-level control. Quotes, backslashes, newlines, and
    // raw control bytes cannot enter a symbol through the lexer, so the
    // escaping contract is pinned by feeding the serializer rows that
    // carry them directly: every value must re-parse to its exact bytes.
    {
        const src: [:0]const u8 = IDENTITY_NAME_MANIFEST ++
            \\(kernel :name clean)
            \\
        ;
        var r = try Host.validateDocument(a, src, .{});
        defer r.deinit();

        const esc_scope = [_]Host.IdentityScope{
            .{ .registry = "esc/pl\"ug", .symbol = "sc\\ope\"1" },
        };
        const esc_path = [_]Edit.Step{ .{ .key = "k\"ey\\9" }, .{ .index = 3 } };
        const esc_rows = [_]Host.IdentityRow{
            .{
                .registry = "esc/pl\"ug",
                .scope = &esc_scope,
                .symbol = "sym\"bol\\two\n",
                .status = .resolved,
                .address = .{ .root = 0, .path = &esc_path },
            },
            .{
                .registry = "esc/pl\x01ug",
                .scope = &.{},
                .symbol = "ctl",
                .status = .ambiguous,
                .address = null,
            },
        };
        var doctored = r;
        doctored.identities = &esc_rows;
        const json_text = try wasm_host_json.writeHostResult(a, doctored);
        defer a.free(json_text);

        // The escapes are really emitted (not raw bytes that happen to
        // parse): `\"`, `\\`, `\n`, and `\u00XX` all appear.
        for ([_][]const u8{ "\\\"", "\\\\", "\\n", "\\u0001" }) |esc| {
            try std.testing.expect(std.mem.indexOf(u8, json_text, esc) != null);
        }

        var parsed = try parseMaterializedField(a, json_text);
        defer parsed.deinit();

        const rows = parsed.value.object.get("identities").?;
        try std.testing.expectEqual(@as(usize, 2), rows.array.items.len);

        const resolved_scope = [_]ScopeWant{.{ .registry = "esc/pl\"ug", .symbol = "sc\\ope\"1" }};
        const row = findJsonIdentity(rows, "esc/pl\"ug", &resolved_scope, "sym\"bol\\two\n").?;
        try std.testing.expectEqualStrings("sym\"bol\\two\n", row.object.get("symbol").?.string);
        const addr = row.object.get("address").?.object;
        const path = addr.get("path").?.array.items;
        try std.testing.expectEqual(@as(usize, 2), path.len);
        try std.testing.expect(path[0] == .string);
        try std.testing.expectEqualStrings("k\"ey\\9", path[0].string);
        try std.testing.expect(path[1] == .integer);
        try std.testing.expectEqual(@as(i64, 3), path[1].integer);

        const ctl = findJsonIdentity(rows, "esc/pl\x01ug", &.{}, "ctl").?;
        try std.testing.expectEqualStrings("esc/pl\x01ug", ctl.object.get("registry").?.string);
        try std.testing.expect(ctl.object.get("address").? == .null);
    }
}

// ---------------------------------------------------------------------------
// D8-lowering-runtime — end-to-end through Host.validateDocument.
// ---------------------------------------------------------------------------

test "D8-lowering: registry=null leaves the pipeline byte-identical" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (form :name sugar :open true
        \\    :lowering (lowering :hook test/identity-v1 :produces [sugar-normal]))
        \\  (form :name sugar-normal :open true))
        \\(sugar :a 1)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    try std.testing.expect(r.lowered_tree == null);
    try std.testing.expectEqual(@as(usize, 0), r.lowering_provenance.entries.len);
    try std.testing.expectEqual(@as(usize, 0), r.lowering_stages.len);

    var saw_any_lowering_diag = false;
    for (r.diagnostics) |d| {
        if (d.phase == .lowering) saw_any_lowering_diag = true;
    }
    try std.testing.expect(!saw_any_lowering_diag);
}

test "D8-lowering: registry with test/identity-v1 builds a lowered tree" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    const src: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (form :name sugar :open true
        \\    :lowering (lowering :hook test/identity-v1 :produces [sugar-normal]))
        \\  (form :name sugar-normal :open true))
        \\(sugar :a 1)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();

    for (r.diagnostics) |d| {
        if (d.severity != .err) continue;
        std.debug.print("\nunexpected err: phase={s} code={s}\n", .{ @tagName(d.phase), @tagName(d.code) });
    }
    try std.testing.expect(!r.hasErrors());

    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    try std.testing.expectEqual(@as(usize, 1), lt.root.len);
    const hdr = lt.formHeader(lt.root[0]);
    try std.testing.expectEqualStrings("sugar-normal", hdr.head);

    try std.testing.expectEqual(@as(usize, 1), r.lowering_provenance.entries.len);
    const prov = r.lowering_provenance.entries[0];
    try std.testing.expectEqualStrings("test/identity-v1", prov.hook_id);
    // Source form is the first data-form root (after the plugin decl).
    try std.testing.expect(prov.source_form_idx.isValid());
}

// v2 lowered-tree overlay: a hook emits a form that omits a key whose
// KeySpec carries a `:default`, so the default materializes on the
// *lowered* tree's overlay — keyed on the lowered NodeIndex, which the
// source overlay (source-index space) can never match. Pins the
// before/after contract a downstream host (PNGine) depends on: pairing
// `lowered_tree` with the new overlay resolves the default; pairing it
// with an empty overlay (the prior behavior) returns null.
test "D8-lowering: lowered_materialized_defaults resolves a default on a hook-emitted form" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    // `sugar` declares no keys, so identity-v1 emits a bare `(sugar-normal)`.
    // `sugar-normal`'s `:kind` is defaulted + optional, so the lowered-tree
    // overlay materializes `kind = normal` on the emitted form.
    const src: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (form :name sugar :open true
        \\    :lowering (lowering :hook test/identity-v1 :produces [sugar-normal]))
        \\  (form :name sugar-normal :open true
        \\    (key :name kind :type symbol :default normal :optional true)))
        \\(sugar)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());

    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    try std.testing.expectEqual(@as(usize, 1), lt.root.len);
    const lform = lt.root[0];

    // (a) The overlay carries the entry, keyed on the lowered form node.
    const entry = r.lowered_materialized_defaults.defaultFor(lform, "kind") orelse
        return error.TestMissingLoweredDefault;
    // `:default normal` is a symbol literal → `Expr.Value.keyword`.
    try std.testing.expectEqualStrings("normal", entry.value.keyword);

    // (b) EffectiveView over (lowered_tree, NEW overlay) resolves the default…
    const ev_new = sjon.EffectiveView.EffectiveView.init(&lt, &r.lowered_materialized_defaults);
    try std.testing.expect(ev_new.getEffectiveValue(lform, "kind") != null);

    // …while the prior empty-overlay pairing returns null (the dead-default bug).
    const empty: sjon.MaterializedDefaults.MaterializedDefaults = .{};
    const ev_old = sjon.EffectiveView.EffectiveView.init(&lt, &empty);
    try std.testing.expect(ev_old.getEffectiveValue(lform, "kind") == null);
}

// Negative space: no lowering registry → nothing lowers, so `lowered_tree`
// stays null and the lowered overlay is empty/default (`.{}`). The *source*
// overlay still materializes the `:default`; the lowered one does not exist.
test "D8-lowering: no lowering yields an empty lowered_materialized_defaults" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name p :version "1.0.0"
        \\  (form :name scene
        \\    (key :name fps :type number :default 60 :optional true)))
        \\(scene)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    try std.testing.expect(r.lowered_tree == null);
    try std.testing.expectEqual(@as(usize, 0), r.lowered_materialized_defaults.entries.len);
}

// Multi-stage: the returned overlay must reflect the *terminal* layer and
// survive the freeing of intermediate layer trees. `a` → `a-normal` →
// `a-normal-normal` chains because identity-v1 emits `<head>-normal`. Only
// the terminal `a-normal-normal` declares the defaulted `:tag`; neither `a`
// nor `a-normal` does, so a materialized `tag = leaf` can come *only* from
// the last layer's overlay — proving `stage_mats.items[last]` is selected
// (not an intermediate) and that its host-arena entries outlive the
// `for (stage_trees.items[0..last]) lt.deinit()` sweep.
test "D8-lowering: lowered_materialized_defaults reflects the terminal layer across stages" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    const src: [:0]const u8 =
        \\(plugin :name stage :version "1.0.0"
        \\  (form :name a :open true
        \\    :lowering (lowering :hook test/identity-v1 :produces [a-normal]))
        \\  (form :name a-normal :open true
        \\    :lowering (lowering :hook test/identity-v1 :produces [a-normal-normal]))
        \\  (form :name a-normal-normal :open true
        \\    (key :name tag :type symbol :default leaf :optional true)))
        \\(a)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());

    // Terminal layer is `a-normal-normal`, not the intermediate `a-normal`.
    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    try std.testing.expectEqual(@as(usize, 1), lt.root.len);
    const lform = lt.root[0];
    try std.testing.expectEqualStrings("a-normal-normal", lt.formHeader(lform).head);

    // Exactly the terminal default — intermediate layers contribute none.
    try std.testing.expectEqual(@as(usize, 1), r.lowered_materialized_defaults.entries.len);
    const entry = r.lowered_materialized_defaults.defaultFor(lform, "tag") orelse
        return error.TestMissingLoweredDefault;
    try std.testing.expectEqualStrings("leaf", entry.value.keyword);

    const ev = sjon.EffectiveView.EffectiveView.init(&lt, &r.lowered_materialized_defaults);
    const eff = ev.getEffectiveValue(lform, "tag") orelse return error.TestNoEffectiveValue;
    try std.testing.expect(std.meta.activeTag(eff) == .default);
}

// ---------------------------------------------------------------------------
// Staging layers in the result (ask 16). `HostResult.lowering_stages` holds
// one entry per pass, in layer order, and owns every lowered tree; the three
// single-layer fields alias its last element. The property these pin, and the
// one the old API could not state, is that **each layer's provenance resolves
// in the tree that layer ran over** — `HostResult.tree` for layer 0, the
// previous stage's tree for every layer after it.
//
// `test/identity-v1` emits `<head>-normal`, so a manifest that declares
// `outer -> outer-normal -> outer-normal-normal` lowers once per arrow.
// ---------------------------------------------------------------------------

/// Build the ask's staging document: `n` lowerable forms chained through
/// identity-v1, terminated by one that does not lower. `n == 1` is the
/// single-layer control.
fn stagingChainSource(a: std.mem.Allocator, buf: *std.ArrayList(u8), layers: usize) ![:0]const u8 {
    try buf.appendSlice(a, "(plugin :name stage :version \"1.0.0\"\n");
    var i: usize = 0;
    while (i <= layers) : (i += 1) {
        try buf.appendSlice(a, "  (form :name ");
        try appendChainName(a, buf, i);
        if (i < layers) {
            try buf.appendSlice(a, " :open true :lowering (lowering :hook test/identity-v1 :produces [");
            try appendChainName(a, buf, i + 1);
            try buf.appendSlice(a, "]))\n");
        } else {
            try buf.appendSlice(a, " :open true)\n");
        }
    }
    try buf.appendSlice(a, ")\n(s)\n");
    try buf.append(a, 0);
    return buf.items[0 .. buf.items.len - 1 :0];
}

/// Every stage's provenance names a form that resolves — as a form, with the
/// head the chain says — in the tree that stage ran over. Layer 0 reads
/// against `r.tree`; layer `i` against `lowering_stages[i-1].tree`.
fn expectChainResolvesPerLayer(r: *const Host.HostResult, layers: usize) !void {
    try std.testing.expectEqual(layers, r.lowering_stages.len);
    for (r.lowering_stages, 0..) |stage, i| {
        try std.testing.expectEqual(@as(usize, 1), stage.provenance.entries.len);
        const entry = stage.provenance.entries[0];
        try std.testing.expectEqualStrings("test/identity-v1", entry.hook_id);

        const source_tree: *const Ast.Tree = if (i == 0)
            &r.tree
        else
            &r.lowering_stages[i - 1].tree;

        // The hop's source resolves in its own layer's tree…
        try std.testing.expect(source_tree.tagOf(entry.source_form_idx) == .form);
        var expect_src: std.ArrayList(u8) = .empty;
        defer expect_src.deinit(std.testing.allocator);
        try appendChainName(std.testing.allocator, &expect_src, i);
        try std.testing.expectEqualStrings(
            expect_src.items,
            source_tree.formHeader(entry.source_form_idx).head,
        );

        // …and its lowered form resolves in this layer's.
        try std.testing.expect(stage.tree.tagOf(entry.lowered_form_idx) == .form);
        var expect_lowered: std.ArrayList(u8) = .empty;
        defer expect_lowered.deinit(std.testing.allocator);
        try appendChainName(std.testing.allocator, &expect_lowered, i + 1);
        try std.testing.expectEqualStrings(
            expect_lowered.items,
            stage.tree.formHeader(entry.lowered_form_idx).head,
        );
    }
}

test "D8-staging: one layer is one stage, and the terminal fields alias it" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    const src = try stagingChainSource(a, &buf, 1);

    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());

    try expectChainResolvesPerLayer(&r, 1);

    // The single-layer contract, unchanged: `lowered_tree` and friends are
    // the terminal stage. Identity is the arena-allocated `root` slice —
    // the alias is a copy of the struct, not a second tree.
    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    const terminal = r.lowering_stages[0];
    try std.testing.expectEqual(terminal.tree.root.ptr, lt.root.ptr);
    try std.testing.expectEqual(
        terminal.provenance.entries.ptr,
        r.lowering_provenance.entries.ptr,
    );
    try std.testing.expectEqual(
        terminal.materialized.entries.ptr,
        r.lowered_materialized_defaults.entries.ptr,
    );

    // At one layer the old reading was right, and stays right: the terminal
    // table's `source_form_idx` does index `r.tree`.
    try std.testing.expectEqualStrings(
        "s",
        r.tree.formHeader(r.lowering_provenance.entries[0].source_form_idx).head,
    );
}

// ---------------------------------------------------------------------------
// The staging bound on `resolveRef` (ask 18). A hook resolves against **this
// layer's input forest**, so a target the author wrote resolves and a target
// a sibling emits *in the same layer* does not — the latter appears in layer
// 1's tree, which layer 0's hook cannot see.
//
// One manifest, one hook, two documents that differ only in where the target
// comes from. `test/resolve-ref-v1` reports what it got as `(resolved :count
// …)`: the neighbour's count on a hit, `-1` on a miss.
// ---------------------------------------------------------------------------

const RESOLVE_REF_MANIFEST =
    \\(plugin :name refs :version "1.0.0"
    \\  (value-kind :name producer-ref :underlying symbol
    \\    :cross-ref (cross-ref :target carrier-normal))
    \\  (form :name carrier
    \\    :lowering (lowering :hook test/identity-v1 :produces [carrier-normal])
    \\    (key :name name :type symbol)
    \\    (key :name count :type number))
    \\  (form :name carrier-normal
    \\    (key :name name :type symbol)
    \\    (key :name count :type number))
    \\  (form :name consumer
    \\    :lowering (lowering :hook test/resolve-ref-v1 :produces [resolved])
    \\    (key :name from :type producer-ref))
    \\  (form :name resolved
    \\    (key :name count :type number)))
;

/// The `:count` on the single `(resolved …)` form the consumer's hook
/// emitted, found in the terminal lowered tree.
fn resolvedCount(r: anytype) !f64 {
    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    for (lt.root) |idx| {
        const hdr = lt.formHeader(idx);
        if (!std.mem.eql(u8, hdr.head, "resolved")) continue;
        for (hdr.children) |ch| {
            if (lt.tagOf(ch) != .kvpair) continue;
            const kv = lt.kvpairHeader(ch);
            if (std.mem.eql(u8, kv.key, "count")) return lt.numberOf(kv.value);
        }
    }
    return error.TestNoResolvedForm;
}

fn runResolveRefDocument(a: std.mem.Allocator, src: [:0]const u8) !f64 {
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);
    try registry.register(a, Lowering_test_hooks.test_resolve_ref_v1);

    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());
    return resolvedCount(r);
}

test "resolveRef: a target the author wrote resolves in layer 0" {
    const a = std.testing.allocator;
    const src: [:0]const u8 = RESOLVE_REF_MANIFEST ++
        \\
        \\(carrier-normal :name here :count 7)
        \\(consumer :from here)
        \\
    ;
    try std.testing.expectEqual(@as(f64, 7), try runResolveRefDocument(a, src));
}

test "resolveRef: a target a sibling emits in the same layer is not visible" {
    const a = std.testing.allocator;
    // `(carrier :name later …)` lowers to `(carrier-normal :name later …)` in
    // this very layer, so the name exists in layer 1's tree and nowhere in
    // layer 0's. The hook is the same one that answered 7 above.
    const src: [:0]const u8 = RESOLVE_REF_MANIFEST ++
        \\
        \\(carrier :name later :count 42)
        \\(consumer :from later)
        \\
    ;
    try std.testing.expectEqual(@as(f64, -1), try runResolveRefDocument(a, src));

    // And it is a miss, not an error: the final-document forest pass sees the
    // emitted `(carrier-normal :name later …)` beside the lowered consumer, so
    // nothing anywhere reports the name as unresolved.
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);
    try registry.register(a, Lowering_test_hooks.test_resolve_ref_v1);
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    for (r.diagnostics) |d| try std.testing.expect(d.code != .not_cross_ref);
}

test "D8-staging: two layers keep both, each provenance resolving in its own tree" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    const src = try stagingChainSource(a, &buf, 2);

    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());

    try expectChainResolvesPerLayer(&r, 2);

    // The terminal alias still names the last layer.
    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    try std.testing.expectEqual(r.lowering_stages[1].tree.root.ptr, lt.root.ptr);
    try std.testing.expectEqualStrings("s-normal-normal", lt.formHeader(lt.root[0]).head);

    // The hazard the doc comment names, pinned as behaviour: the terminal
    // table's `source_form_idx` indexes stage 0's tree, where it is the
    // intermediate `(s-normal)` — not anything in `r.tree`.
    const terminal_entry = r.lowering_provenance.entries[0];
    try std.testing.expectEqualStrings(
        "s-normal",
        r.lowering_stages[0].tree.formHeader(terminal_entry.source_form_idx).head,
    );
}

test "D8-staging: three layers keep three" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    const src = try stagingChainSource(a, &buf, 3);

    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());

    try expectChainResolvesPerLayer(&r, 3);
    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    try std.testing.expectEqualStrings(
        "s-normal-normal-normal",
        lt.formHeader(lt.root[0]).head,
    );
}

// ---------------------------------------------------------------------------
// Field-level provenance through the stages (ask 35). Hook A emits a
// `glyph` whose `:geometry` cites two authored fields and whose `:capacity`
// is explicitly synthetic; hook B lowers `glyph` to `draw`, citing nodes of
// layer 0's output tree (its own input tree). The chain pairs each hop with
// both trees, and each entry's field origins answer against the tree that
// hop's source side names.
// ---------------------------------------------------------------------------

fn lowerFieldTextToGlyph(
    arena: std.mem.Allocator,
    input: *const Lowering.LoweringInput,
    out: *Lowering.LoweringOutput,
) Lowering.LoweringError!void {
    const text = (try input.symbol("string")) orelse return error.HookFailed;
    const font = (try input.symbol("font")) orelse return error.HookFailed;
    const string_node = (try input.subtree("string")) orelse return error.HookFailed;
    const font_node = (try input.subtree("font")) orelse return error.HookFailed;
    const size = (try input.number("size")) orelse return error.HookFailed;
    const tree = input.view.tree;

    var geo_origins: std.ArrayList(Lowering.FieldOrigin) = .empty;
    try geo_origins.append(arena, .{ .authored = .{
        .span = tree.spanOf(string_node),
        .key = try arena.dupe(u8, "string"),
    } });
    try geo_origins.append(arena, .{ .authored = .{
        .span = tree.spanOf(font_node),
        .key = try arena.dupe(u8, "font"),
    } });
    var cap_origins: std.ArrayList(Lowering.FieldOrigin) = .empty;
    try cap_origins.append(arena, .synthetic);

    var kvpairs: std.ArrayList(Lowering.EmittedKvpair) = .empty;
    try kvpairs.append(arena, .{
        .key = try arena.dupe(u8, "geometry"),
        .value = .{ .string = try arena.print("{s}:{s}", .{ text, font }) },
        .origin = try geo_origins.toOwnedSlice(arena),
    });
    try kvpairs.append(arena, .{
        .key = try arena.dupe(u8, "capacity"),
        .value = .{ .number = size },
        .origin = try cap_origins.toOwnedSlice(arena),
    });
    try out.append(arena, .{
        .head = try arena.dupe(u8, "glyph"),
        .kvpairs = try kvpairs.toOwnedSlice(arena),
        .source_form_idx = input.form_idx,
    });
}

fn lowerFieldGlyphToDraw(
    arena: std.mem.Allocator,
    input: *const Lowering.LoweringInput,
    out: *Lowering.LoweringOutput,
) Lowering.LoweringError!void {
    const geometry = (try input.string("geometry")) orelse return error.HookFailed;
    const capacity = (try input.number("capacity")) orelse return error.HookFailed;
    const geometry_node = (try input.subtree("geometry")) orelse return error.HookFailed;
    const capacity_node = (try input.subtree("capacity")) orelse return error.HookFailed;
    const tree = input.view.tree;

    var geo_origins: std.ArrayList(Lowering.FieldOrigin) = .empty;
    try geo_origins.append(arena, .{ .authored = .{
        .span = tree.spanOf(geometry_node),
        .key = try arena.dupe(u8, "geometry"),
    } });
    try geo_origins.append(arena, .{ .authored = .{
        .span = tree.spanOf(capacity_node),
        .key = try arena.dupe(u8, "capacity"),
    } });
    var cap_origins: std.ArrayList(Lowering.FieldOrigin) = .empty;
    try cap_origins.append(arena, .synthetic);

    var kvpairs: std.ArrayList(Lowering.EmittedKvpair) = .empty;
    try kvpairs.append(arena, .{
        .key = try arena.dupe(u8, "geometry"),
        .value = .{ .string = try arena.print("{s}/{d}", .{ geometry, capacity }) },
        .origin = try geo_origins.toOwnedSlice(arena),
    });
    try kvpairs.append(arena, .{
        .key = try arena.dupe(u8, "capacity"),
        .value = .{ .number = capacity },
        .origin = try cap_origins.toOwnedSlice(arena),
    });
    try out.append(arena, .{
        .head = try arena.dupe(u8, "draw"),
        .kvpairs = try kvpairs.toOwnedSlice(arena),
        .source_form_idx = input.form_idx,
    });
}

const field_origin_hooks = struct {
    const text_to_glyph: Lowering.LoweringHook = .{
        .id = "test/text-to-glyph-v1",
        .lower = lowerFieldTextToGlyph,
    };
    const glyph_to_draw: Lowering.LoweringHook = .{
        .id = "test/glyph-to-draw-v1",
        .lower = lowerFieldGlyphToDraw,
    };
};

const FIELD_PROVENANCE_MANIFEST: [:0]const u8 =
    \\(plugin :name fieldgpu :version "1.0.0"
    \\  (form :name text
    \\    (key :name string :type symbol :optional false)
    \\    (key :name font :type symbol :optional false)
    \\    (key :name size :type number :optional true)
    \\    (key :name at :type vector :optional true)
    \\    :lowering (lowering :hook test/text-to-glyph-v1 :produces [glyph]))
    \\  (form :name glyph
    \\    (key :name geometry :type string :optional false)
    \\    (key :name capacity :type number :optional false)
    \\    :lowering (lowering :hook test/glyph-to-draw-v1 :produces [draw]))
    \\  (form :name draw
    \\    (key :name geometry :type string :optional false)
    \\    (key :name capacity :type number :optional false)))
    \\(text :string glyph :font medium :size 12 :at [4 8])
    \\
;

test "D8-staging: field origins ride two layers with one-layer spans" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, field_origin_hooks.text_to_glyph);
    try registry.register(a, field_origin_hooks.glyph_to_draw);

    var r = try Host.validateDocument(a, FIELD_PROVENANCE_MANIFEST, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());
    try std.testing.expectEqual(@as(usize, 2), r.lowering_stages.len);

    const verb = r.data_forest[0];
    const source_string = kvpairValueOf(&r.tree, verb, "string") orelse return error.TestNoSourceString;
    const source_font = kvpairValueOf(&r.tree, verb, "font") orelse return error.TestNoSourceFont;
    const string_span = r.tree.spanOf(source_string);
    const font_span = r.tree.spanOf(source_font);

    // Layer 0 (hook A): glyph fields carry two authored `:geometry`
    // contributors in hook order and synthetic `:capacity`; their spans
    // resolve against layer 0's input tree, the author tree.
    const stage0 = &r.lowering_stages[0];
    const glyph_root = stage0.tree.root[0];
    try std.testing.expectEqualStrings("glyph", stage0.tree.formHeader(glyph_root).head);
    const entry0 = stage0.provenance.lookup(glyph_root) orelse return error.TestNoEntry0;
    try std.testing.expectEqualStrings("test/text-to-glyph-v1", entry0.hook_id);
    try std.testing.expectEqual(verb, entry0.source_form_idx);
    try std.testing.expectEqual(@as(usize, 2), entry0.fields.len);
    try std.testing.expectEqualStrings("geometry", entry0.fields[0].key);
    try std.testing.expectEqual(@as(usize, 2), entry0.fields[0].origins.len);
    try std.testing.expect(std.meta.activeTag(entry0.fields[0].origins[0]) == .authored);
    try std.testing.expect(std.meta.activeTag(entry0.fields[0].origins[1]) == .authored);
    try std.testing.expectEqualStrings("string", entry0.fields[0].origins[0].authored.key.?);
    try std.testing.expectEqual(string_span.start, entry0.fields[0].origins[0].authored.span.start);
    try std.testing.expectEqual(string_span.end, entry0.fields[0].origins[0].authored.span.end);
    try std.testing.expectEqualStrings("font", entry0.fields[0].origins[1].authored.key.?);
    try std.testing.expectEqual(font_span.start, entry0.fields[0].origins[1].authored.span.start);
    try std.testing.expectEqual(font_span.end, entry0.fields[0].origins[1].authored.span.end);
    try std.testing.expectEqualStrings("capacity", entry0.fields[1].key);
    try std.testing.expectEqual(@as(usize, 1), entry0.fields[1].origins.len);
    try std.testing.expect(std.meta.activeTag(entry0.fields[1].origins[0]) == .synthetic);

    // Layer 1 (hook B): draw fields cite nodes of layer 0's output tree —
    // the tree this layer's pass ran over.
    const stage1 = &r.lowering_stages[1];
    const draw_root = stage1.tree.root[0];
    try std.testing.expectEqualStrings("draw", stage1.tree.formHeader(draw_root).head);
    const entry1 = stage1.provenance.lookup(draw_root) orelse return error.TestNoEntry1;
    try std.testing.expectEqualStrings("test/glyph-to-draw-v1", entry1.hook_id);
    try std.testing.expectEqual(glyph_root, entry1.source_form_idx);
    try std.testing.expectEqual(@as(usize, 2), entry1.fields.len);

    const glyph_geometry = kvpairValueOf(&stage0.tree, glyph_root, "geometry") orelse return error.TestNoGlyphGeometry;
    const glyph_capacity = kvpairValueOf(&stage0.tree, glyph_root, "capacity") orelse return error.TestNoGlyphCapacity;
    const glyph_geometry_span = stage0.tree.spanOf(glyph_geometry);
    const glyph_capacity_span = stage0.tree.spanOf(glyph_capacity);

    try std.testing.expectEqualStrings("geometry", entry1.fields[0].key);
    try std.testing.expectEqual(@as(usize, 2), entry1.fields[0].origins.len);
    try std.testing.expectEqualStrings("geometry", entry1.fields[0].origins[0].authored.key.?);
    try std.testing.expectEqual(glyph_geometry_span.start, entry1.fields[0].origins[0].authored.span.start);
    try std.testing.expectEqual(glyph_geometry_span.end, entry1.fields[0].origins[0].authored.span.end);
    try std.testing.expectEqualStrings("capacity", entry1.fields[0].origins[1].authored.key.?);
    try std.testing.expectEqual(glyph_capacity_span.start, entry1.fields[0].origins[1].authored.span.start);
    try std.testing.expectEqual(glyph_capacity_span.end, entry1.fields[0].origins[1].authored.span.end);
    try std.testing.expectEqualStrings("capacity", entry1.fields[1].key);
    try std.testing.expectEqual(@as(usize, 1), entry1.fields[1].origins.len);
    try std.testing.expect(std.meta.activeTag(entry1.fields[1].origins[0]) == .synthetic);

    // The terminal aliases answer the same entry.
    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    try std.testing.expectEqual(draw_root, lt.root[0]);
    const terminal_entry = r.lowering_provenance.lookup(lt.root[0]) orelse return error.TestNoTerminalEntry;
    try std.testing.expectEqual(entry1.fields.ptr, terminal_entry.fields.ptr);

    // The chain pairs each hop with its trees, and each field-origin read
    // resolves against that hop's source tree — never across a hop.
    var buf: [Lowering.MAX_LOWERING_STAGES]Host.Hop = undefined;
    const chain = r.provenanceChain(lt.root[0], &buf);
    try std.testing.expectEqual(@as(usize, 2), chain.len);
    try std.testing.expectEqualStrings("test/text-to-glyph-v1", chain[0].hook_id);
    try std.testing.expectEqual(&r.tree, chain[0].source_tree);
    try std.testing.expectEqual(&stage0.tree, chain[0].lowered_tree);
    try std.testing.expectEqual(verb, chain[0].source_form_idx);
    try std.testing.expectEqual(glyph_root, chain[0].lowered_form_idx);
    try std.testing.expectEqualStrings("test/glyph-to-draw-v1", chain[1].hook_id);
    try std.testing.expectEqual(&stage0.tree, chain[1].source_tree);
    try std.testing.expectEqual(&stage1.tree, chain[1].lowered_tree);
    try std.testing.expectEqual(glyph_root, chain[1].source_form_idx);
    try std.testing.expectEqual(draw_root, chain[1].lowered_form_idx);

    for (chain, 0..) |hop, i| {
        const stage = &r.lowering_stages[i];
        const entry = stage.provenance.lookup(hop.lowered_form_idx) orelse return error.TestNoHopEntry;
        const geometry_entry = entry.fields[0];
        try std.testing.expectEqualStrings("geometry", geometry_entry.key);

        // Every authored contributor's span names a node of this hop's
        // source tree, whatever layer that tree is.
        for (geometry_entry.origins) |origin| {
            try std.testing.expect(std.meta.activeTag(origin) == .authored);
            const source_key = origin.authored.key.?;
            const source_node = kvpairValueOf(hop.source_tree, hop.source_form_idx, source_key) orelse
                return error.TestNoHopSourceNode;
            const source_span = hop.source_tree.spanOf(source_node);
            try std.testing.expectEqual(source_span.start, origin.authored.span.start);
            try std.testing.expectEqual(source_span.end, origin.authored.span.end);
        }
    }
}

// ---------------------------------------------------------------------------
// `provenanceChain` — the walk over `lowering_stages`, source-first. What it
// adds over reading the stage list by hand is that every index arrives paired
// with the tree it indexes, so the "read a `u32` against the wrong tree"
// hazard the single-hop API left open is not reachable through it.
// ---------------------------------------------------------------------------

/// Assert a chain is the identity-hook chain of `layers` hops: hop `i` reads
/// `s` + `i` copies of `-normal` and writes one more, and **every index
/// resolves in the tree its own hop names**.
fn expectIdentityChain(chain: []const Host.Hop, layers: usize) !void {
    const a = std.testing.allocator;
    try std.testing.expectEqual(layers, chain.len);
    for (chain, 0..) |hop, i| {
        try std.testing.expectEqualStrings("test/identity-v1", hop.hook_id);

        var want_source: std.ArrayList(u8) = .empty;
        defer want_source.deinit(a);
        try appendChainName(a, &want_source, i);
        try std.testing.expectEqualStrings(
            want_source.items,
            hop.source_tree.formHeader(hop.source_form_idx).head,
        );

        var want_lowered: std.ArrayList(u8) = .empty;
        defer want_lowered.deinit(a);
        try appendChainName(a, &want_lowered, i + 1);
        try std.testing.expectEqualStrings(
            want_lowered.items,
            hop.lowered_tree.formHeader(hop.lowered_form_idx).head,
        );

        // Consecutive hops meet: this hop's source is the previous hop's
        // emission, in one and the same tree.
        if (i > 0) {
            try std.testing.expectEqual(chain[i - 1].lowered_form_idx, hop.source_form_idx);
            try std.testing.expectEqual(chain[i - 1].lowered_tree, hop.source_tree);
        }
    }
}

test "D8-staging: the provenance chain walks back through every layer" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    var buf: [Lowering.MAX_LOWERING_STAGES]Host.Hop = undefined;

    // One layer: one hop, whose source is the authored `(s)` in `r.tree`.
    {
        var src_buf: std.ArrayList(u8) = .empty;
        defer src_buf.deinit(a);
        const src = try stagingChainSource(a, &src_buf, 1);
        var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
        defer r.deinit();
        try std.testing.expect(!r.hasErrors());

        const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
        const chain = r.provenanceChain(lt.root[0], &buf);
        try expectIdentityChain(chain, 1);
        try std.testing.expectEqual(&r.tree, chain[0].source_tree);
        try std.testing.expectEqual(r.data_forest[0], chain[0].source_form_idx);
    }

    // Two layers: two hops, source-first. Hop 0 starts at the authored
    // bytes, hop 1 ends at the node asked about — the assertion the
    // single-hop API could not make.
    {
        var src_buf: std.ArrayList(u8) = .empty;
        defer src_buf.deinit(a);
        const src = try stagingChainSource(a, &src_buf, 2);
        var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
        defer r.deinit();
        try std.testing.expect(!r.hasErrors());

        const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
        const chain = r.provenanceChain(lt.root[0], &buf);
        try expectIdentityChain(chain, 2);
        try std.testing.expectEqual(&r.tree, chain[0].source_tree);
        try std.testing.expectEqualStrings(
            "s",
            chain[0].source_tree.formHeader(chain[0].source_form_idx).head,
        );
        try std.testing.expectEqual(lt.root[0], chain[1].lowered_form_idx);
    }

    // Three layers: three hops, and the span still chains home.
    {
        var src_buf: std.ArrayList(u8) = .empty;
        defer src_buf.deinit(a);
        const src = try stagingChainSource(a, &src_buf, 3);
        var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
        defer r.deinit();
        try std.testing.expect(!r.hasErrors());

        const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
        const chain = r.provenanceChain(lt.root[0], &buf);
        try expectIdentityChain(chain, 3);

        const authored = r.tree.spanOf(r.data_forest[0]);
        const terminal = lt.spanOf(lt.root[0]);
        try std.testing.expectEqual(authored.start, terminal.start);
        try std.testing.expectEqual(authored.end, terminal.end);
    }
}

test "D8-staging: a form no hook produced has an empty chain" {
    const a = std.testing.allocator;
    var buf: [Lowering.MAX_LOWERING_STAGES]Host.Hop = undefined;

    // Nothing lowered at all: no stages, so no chain and no panic.
    {
        const src: [:0]const u8 =
            \\(plugin :name p :version "1.0.0"
            \\  (form :name scene :open true))
            \\(scene)
            \\
        ;
        var r = try Host.validateDocument(a, src, .{});
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 0), r.lowering_stages.len);
        try std.testing.expectEqual(@as(usize, 0), r.provenanceChain(r.data_forest[0], &buf).len);
    }

    // Lowering ran, but the node asked about is not one of its emissions.
    // `(plain)` never lowers, so its index names no hop — and it is a live
    // index into `r.tree`, which is the shape that used to read as an
    // answer.
    {
        var registry: Lowering.LoweringRegistry = .{};
        defer registry.deinit(a);
        try registry.register(a, Lowering_test_hooks.test_identity_v1);

        const src: [:0]const u8 =
            \\(plugin :name p :version "1.0.0"
            \\  (form :name sugar :open true
            \\    :lowering (lowering :hook test/identity-v1 :produces [sugar-normal]))
            \\  (form :name sugar-normal :open true)
            \\  (form :name plain :open true))
            \\(sugar)
            \\(plain)
            \\
        ;
        var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
        defer r.deinit();
        try std.testing.expect(!r.hasErrors());
        try std.testing.expectEqual(@as(usize, 1), r.lowering_stages.len);

        var plain_idx: ?Ast.NodeIndex = null;
        for (r.data_forest) |idx| {
            if (std.mem.eql(u8, r.tree.formHeader(idx).head, "plain")) plain_idx = idx;
        }
        const plain = plain_idx orelse return error.TestNoPlainForm;
        try std.testing.expectEqual(@as(usize, 0), r.provenanceChain(plain, &buf).len);
    }
}

// A form is terminal per form, not per document: `test/bundle-v1` emits an
// `(asset …)` that lowers again and a `(link …)` that does not, so `link`
// stays a root of layer 0's tree while `lowered_tree` holds only what layer
// 1 produced. The final validated forest includes `link` — it is one of the
// `stage_terminals` the forest pass validates — so a consumer explaining a
// diagnostic on it needs a chain for it, and `provenanceChain` cannot be
// asked: the index it would take is not in the terminal tree's index space.
// `provenanceChainFrom` names the layer instead.
test "D8-staging: a form terminal at an intermediate layer chains from its own layer" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_bundle_v1);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    const src: [:0]const u8 =
        \\(plugin :name fan :version "1.0.0"
        \\  (form :name bundle
        \\    (key :name name :type symbol :optional false)
        \\    (key :name target :type symbol :optional false)
        \\    :lowering (lowering :hook test/bundle-v1 :produces [asset link]))
        \\  (form :name asset :open true
        \\    (key :name name :type symbol :optional false)
        \\    :lowering (lowering :hook test/identity-v1 :produces [asset-normal]))
        \\  (form :name asset-normal :open true)
        \\  (form :name link :open true
        \\    (key :name from :type symbol :optional false)
        \\    (key :name to :type symbol :optional false)))
        \\(bundle :name main :target hero)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());

    // Two layers: bundle fans out to (asset, link), then asset alone lowers.
    try std.testing.expectEqual(@as(usize, 2), r.lowering_stages.len);
    const stage0 = r.lowering_stages[0].tree;
    try std.testing.expectEqual(@as(usize, 2), stage0.root.len);

    var buf: [Lowering.MAX_LOWERING_STAGES]Host.Hop = undefined;

    // The branch that kept lowering reaches the authored bytes in two hops.
    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    try std.testing.expectEqualStrings("asset-normal", lt.formHeader(lt.root[0]).head);
    const deep = r.provenanceChain(lt.root[0], &buf);
    try std.testing.expectEqual(@as(usize, 2), deep.len);
    try std.testing.expectEqualStrings("test/bundle-v1", deep[0].hook_id);
    try std.testing.expectEqualStrings("bundle", deep[0].source_tree.formHeader(deep[0].source_form_idx).head);
    try std.testing.expectEqualStrings("asset", deep[0].lowered_tree.formHeader(deep[0].lowered_form_idx).head);
    try std.testing.expectEqualStrings("test/identity-v1", deep[1].hook_id);

    // The branch that stopped is answered from the layer it stopped in.
    var link_idx: ?Ast.NodeIndex = null;
    for (stage0.root) |idx| {
        if (std.mem.eql(u8, stage0.formHeader(idx).head, "link")) link_idx = idx;
    }
    const link = link_idx orelse return error.TestNoLinkForm;
    const shallow = r.provenanceChainFrom(0, link, &buf);
    try std.testing.expectEqual(@as(usize, 1), shallow.len);
    try std.testing.expectEqualStrings("test/bundle-v1", shallow[0].hook_id);
    try std.testing.expectEqual(&r.tree, shallow[0].source_tree);
    try std.testing.expectEqualStrings(
        "bundle",
        shallow[0].source_tree.formHeader(shallow[0].source_form_idx).head,
    );
    try std.testing.expectEqual(link, shallow[0].lowered_form_idx);
}

// ---------------------------------------------------------------------------
// Eject (ask 16). A host that ejects a verb replaces the verb's authored span
// with the text of what the verb *wrote*. For a verb that lowers once that is
// the terminal layer and the old API answered it. For a verb that lowers
// twice it is layer 0, and reading the terminal table there yields the core
// the sugar eventually becomes rather than the sugar itself — an ejection
// that reloads through zero lowering layers where the original went through
// two, agreeing on the final tree and on nothing a reader would ask.
//
// This is the ask's `(paint …)` → `(pass …)` → core shape, with identity-v1
// standing in for both hooks: `paint` writes `paint-normal`, which lowers
// again to `paint-normal-normal`.
// ---------------------------------------------------------------------------

/// Print the forms `stage` recorded as emitted from `source_form_idx` — the
/// eject step, as a host would write it. A tree copy with a substituted
/// `root` is the same view-narrowing `Host.validateDocument` uses to validate
/// one layer's terminals, so nothing but the roots slice is allocated.
fn ejectEmittedText(
    a: std.mem.Allocator,
    stage: Host.LoweringStage,
    source_form_idx: Ast.NodeIndex,
) !Ast.Bytes {
    var roots: std.ArrayList(Ast.NodeIndex) = .empty;
    defer roots.deinit(a);
    for (stage.provenance.entries) |entry| {
        if (entry.source_form_idx == source_form_idx) try roots.append(a, entry.lowered_form_idx);
    }
    var view = stage.tree;
    view.root = roots.items;
    return sjon.Printer.print(a, view, .{});
}

test "D8-staging: eject reads the layer that authored it" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    const src: [:0]const u8 =
        \\(plugin :name creative :version "1.0.0"
        \\  (form :name paint :open true
        \\    (key :name source :type symbol :optional false)
        \\    :lowering (lowering :hook test/identity-v1 :produces [paint-normal]))
        \\  (form :name paint-normal :open true
        \\    (key :name source :type symbol :optional false)
        \\    :lowering (lowering :hook test/identity-v1 :produces [paint-normal-normal]))
        \\  (form :name paint-normal-normal :open true
        \\    (key :name source :type symbol :optional false)))
        \\(paint :source dust)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());
    try std.testing.expectEqual(@as(usize, 2), r.lowering_stages.len);

    const verb = r.data_forest[0];
    try std.testing.expectEqualStrings("paint", r.tree.formHeader(verb).head);

    // Layer 0 is what the verb wrote, and it is what eject must print.
    const ejected = try ejectEmittedText(a, r.lowering_stages[0], verb);
    defer ejected.deinit();
    try std.testing.expectEqualStrings("(paint-normal :source dust)\n", ejected.data);

    // The span it replaces is the authored `(paint :source dust)` bytes.
    const span = r.tree.spanOf(verb);
    try std.testing.expectEqualStrings("(paint :source dust)", src[span.start..span.end]);

    // The contrast the ask is about: ejecting off the terminal layer — the
    // only layer the API used to return — prints the core, which the verb
    // never wrote. Same call, one layer later.
    const wrong = try ejectEmittedText(a, r.lowering_stages[1], r.lowering_stages[0].tree.root[0]);
    defer wrong.deinit();
    try std.testing.expectEqualStrings("(paint-normal-normal :source dust)\n", wrong.data);

    // And the chain names both hops, so a host can pick its layer rather
    // than discover which one it got.
    var buf: [Lowering.MAX_LOWERING_STAGES]Host.Hop = undefined;
    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    const chain = r.provenanceChain(lt.root[0], &buf);
    try std.testing.expectEqual(@as(usize, 2), chain.len);
    try std.testing.expectEqual(verb, chain[0].source_form_idx);
    try std.testing.expectEqual(&r.tree, chain[0].source_tree);
}

test "D8-staging: the deepest chain the stage cap allows fits the buffer" {
    const a = std.testing.allocator;
    const stages = Lowering.MAX_LOWERING_STAGES;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    // The cap bounds the stage *counter* and stops the pass before
    // building the layer that would reach it, so the deepest document
    // that lowers cleanly runs `MAX_LOWERING_STAGES - 1` layers and its
    // chain is that many hops. The caller's buffer is sized by the
    // ceiling, so it has exactly one slot to spare — which is the point:
    // the size the API asks for is never the size that overflows.
    var src_buf: std.ArrayList(u8) = .empty;
    defer src_buf.deinit(a);
    const src = try stagingChainSource(a, &src_buf, stages - 1);

    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());
    try std.testing.expectEqual(stages - 1, r.lowering_stages.len);

    var buf: [Lowering.MAX_LOWERING_STAGES]Host.Hop = undefined;
    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    const chain = r.provenanceChain(lt.root[0], &buf);
    try expectIdentityChain(chain, stages - 1);
}

test "D8-staging: the stage cap leaves the layers it did build readable" {
    const a = std.testing.allocator;
    const stages = Lowering.MAX_LOWERING_STAGES;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    // One layer past the cap: `lowering_output_too_large` fires (pinned by
    // its own test further down) and the layers that did run stay
    // readable, so a consumer explaining the failure can still say how it
    // got as far as it did.
    var src_buf: std.ArrayList(u8) = .empty;
    defer src_buf.deinit(a);
    const src = try stagingChainSource(a, &src_buf, stages + 1);

    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();

    var saw_too_large = false;
    for (r.diagnostics) |d| {
        if (d.code == .lowering_output_too_large) saw_too_large = true;
    }
    try std.testing.expect(saw_too_large);

    // The cap stops the pass *before* the layer that would exceed it, so
    // the stage list holds one layer fewer than the ceiling.
    try std.testing.expectEqual(stages - 1, r.lowering_stages.len);

    var buf: [Lowering.MAX_LOWERING_STAGES]Host.Hop = undefined;
    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    const chain = r.provenanceChain(lt.root[0], &buf);
    try expectIdentityChain(chain, stages - 1);
}

// Overlay semantics carry over to lowered trees: it holds only *omitted*
// defaults, spans every terminal root, and author-written keys win. One
// `(bundle …)` fans out via test/bundle-v1 to two roots — `(asset :name
// <n>-asset)` + `(link …)`. On `asset` the hook writes `:name`, so it
// resolves `.author` (beating the `:name` default and contributing no
// overlay entry); the omitted `:format` materializes `png` as `.default`.
test "D8-lowering: lowered overlay holds only omitted defaults; author keys win" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_bundle_v1);

    const src: [:0]const u8 =
        \\(plugin :name bun :version "1.0.0"
        \\  (form :name bundle :open true
        \\    (key :name name :type symbol :optional false)
        \\    (key :name target :type symbol :optional false)
        \\    :lowering (lowering :hook test/bundle-v1 :produces [asset link]))
        \\  (form :name asset :open true
        \\    (key :name name :type symbol :default anon :optional true)
        \\    (key :name format :type symbol :default png :optional true))
        \\  (form :name link :open true
        \\    (key :name from :type symbol :optional true)
        \\    (key :name to :type symbol :optional true)))
        \\(bundle :name thing :target dest)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());

    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    try std.testing.expectEqual(@as(usize, 2), lt.root.len);

    // Locate the emitted `asset` root among the two terminals.
    var asset: ?Ast.NodeIndex = null;
    for (lt.root) |idx| {
        if (std.mem.eql(u8, lt.formHeader(idx).head, "asset")) asset = idx;
    }
    const aform = asset orelse return error.TestNoAssetForm;

    const ev = sjon.EffectiveView.EffectiveView.init(&lt, &r.lowered_materialized_defaults);

    // `:name` was written by the hook → no overlay entry, resolves `.author`.
    try std.testing.expect(r.lowered_materialized_defaults.defaultFor(aform, "name") == null);
    const name_eff = ev.getEffectiveValue(aform, "name") orelse return error.TestNoName;
    try std.testing.expect(std.meta.activeTag(name_eff) == .author);

    // `:format` was omitted → overlay materializes the `png` default.
    const fmt = r.lowered_materialized_defaults.defaultFor(aform, "format") orelse
        return error.TestMissingFormatDefault;
    try std.testing.expectEqualStrings("png", fmt.value.keyword);
    const fmt_eff = ev.getEffectiveValue(aform, "format") orelse return error.TestNoFormat;
    try std.testing.expect(std.meta.activeTag(fmt_eff) == .default);
}

// The lowering pass validates each sugar form against `eval_schema` (core
// prepended), so an author *expression* in a value slot resolves its core
// operators instead of failing the surface gate with `unknown_form`. Before
// this, the lowering pass used the user-only `schema`, so `(* 2 2)` in a
// `:type number` slot was rejected and the hook never ran. `test/eval-env-v1`
// reads `:count` via `numberEval`, which evaluates the expression → 4.
test "D8-lowering: an expression in a lowering form's value slot resolves core operators" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_eval_env_v1);

    const src: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (form :name thing
        \\    (key :name count :type number :optional true)
        \\    :lowering (lowering :hook test/eval-env-v1 :produces [descriptor]))
        \\  (form :name descriptor :open true))
        \\(thing :count (* 2 2))
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();

    for (r.diagnostics) |d| {
        if (d.severity != .err) continue;
        std.debug.print("\nunexpected err: phase={s} code={s}\n", .{ @tagName(d.phase), @tagName(d.code) });
    }
    try std.testing.expect(!r.hasErrors());

    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    try std.testing.expectEqual(@as(usize, 1), lt.root.len);
    const hdr = lt.formHeader(lt.root[0]);
    try std.testing.expectEqualStrings("descriptor", hdr.head);

    // The lowered `(descriptor :count <n>)` carries the evaluated `(* 2 2)` → 4.
    var count: ?f64 = null;
    for (hdr.children) |child| {
        if (lt.tagOf(child) != .kvpair) continue;
        const kvh = lt.kvpairHeader(child);
        if (!std.mem.eql(u8, kvh.key, "count")) continue;
        count = lt.numberOf(kvh.value);
    }
    try std.testing.expectEqual(@as(f64, 4), count orelse return error.TestNoCount);
}

// End-to-end proof of the `HostOptions.lowering_env` knob — the PNGine-facing
// path. The same document and registry lower cleanly *with* a populated env and
// fail *without* one, so this pins the embedder's plumbing, not just the
// `Lowering`-level API the inline tests in `Lowering_test_hooks.zig` cover. The
// `:count` slot holds an expression with a *free* variable (`workgroup-size`),
// which only the host env can bind — a bare `:count workgroup-size` would be a
// static `wrong_underlying` in the `:type number` slot.
const EVAL_ENV_SRC: [:0]const u8 =
    \\(plugin :name probe :version "1.0.0"
    \\  (form :name thing
    \\    (key :name count :type number :optional true)
    \\    :lowering (lowering :hook test/eval-env-v1 :produces [descriptor]))
    \\  (form :name descriptor :open true))
    \\(thing :count (* workgroup-size 1))
    \\
;

test "D8-lowering: HostOptions.lowering_env resolves a host constant in an author expression" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_eval_env_v1);

    // Embedder injects `workgroup-size = 16`; `numberEval` resolves the free
    // variable in `(* workgroup-size 1)`, so the lowered descriptor carries 16.
    const bindings = [_]Expr.Env.Binding{.{ .name = "workgroup-size", .value = .{ .number = 16 } }};
    const env: Expr.Env = .{ .bindings = &bindings };

    var r = try Host.validateDocument(a, EVAL_ENV_SRC, .{ .lowering_registry = &registry, .lowering_env = &env });
    defer r.deinit();

    for (r.diagnostics) |d| {
        if (d.severity != .err) continue;
        std.debug.print("\nunexpected err: phase={s} code={s}\n", .{ @tagName(d.phase), @tagName(d.code) });
    }
    try std.testing.expect(!r.hasErrors());

    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    try std.testing.expectEqual(@as(usize, 1), lt.root.len);
    const hdr = lt.formHeader(lt.root[0]);
    try std.testing.expectEqualStrings("descriptor", hdr.head);

    // The lowered `(descriptor :count <n>)` carries the evaluated 16.
    var count: ?f64 = null;
    for (hdr.children) |child| {
        if (lt.tagOf(child) != .kvpair) continue;
        const kvh = lt.kvpairHeader(child);
        if (!std.mem.eql(u8, kvh.key, "count")) continue;
        count = lt.numberOf(kvh.value);
    }
    try std.testing.expectEqual(@as(f64, 16), count orelse return error.TestNoCount);
}

test "D8-lowering: default empty lowering_env leaves a free variable unbound → lowering_hook_failed" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_eval_env_v1);

    // No `lowering_env` → the default empty env → `workgroup-size` is unbound,
    // `numberEval` raises UnknownBinding → HookFailed → one `lowering_hook_failed`
    // stamped at phase `.lowering`. The env is the only difference from the test
    // above, so this isolates it as the cause.
    var r = try Host.validateDocument(a, EVAL_ENV_SRC, .{ .lowering_registry = &registry });
    defer r.deinit();

    var saw_hook_failed = false;
    for (r.diagnostics) |d| {
        if (d.code == .lowering_hook_failed and d.phase == .lowering) saw_hook_failed = true;
    }
    try std.testing.expect(saw_hook_failed);
}

test "D8-lowering: nested-lowerable lint fires on a hook's emitted output one staging layer down" {
    // The nested-lowerable lint observes *emitted* structure, not just author
    // source. `seed` lowers via test/nest-emit-v1 to `(wrap (leaf))` — both
    // declared lowerable — so the contradiction is constructed by the hook and
    // only materializes when the Host feeds that lowered tree back into the
    // pass (layer 1). The source `(seed)` is childless and clean; the diagnostic
    // surfaces against `leaf` a layer down. Emergent but correct: a hook author
    // emitting a contradictory nested structure earns the same warning a source
    // author would. This is a characterization — pin it, don't "fix" it.
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_nest_emit_v1);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    const src: [:0]const u8 =
        \\(plugin :name nest :version "1.0.0"
        \\  (form :name seed :open true
        \\    :lowering (lowering :hook test/nest-emit-v1 :produces [wrap leaf]))
        \\  (form :name wrap :open true
        \\    :lowering (lowering :hook test/identity-v1 :produces [wrap-normal]))
        \\  (form :name leaf :open true
        \\    :lowering (lowering :hook test/identity-v1 :produces [leaf-normal]))
        \\  (form :name wrap-normal :open true)
        \\  (form :name leaf-normal :open true))
        \\(seed)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();

    // Exactly one nested-lowerable diagnostic, against the emitted `leaf`.
    var nested_count: usize = 0;
    for (r.diagnostics) |d| {
        if (d.code != .lowering_nested_lowerable) continue;
        nested_count += 1;
        try std.testing.expectEqual(@as(usize, 2), d.path.len);
        try std.testing.expectEqualStrings("leaf", d.path[0]);
        try std.testing.expectEqualStrings("lowering", d.path[1]);
    }
    try std.testing.expectEqual(@as(usize, 1), nested_count);

    // Staging ran to completion and produced a terminal tree.
    try std.testing.expect(r.lowered_tree != null);
}

test "D8-lowering: provenance lets re-validation diagnostic trace back to source span" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    // sugar.a is number; sugar-normal.a is string. The hook copies the
    // number into the lowered form, where the type clash trips
    // wrong_underlying. The diagnostic's span must point back into the
    // source `(sugar :a 1)` — the lowered tree was built with spans
    // inherited from the source form.
    const src: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (form :name sugar
        \\    (key :name a :type number)
        \\    :lowering (lowering :hook test/identity-v1 :produces [sugar-normal]))
        \\  (form :name sugar-normal
        \\    (key :name a :type string)))
        \\(sugar :a 1)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();

    // Find the wrong_underlying diagnostic on the lowered tree.
    var saw_wu = false;
    var wu_span: Ast.Span = .{ .start = 0, .end = 0 };
    for (r.diagnostics) |d| {
        if (d.code == .wrong_underlying) {
            saw_wu = true;
            wu_span = d.span;
        }
    }
    try std.testing.expect(saw_wu);

    // The diagnostic span must be contained within the source `(sugar
    // :a 1)` form's span — that's the inherited-span guarantee.
    var source_form_idx: ?Ast.NodeIndex = null;
    for (r.data_forest) |idx| {
        if (r.tree.tagOf(idx) == .form) {
            const hdr = r.tree.formHeader(idx);
            if (std.mem.eql(u8, hdr.head, "sugar")) source_form_idx = idx;
        }
    }
    const sf = source_form_idx orelse return error.TestNoSugarForm;
    const source_span = r.tree.spanOf(sf);
    try std.testing.expect(wu_span.start >= source_span.start);
    try std.testing.expect(wu_span.end <= source_span.end);
}

test "D8-v2: cross-tree ref resolves clean; missing target's span points at source `(origin …)`" {
    // The forest pass spans source ↔ lowered trees. A source-tree
    // `(origin :ref X)` resolves against a lowered `(sugar-normal
    // :name X)` produced by the hook. With v2 this is clean. Swap
    // the ref to a non-existent name and the validator emits
    // `not_cross_ref` whose span points at the source `(origin …)`
    // — NOT at the lowered tree — because the diagnostic is emitted
    // against the source-tree node that authored the bad reference.
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    // Negative: ref points at a name no form declares.
    const src_bad: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (value-kind :name target-ref :underlying symbol
        \\    :cross-ref (cross-ref :target sugar-normal))
        \\  (form :name sugar
        \\    (key :name name :type symbol :optional false)
        \\    :lowering (lowering :hook test/identity-v1 :produces [sugar-normal]))
        \\  (form :name sugar-normal
        \\    (key :name name :type symbol :optional false))
        \\  (form :name origin
        \\    (key :name ref :type target-ref :optional false)))
        \\(sugar :name lowered-one)
        \\(origin :ref nowhere)
        \\
    ;
    var r_bad = try Host.validateDocument(a, src_bad, .{ .lowering_registry = &registry });
    defer r_bad.deinit();

    var saw_not_cross_ref = false;
    var ncr_span: Ast.Span = .{ .start = 0, .end = 0 };
    for (r_bad.diagnostics) |d| {
        if (d.code == .not_cross_ref) {
            saw_not_cross_ref = true;
            ncr_span = d.span;
        }
    }
    try std.testing.expect(saw_not_cross_ref);

    // Find the `(origin …)` form's span in the source tree and
    // confirm the diagnostic anchors within it.
    var origin_idx: ?Ast.NodeIndex = null;
    for (r_bad.data_forest) |idx| {
        if (r_bad.tree.tagOf(idx) == .form) {
            const hdr = r_bad.tree.formHeader(idx);
            if (std.mem.eql(u8, hdr.head, "origin")) origin_idx = idx;
        }
    }
    const oi = origin_idx orelse return error.TestNoOriginForm;
    const origin_span = r_bad.tree.spanOf(oi);
    try std.testing.expect(ncr_span.start >= origin_span.start);
    try std.testing.expect(ncr_span.end <= origin_span.end);

    // Positive: same shape, ref points at the lowered name → clean.
    const src_good: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (value-kind :name target-ref :underlying symbol
        \\    :cross-ref (cross-ref :target sugar-normal))
        \\  (form :name sugar
        \\    (key :name name :type symbol :optional false)
        \\    :lowering (lowering :hook test/identity-v1 :produces [sugar-normal]))
        \\  (form :name sugar-normal
        \\    (key :name name :type symbol :optional false))
        \\  (form :name origin
        \\    (key :name ref :type target-ref :optional false)))
        \\(sugar :name lowered-one)
        \\(origin :ref lowered-one)
        \\
    ;
    var r_good = try Host.validateDocument(a, src_good, .{ .lowering_registry = &registry });
    defer r_good.deinit();
    try std.testing.expect(!r_good.hasErrors());
}

test "D8-bundle: provenance traces lowered link diagnostic back to source bundle" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_bundle_v1);

    // bundle emits two forms (asset + link). The link's `:to nowhere`
    // fails forest-wide cross-ref → `not_cross_ref`. Provenance must
    // map that lowered link back to the source `(bundle …)` form.
    const src: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (value-kind :name target-ref :underlying symbol
        \\    :cross-ref (cross-ref :target target))
        \\  (form :name bundle
        \\    (key :name name :type symbol :optional false)
        \\    (key :name target :type symbol :optional false)
        \\    :lowering (lowering :hook test/bundle-v1 :produces [asset link]))
        \\  (form :name asset
        \\    (key :name name :type symbol :optional false))
        \\  (form :name link
        \\    (key :name from :type symbol :optional false)
        \\    (key :name to :type target-ref :optional false))
        \\  (form :name target
        \\    (key :name name :type symbol :optional false)))
        \\(target :name hero)
        \\(bundle :name main :target nowhere)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();

    // Two emitted forms → two provenance entries; both pin the
    // same source bundle. Asset is emitted first, so entries[1] is
    // the link.
    try std.testing.expectEqual(@as(usize, 2), r.lowering_provenance.entries.len);
    try std.testing.expectEqualStrings(
        "test/bundle-v1",
        r.lowering_provenance.entries[1].hook_id,
    );
    const bundle_idx = r.lowering_provenance.entries[1].source_form_idx;
    try std.testing.expectEqual(
        bundle_idx,
        r.lowering_provenance.entries[0].source_form_idx,
    );

    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    var saw = false;
    for (r.diagnostics) |d| {
        if (d.code != .not_cross_ref) continue;
        for (lt.root) |lidx| {
            const hdr = lt.formHeader(lidx);
            if (!std.mem.eql(u8, hdr.head, "link")) continue;
            const entry = r.lowering_provenance.lookup(lidx) orelse continue;
            try std.testing.expectEqual(bundle_idx, entry.source_form_idx);
            try std.testing.expectEqualStrings("test/bundle-v1", entry.hook_id);
            saw = true;
        }
    }
    try std.testing.expect(saw);
}

test "D8-lowering: missing hook surfaces lowering_hook_missing under .lowering phase" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    // Deliberately do not register any hook.

    const src: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (form :name sugar :open true
        \\    :lowering (lowering :hook missing/v1 :produces [normal]))
        \\  (form :name normal :open true))
        \\(sugar :a 1)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();

    var saw_missing = false;
    for (r.diagnostics) |d| {
        if (d.code == .lowering_hook_missing) {
            try std.testing.expectEqual(Host.Phase.lowering, d.phase);
            saw_missing = true;
        }
    }
    try std.testing.expect(saw_missing);
    try std.testing.expect(r.lowered_tree == null);
}

// ---------------------------------------------------------------------------
// D8-typed-reads — exercise `input.symbol` / `string` / `number` /
// `boolean` on `LoweringInput`. Tests assert helper return shape
// indirectly via the probe hook's `(echo …)` emission.
// ---------------------------------------------------------------------------

fn findEchoKv(
    lt: Ast.Tree,
    key: []const u8,
) ?Ast.NodeIndex {
    if (lt.root.len == 0) return null;
    const hdr = lt.formHeader(lt.root[0]);
    if (!std.mem.eql(u8, hdr.head, "echo")) return null;
    for (hdr.children) |ch| {
        if (lt.tagOf(ch) != .kvpair) continue;
        const kv = lt.kvpairHeader(ch);
        if (std.mem.eql(u8, kv.key, key)) return kv.value;
    }
    return null;
}

test "D8-typed-reads: author symbol returns text" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_probe_v1);

    const src: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (form :name probe
        \\    (key :name name :type symbol :optional false)
        \\    :lowering (lowering :hook test/probe-v1 :produces [echo]))
        \\  (form :name echo :open true))
        \\(probe :name hello)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());

    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    const value_idx = findEchoKv(lt, "name") orelse return error.TestMissingNameKv;
    try std.testing.expectEqual(Ast.Tag.symbol, lt.tagOf(value_idx));
    try std.testing.expectEqualStrings("hello", lt.symbolText(value_idx));
}

test "D8-typed-reads: defaulted symbol coerces keyword to symbol" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_probe_v1);

    // Author omits `:name`; schema default fills it with the symbol
    // `hero`. Without the helper's keyword→symbol normalization the
    // probe would either fail or emit a `.keyword` — both observable
    // here via the lowered kvpair's tag check.
    const src: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (form :name probe
        \\    (key :name name :type symbol :default hero :optional true)
        \\    :lowering (lowering :hook test/probe-v1 :produces [echo]))
        \\  (form :name echo :open true))
        \\(probe)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());

    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    const value_idx = findEchoKv(lt, "name") orelse return error.TestMissingNameKv;
    try std.testing.expectEqual(Ast.Tag.symbol, lt.tagOf(value_idx));
    try std.testing.expectEqualStrings("hero", lt.symbolText(value_idx));
}

test "D8-typed-reads: wrong type returns HookFailed" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_probe_wrong_call_v1);

    // `n` is declared `:type number`; the probe-wrong-call hook reads
    // it via `input.symbol("n")`, which must surface HookFailed.
    const src: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (form :name probe
        \\    (key :name n :type number :optional false)
        \\    :lowering (lowering :hook test/probe-wrong-call-v1 :produces [echo]))
        \\  (form :name echo :open true))
        \\(probe :n 42)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();

    var saw_failed = false;
    for (r.diagnostics) |d| {
        if (d.code == .lowering_hook_failed) saw_failed = true;
    }
    try std.testing.expect(saw_failed);
    try std.testing.expect(r.lowered_tree == null);
}

test "D8-typed-reads: missing optional key returns null" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_probe_v1);

    // Author omits `:extra`; no default. The probe hook's
    // `input.symbol("extra")` returns null, so the emitted `(echo)`
    // has no `:extra` kvpair.
    const src: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (form :name probe
        \\    (key :name extra :type symbol :optional true)
        \\    :lowering (lowering :hook test/probe-v1 :produces [echo]))
        \\  (form :name echo :open true))
        \\(probe)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());

    const lt = r.lowered_tree orelse return error.TestNoLoweredTree;
    try std.testing.expect(findEchoKv(lt, "extra") == null);
}

// ---------------------------------------------------------------------------
// Host.evalExpr coverage
// ---------------------------------------------------------------------------

test "evalExpr: core arithmetic returns a number value" {
    const a = std.testing.allocator;
    const src: [:0]const u8 = "(+ 1 2 3)\n";
    var r = try Host.evalExpr(a, src, .{});
    defer r.deinit();

    try std.testing.expect(!r.hasErrors());
    const v = r.value orelse return error.TestNoValue;
    try std.testing.expectEqual(@as(f64, 6.0), v.toF64().?);
}

test "evalExpr: NoExpression on document with no data forest form" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name solo :version "1.0.0"
        \\  (form :name w (key :name name :type symbol :optional false)))
        \\
    ;
    try std.testing.expectError(error.NoExpression, Host.evalExpr(a, src, .{}));
}

test "evalExpr: MultipleExpressions on more than one data form" {
    const a = std.testing.allocator;
    const src: [:0]const u8 = "(+ 1 2) (* 3 4)\n";
    try std.testing.expectError(error.MultipleExpressions, Host.evalExpr(a, src, .{}));
}

test "evalExpr: unknown function evaluates as Value.form (v2 form-as-data)" {
    // v2 semantic flip: unknown form heads no longer error — they pass
    // through as Value.form so plugin expr-funcs can receive form
    // literals as arguments. The host surfaces the form on `.value`
    // and emits no validation diagnostic.
    const a = std.testing.allocator;
    const src: [:0]const u8 = "(no-such-func 1 2)\n";
    var r = try Host.evalExpr(a, src, .{});
    defer r.deinit();

    try std.testing.expect(!r.hasErrors());
    const v = r.value orelse return error.TestNoValue;
    try std.testing.expect(v == .form);
    try std.testing.expectEqualStrings("no-such-func", v.form.head);
    try std.testing.expectEqual(@as(usize, 2), v.form.children.len);
    try std.testing.expectEqual(@as(f64, 1.0), v.form.children[0].toF64().?);
    try std.testing.expectEqual(@as(f64, 2.0), v.form.children[1].toF64().?);
}

test "evalExpr: inline plugin manifest aggregates schema before eval" {
    // Inline-declared plugin contributes a (form …) but no expr-func;
    // the trailing data-form is a core expression that still evaluates
    // — confirms the prep pipeline runs the manifest-load phase even
    // when the expression doesn't need the plugin's funcs.
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name probe :version "1.0.0"
        \\  (form :name w (key :name name :type symbol :optional false)))
        \\
        \\(/ 10 4)
        \\
    ;
    var r = try Host.evalExpr(a, src, .{});
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());
    try std.testing.expectEqual(@as(usize, 1), r.plugins.len);
    const v = r.value orelse return error.TestNoValue;
    try std.testing.expectEqual(@as(f64, 2.5), v.toF64().?);
}

// ----------------------------------------------------------------------
// loadProject — workspace-scoped eager plugin loading.
// ----------------------------------------------------------------------

fn tmpRootPath(a: std.mem.Allocator, sub_path: []const u8) ![]u8 {
    return a.print(".zig-cache/tmp/{s}", .{sub_path});
}

test "loadProject: no project root → core-only schema, no diagnostics" {
    const a = std.testing.allocator;
    var r = try Host.loadProject(a, .{});
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 1), r.plugins.len); // core
    try std.testing.expectEqual(@as(usize, 0), r.plugin_results.len);
    try std.testing.expectEqual(@as(?[:0]const u8, null), r.project_source);
    try std.testing.expectEqual(@as(?[]const u8, null), r.project_uri);
}

test "loadProject: project file with one valid manifest → core + plugin" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRootPath(a, &tmp.sub_path);
    defer a.free(root);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "shapes.sjon",
        .data = "(plugin :name shapes :version \"1.0.0\")",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sjon-project.sjon",
        .data = "(project :plugins [\"shapes.sjon\"])",
    });

    var r = try Host.loadProject(a, .{
        .project_root = root,
        .io = std.testing.io,
    });
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 2), r.plugins.len); // core + shapes
    try std.testing.expectEqual(@as(usize, 1), r.plugin_results.len);
    try std.testing.expectEqualStrings("shapes", r.plugins[1].name);
    try std.testing.expect(r.project_source != null);
    try std.testing.expect(r.project_uri != null);
    try std.testing.expect(std.mem.startsWith(u8, r.project_uri.?, "file://"));
}

test "loadProject: missing project file → no project_source, no fatal diagnostic" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRootPath(a, &tmp.sub_path);
    defer a.free(root);
    // Deliberately do NOT write sjon-project.sjon.

    var r = try Host.loadProject(a, .{
        .project_root = root,
        .io = std.testing.io,
    });
    defer r.deinit();

    // FilesystemResolver currently swallows a missing project file as a
    // diagnostic (`invalid_manifest`, "could not read project file …").
    // The resolver still works for explicit `:path` references but
    // loadProject's eager path indexes nothing.
    try std.testing.expectEqual(@as(usize, 1), r.diagnostics.len);
    try std.testing.expectEqual(Ast.Diagnostic.Code.invalid_manifest, r.diagnostics[0].code);
    try std.testing.expectEqual(@as(usize, 1), r.plugins.len); // core only
    try std.testing.expectEqual(@as(?[:0]const u8, null), r.project_source);
}

test "loadProject: malformed project file (non-project root) → invalid_manifest" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRootPath(a, &tmp.sub_path);
    defer a.free(root);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sjon-project.sjon",
        .data = "(not-project :plugins [])",
    });

    var r = try Host.loadProject(a, .{
        .project_root = root,
        .io = std.testing.io,
    });
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 1), r.diagnostics.len);
    try std.testing.expectEqual(Ast.Diagnostic.Code.invalid_manifest, r.diagnostics[0].code);
    try std.testing.expectEqual(@as(usize, 1), r.plugins.len); // core only
    // The project file *did* exist and was read, even though its root
    // form was rejected — so project_source is populated.
    try std.testing.expect(r.project_source != null);
}

test "loadProject: manifest path that does not exist → invalid_manifest, partial load" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRootPath(a, &tmp.sub_path);
    defer a.free(root);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "ok.sjon",
        .data = "(plugin :name ok :version \"1.0.0\")",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sjon-project.sjon",
        .data = "(project :plugins [\"missing.sjon\" \"ok.sjon\"])",
    });

    var r = try Host.loadProject(a, .{
        .project_root = root,
        .io = std.testing.io,
    });
    defer r.deinit();

    // The good manifest still loads; the bad one becomes a diagnostic.
    try std.testing.expectEqual(@as(usize, 1), r.diagnostics.len);
    try std.testing.expectEqual(Ast.Diagnostic.Code.invalid_manifest, r.diagnostics[0].code);
    try std.testing.expectEqual(@as(usize, 2), r.plugins.len); // core + ok
    try std.testing.expectEqualStrings("ok", r.plugins[1].name);
}

test "loadProject: hasErrors fires when any diagnostic carries err severity" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRootPath(a, &tmp.sub_path);
    defer a.free(root);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sjon-project.sjon",
        .data = "(not-project :plugins [])",
    });

    var r = try Host.loadProject(a, .{
        .project_root = root,
        .io = std.testing.io,
    });
    defer r.deinit();

    try std.testing.expect(r.hasErrors());
}

test "loadProject: a project plugin's sidecar registers into a project-owned runtime" {
    if (!build_options.plugin_exec) return;
    const a = std.testing.allocator;

    // The corpus fixture rather than a synthetic tmp dir: `lines.wasm` is
    // committed next to its manifest, so this drives exactly the bytes the
    // conformance runner drives. A project load that quietly stopped
    // fetching sidecars would go red here, one layer below the host
    // boundary where the corpus would eventually catch it.
    var r = try Host.loadProject(a, .{
        .project_root = "conformance/cases/cross-ref-provider-resolved",
        .io = std.testing.io,
    });
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 2), r.plugins.len); // core + lines
    try std.testing.expectEqualStrings("lines", r.plugins[1].name);
    try std.testing.expect(r.runtime != null);
    try std.testing.expect(r.runtimeContext() != null);
}

test "loadProject: a declarative-only project builds no runtime at all" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRootPath(a, &tmp.sub_path);
    defer a.free(root);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "shapes.sjon",
        .data = "(plugin :name shapes :version \"1.0.0\")",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sjon-project.sjon",
        .data = "(project :plugins [\"shapes.sjon\"])",
    });

    var r = try Host.loadProject(a, .{
        .project_root = root,
        .io = std.testing.io,
    });
    defer r.deinit();

    // No sidecar next to the manifest, so nothing to register — and a
    // wasmtime engine that is never constructed is the point: every
    // project that predates executable plugins pays nothing.
    try std.testing.expectEqual(@as(usize, 2), r.plugins.len);
    try std.testing.expect(r.runtime == null);
    try std.testing.expectEqual(@as(?*anyopaque, null), r.runtimeContext());
}

test "loadProject: a rejected sidecar diagnoses but keeps the plugin" {
    if (!build_options.plugin_exec) return;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRootPath(a, &tmp.sub_path);
    defer a.free(root);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "shapes.sjon",
        .data = "(plugin :name shapes :version \"1.0.0\")",
    });
    // Flat-vendor pairing: `<stem>.sjon` next to `<stem>.wasm`. The bytes
    // are not a wasm module at all, so pre-flight refuses them.
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "shapes.wasm",
        .data = "fake-wasm",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sjon-project.sjon",
        .data = "(project :plugins [\"shapes.sjon\"])",
    });

    var r = try Host.loadProject(a, .{
        .project_root = root,
        .io = std.testing.io,
    });
    defer r.deinit();

    // The divergence from the document path, pinned: `validateDocument`
    // pops a plugin whose sidecar pre-flight rejects, because it is about
    // to evaluate against it. Project load keeps it — an editor that lost
    // every form in the workspace over a half-written sidecar would be
    // useless exactly when it is needed.
    try std.testing.expect(r.hasErrors());
    try std.testing.expectEqual(@as(usize, 2), r.plugins.len);
    try std.testing.expectEqualStrings("shapes", r.plugins[1].name);

    var saw = false;
    for (r.diagnostics) |d| if (d.severity == .err) {
        try std.testing.expectEqual(Host.Phase.manifest, d.phase);
        // The manifest path is the anchor: there is no `(use-plugin …)`
        // reference at project-load time to point a span at.
        try std.testing.expect(std.mem.indexOf(u8, d.message, "shapes.sjon") != null);
        saw = true;
    };
    try std.testing.expect(saw);
}

// ---------------------------------------------------------------------------
// preloaded schema (F9) — HostOptions.preloaded threads a PreloadedSchema
// into the shared prepareDocument spine. Preloaded plugins are additive with
// inline (plugin …) / (use-plugin …); the document-time diagnostics stay
// document-local (no prefix rebasing), and plugin_results stays document-only
// so deinit never touches a borrowed preloaded arena.
// ---------------------------------------------------------------------------

/// Every diagnostic span on a HostResult must index within the document
/// source — the property that makes preloaded-schema diagnostics need no
/// prefix rebasing. Preload-phase (manifest / aggregate) diagnostics never
/// reach a HostResult (they live on PreloadedSchema), so all of these are
/// document-local by construction.
fn assertSpansWithin(r: *const Host.HostResult, len: usize) !void {
    for (r.diagnostics) |d| {
        try std.testing.expect(d.span.start <= len);
        try std.testing.expect(d.span.end <= len);
    }
}

test "preloaded: one schema validates many documents with document-local spans" {
    const a = std.testing.allocator;
    const schema_sources = [_][:0]const u8{
        \\(plugin :name shapes :version "1.0.0"
        \\  (form :name circle
        \\    (key :name r :type number :optional false)))
        ,
    };
    var pre = try Host.preloadSchema(a, &schema_sources);
    defer pre.deinit();
    try std.testing.expect(!pre.hasErrors());

    // Doc 1 — valid use of the preloaded form → no diagnostics.
    {
        const doc: [:0]const u8 = "(circle :r 5)\n";
        var r = try Host.validateDocument(a, doc, .{ .preloaded = &pre });
        defer r.deinit();
        try std.testing.expect(!r.hasErrors());
        try assertSpansWithin(&r, doc.len);
    }
    // Doc 2 — missing required key → a validation error, span in THIS doc.
    {
        const doc: [:0]const u8 = "(circle)\n";
        var r = try Host.validateDocument(a, doc, .{ .preloaded = &pre });
        defer r.deinit();
        try std.testing.expect(r.hasErrors());
        try assertSpansWithin(&r, doc.len);
    }
    // Doc 3 — unknown key → a validation error, span in THIS doc.
    {
        const doc: [:0]const u8 = "(circle :r 5 :bogus 1)\n";
        var r = try Host.validateDocument(a, doc, .{ .preloaded = &pre });
        defer r.deinit();
        try std.testing.expect(r.hasErrors());
        try assertSpansWithin(&r, doc.len);
    }
}

test "preloaded: inline (plugin …) composes additively with the preloaded set" {
    const a = std.testing.allocator;
    const schema_sources = [_][:0]const u8{
        \\(plugin :name shapes :version "1.0.0"
        \\  (form :name circle (key :name r :type number :optional false)))
        ,
    };
    var pre = try Host.preloadSchema(a, &schema_sources);
    defer pre.deinit();

    // The document declares its own plugin AND uses a preloaded form.
    const doc: [:0]const u8 =
        \\(plugin :name extras :version "1.0.0"
        \\  (form :name square (key :name side :type number :optional false)))
        \\(circle :r 5)
        \\(square :side 4)
        \\
    ;
    var r = try Host.validateDocument(a, doc, .{ .preloaded = &pre });
    defer r.deinit();

    try std.testing.expect(!r.hasErrors());
    // Public schema = preloaded (shapes) ++ document-loaded (extras).
    try std.testing.expectEqual(@as(usize, 2), r.plugins.len);
    try std.testing.expectEqualStrings("shapes", r.plugins[0].name);
    try std.testing.expectEqualStrings("extras", r.plugins[1].name);
    // plugin_results is DOCUMENT-ONLY (preloaded arenas are borrowed) — the
    // suffix-only alias invariant.
    try std.testing.expectEqual(@as(usize, 1), r.plugin_results.len);
    try std.testing.expectEqualStrings("extras", r.plugin_results[0].plugin.name);
}

test "preloaded: (use-plugin …) resolves alongside a preloaded schema" {
    const a = std.testing.allocator;
    const schema_sources = [_][:0]const u8{
        \\(plugin :name shapes :version "1.0.0"
        \\  (form :name circle (key :name r :type number :optional false)))
        ,
    };
    var pre = try Host.preloadSchema(a, &schema_sources);
    defer pre.deinit();

    var mock = MockResolver{ .response = .{ .manifest = .{
        .source =
        \\(plugin :name extras :version "1.0.0"
        \\  (form :name square (key :name side :type number :optional false)))
        ,
        .wasm = null,
    } } };

    const doc: [:0]const u8 =
        \\(use-plugin "extras")
        \\(circle :r 5)
        \\(square :side 4)
        \\
    ;
    var r = try Host.validateDocument(a, doc, .{ .preloaded = &pre, .resolver = mock.handle() });
    defer r.deinit();

    try std.testing.expect(!r.hasErrors());
    try std.testing.expectEqual(@as(u32, 1), mock.served);
    // shapes (preloaded) ++ extras (resolved via use-plugin).
    try std.testing.expectEqual(@as(usize, 2), r.plugins.len);
    try std.testing.expectEqualStrings("shapes", r.plugins[0].name);
    try std.testing.expectEqualStrings("extras", r.plugins[1].name);
    try std.testing.expectEqual(@as(usize, 1), r.plugin_results.len); // document-only
}

test "preloaded: defaults materialize from a preloaded :default" {
    const a = std.testing.allocator;
    const schema_sources = [_][:0]const u8{
        \\(plugin :name p :version "1.0.0"
        \\  (form :name scene (key :name fps :type number :default 60)))
        ,
    };
    var pre = try Host.preloadSchema(a, &schema_sources);
    defer pre.deinit();

    const doc: [:0]const u8 = "(scene)\n";
    var r = try Host.validateDocument(a, doc, .{ .preloaded = &pre });
    defer r.deinit();

    try std.testing.expect(!r.hasErrors());
    const form_idx = firstDataForm(&r) orelse return error.TestNoDataForm;
    const entry = r.materialized_defaults.defaultFor(form_idx, "fps") orelse
        return error.TestMissingDefaultEntry;
    try std.testing.expectEqual(@as(f64, 60), entry.value.toF64().?);
}

test "preloaded: evalExpr resolves a preloaded expr-func (shared prepareDocument)" {
    const a = std.testing.allocator;
    const schema_sources = [_][:0]const u8{
        \\(plugin :name p :version "1.0.0"
        \\  (expr-func :name nope :arity (fixed 0) :result number))
        ,
    };
    var pre = try Host.preloadSchema(a, &schema_sources);
    defer pre.deinit();

    // `(nope)` is a preloaded expr-func with no impl. On native it RESOLVES
    // (proving preloaded threads through evalExpr's shared prepareDocument),
    // then fails to execute — surfacing plugin_func_failed, never unknown_form.
    const doc: [:0]const u8 = "(nope)\n";
    var r = try Host.evalExpr(a, doc, .{ .preloaded = &pre });
    defer r.deinit();

    // The preloaded plugin is in evalExpr's result view (load-bearing proof).
    try std.testing.expectEqual(@as(usize, 1), r.plugins.len);
    try std.testing.expectEqualStrings("p", r.plugins[0].name);
    // Resolution succeeded — the failure is exec-time, not an unknown head.
    for (r.diagnostics) |d| {
        try std.testing.expect(d.code != .unknown_form);
    }
}

test "preloaded: a document error surfaces only validation-phase diagnostics" {
    const a = std.testing.allocator;
    const schema_sources = [_][:0]const u8{
        \\(plugin :name shapes :version "1.0.0"
        \\  (form :name circle (key :name r :type number :optional false)))
        ,
    };
    var pre = try Host.preloadSchema(a, &schema_sources);
    defer pre.deinit();

    // Missing required key → a validation error. No inline plugin and no
    // document-added plugin, so no manifest/aggregate diagnostics reach the
    // HostResult — the preload-phase diagnostics stay on PreloadedSchema.
    const doc: [:0]const u8 = "(circle)\n";
    var r = try Host.validateDocument(a, doc, .{ .preloaded = &pre });
    defer r.deinit();

    try std.testing.expect(r.hasErrors());
    var saw_validation = false;
    for (r.diagnostics) |d| {
        try std.testing.expectEqual(Host.Phase.validation, d.phase);
        saw_validation = true;
    }
    try std.testing.expect(saw_validation);
}

// ---------------------------------------------------------------------------
// Evaluated-results surfacing: `runEvalPass` records each top-level
// expr-func evaluation onto `HostResult.evaluated_results`, deep-copying
// the value into the host arena so it outlives the per-eval arena.
//
// `Host.validateDocument` keeps `core` out of its *public* schema
// (`HostResult.schema` / `.plugins` are user-only) but does prepend it to
// the `eval_schema` this pass dispatches through, so top-level `(+ …)` /
// `(clamp …)` do evaluate here — `sjon eval` is exactly this path.
// ---------------------------------------------------------------------------

test "evaluated_results: non-expr-func data forms record nothing" {
    const a = std.testing.allocator;
    var r = try Host.validateDocument(a, SRC_CLEAN_INLINE, .{});
    defer r.deinit();

    try std.testing.expect(!r.hasErrors());
    try std.testing.expectEqual(@as(usize, 0), r.evaluated_results.len);
}

test "evaluated_results: declared wasm-impl on Zig native records no value" {
    const a = std.testing.allocator;
    // Declared but-unimplemented expr-func on Zig native (no wasm
    // runtime) — `Expr.eval` returns `PluginFuncNotImplemented`, which
    // `runEvalPass` swallows without emitting a fresh diagnostic and
    // without appending to `evaluated_results`. The same fixture
    // (plugin-exec-double-eval) hits the success path on Web/Rust hosts.
    const src: [:0]const u8 =
        \\(plugin :name p :version "1.0.0"
        \\  (expr-func :name unwired :arity (fixed 0) :result number :impl "wasm:unwired"))
        \\(unwired)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 0), r.evaluated_results.len);
    // …and no diagnostic either: this is the documented "declarative-only
    // on Zig native" deferral, one of the two classes `runEvalPass` still
    // swallows unconditionally.
    try std.testing.expect(!r.hasErrors());
}

// ---------------------------------------------------------------------------
// Runtime domain errors. `runEvalPass` used to drop every non-plugin
// `Expr.Error` on the claim that the validator had already emitted a
// matching diagnostic. That holds for `UnknownFunction` / `ArityMismatch`
// and fails for exactly the class the validator cannot see: a failure
// that depends on the *computed values*, not the declared types. So an
// inverted `clamp` range, an out-of-range `nth`, a zero-length
// `normalize` and a division by zero all evaluated to silence and exit 0.
//
// The rule is now checked rather than asserted — report unless an error
// is already anchored inside the same top-level form — which is what
// makes the original comment's claim true instead of hopeful.
// ---------------------------------------------------------------------------

fn expectOneEvalDiagnostic(src: [:0]const u8, code: Ast.Diagnostic.Code) !void {
    const a = std.testing.allocator;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 1), r.diagnostics.len);
    try std.testing.expectEqual(code, r.diagnostics[0].code);
    try std.testing.expectEqual(Ast.Diagnostic.Severity.err, r.diagnostics[0].severity);
    // The failing form yields no value — the diagnostic replaces it
    // rather than accompanying it.
    try std.testing.expectEqual(@as(usize, 0), r.evaluated_results.len);
}

test "runEvalPass: value-domain failures report instead of vanishing" {
    // Each of these type-checks statically: the validator sees numbers and
    // vectors where numbers and vectors are declared, and has no way to
    // know that lo > hi, that the index is past the end, or that the
    // vector's length is zero.
    try expectOneEvalDiagnostic("(clamp 5.0 10.0 0.0)\n", .expr_type_mismatch);
    try expectOneEvalDiagnostic("(nth [1 2 3] 9)\n", .expr_type_mismatch);
    try expectOneEvalDiagnostic("(normalize [0.0 0.0])\n", .expr_type_mismatch);
    try expectOneEvalDiagnostic("(rand-range 1.0 2.0 5.0 0.0)\n", .expr_type_mismatch);
    try expectOneEvalDiagnostic("(reflect [1.0 2.0] [1.0 2.0 3.0])\n", .expr_type_mismatch);
    try expectOneEvalDiagnostic("(/ 1.0 0.0)\n", .expr_type_mismatch);
    try expectOneEvalDiagnostic("(mod 1.0 0.0)\n", .expr_type_mismatch);
}

test "runEvalPass: a statically-caught mismatch is not reported twice" {
    const a = std.testing.allocator;
    // `(sqrt "x")` fails in *both* phases — the validator on the declared
    // argument type, then the evaluator on the same argument. Without the
    // already-reported check every statically-typed mismatch would
    // double-report; with it, the validator's entry stands alone because
    // it is anchored inside the form's extent.
    var r = try Host.validateDocument(a, "(sqrt \"x\")\n", .{});
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 1), r.diagnostics.len);
    try std.testing.expectEqual(Ast.Diagnostic.Code.expr_type_mismatch, r.diagnostics[0].code);
    // The surviving entry is the validator's, not the eval pass's: it
    // carries the argument path the eval pass has no way to build.
    try std.testing.expectEqual(@as(usize, 2), r.diagnostics[0].path.len);
}

test "runEvalPass: a reported failure costs one result, not the run" {
    const a = std.testing.allocator;
    var r = try Host.validateDocument(a, "(clamp 5.0 10.0 0.0)\n(clamp 5.0 0.0 10.0)\n", .{});
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 1), r.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 1), r.evaluated_results.len);
    // The survivor is form 1, and it evaluated correctly.
    try std.testing.expectEqual(@as(usize, 1), r.evaluated_results[0].forest_index);
    try std.testing.expectEqual(@as(f64, 5.0), r.evaluated_results[0].value.toF64().?);
}

test "runEvalPass: the deepest parseable expression still evaluates" {
    const a = std.testing.allocator;
    // The other half of the (c) arm's justification: it is not merely a
    // policy, it is unreachable from here. `Expr.MAX_FRAMES` equals
    // `Parser.MAX_PARSE_DEPTH`, so a document deep enough to exhaust the
    // evaluator's frame stack is rejected by the parser first — one short
    // of that ceiling evaluates cleanly. This pins the equality: if
    // `MAX_FRAMES` is ever lowered, the (c) arm becomes live and this
    // goes red rather than the arm silently starting to swallow real
    // failures.
    try std.testing.expectEqual(@as(u32, 1024), Expr.MAX_FRAMES);

    const depth = Expr.MAX_FRAMES - 1;
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(a);
    for (0..depth) |_| try src.appendSlice(a, "(* 2 ");
    try src.append(a, '1');
    for (0..depth) |_| try src.append(a, ')');
    try src.append(a, '\n');
    const z = try src.toOwnedSliceSentinel(a, 0);
    defer a.free(z);

    var r = try Host.validateDocument(a, z, .{});
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());
    try std.testing.expectEqual(@as(usize, 1), r.evaluated_results.len);
}

// ---------------------------------------------------------------------------
// Staged lowering — backstops + span chaining (D8-staging). These drive
// `Host.validateDocument` with a real lowering registry, exercising the
// multi-layer loop the conformance corpus also covers.
// ---------------------------------------------------------------------------

fn appendChainName(a: std.mem.Allocator, buf: *std.ArrayList(u8), i: usize) !void {
    // The identity hook emits `<head>-normal`, so the form chained `i`
    // layers deep is `s` followed by `i` copies of `-normal`.
    try buf.appendSlice(a, "s");
    var k: usize = 0;
    while (k < i) : (k += 1) try buf.appendSlice(a, "-normal");
}

test "lowering staging: a chain deeper than MAX_LOWERING_STAGES trips lowering_output_too_large" {
    const a = std.testing.allocator;
    const stages = Lowering.MAX_LOWERING_STAGES;

    // Build a manifest whose forms chain `s -> s-normal -> ...` via the
    // identity hook. Forms 0..stages-1 are lowerable (each produces the
    // next); form `stages` is terminal. Every head is distinct, so the
    // chain is acyclic — the static cycle check passes and the runtime
    // stage cap is the backstop that stops it.
    var src_buf: std.ArrayList(u8) = .empty;
    defer src_buf.deinit(a);
    try src_buf.appendSlice(a, "(plugin :name chain :version \"1.0.0\"\n");
    var i: usize = 0;
    while (i <= stages) : (i += 1) {
        try src_buf.appendSlice(a, "  (form :name ");
        try appendChainName(a, &src_buf, i);
        if (i < stages) {
            try src_buf.appendSlice(a, " :open true :lowering (lowering :hook test/identity-v1 :produces [");
            try appendChainName(a, &src_buf, i + 1);
            try src_buf.appendSlice(a, "]))\n");
        } else {
            try src_buf.appendSlice(a, " :open true)\n");
        }
    }
    try src_buf.appendSlice(a, ")\n(s)\n");
    try src_buf.append(a, 0);
    const src: [:0]const u8 = src_buf.items[0 .. src_buf.items.len - 1 :0];

    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();

    var saw_too_large = false;
    var saw_cycle = false;
    for (r.diagnostics) |d| {
        if (d.code == .lowering_output_too_large) saw_too_large = true;
        if (d.code == .lowering_cycle) saw_cycle = true;
    }
    try std.testing.expect(saw_too_large);
    try std.testing.expect(!saw_cycle); // acyclic chain — only the runtime cap fires
}

test "lowering staging: a terminal-form diagnostic's span points at the original surface bytes" {
    const a = std.testing.allocator;
    // a -> a-normal -> a-normal-normal (terminal). a-normal-normal requires
    // `:y`, which the identity hook never carries, so the terminal form
    // surfaces missing_required_key after TWO layers. Its span must chain
    // back through both layers to the source `(a :x 1)` bytes.
    const src: [:0]const u8 =
        \\(plugin :name stage :version "1.0.0"
        \\  (form :name a (key :name x :type number :optional false)
        \\    :lowering (lowering :hook test/identity-v1 :produces [a-normal]))
        \\  (form :name a-normal (key :name x :type number :optional false)
        \\    :lowering (lowering :hook test/identity-v1 :produces [a-normal-normal]))
        \\  (form :name a-normal-normal
        \\    (key :name x :type number :optional false)
        \\    (key :name y :type number :optional false)))
        \\(a :x 1)
        \\
    ;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 1), r.data_forest.len);
    const source_span = r.tree.spanOf(r.data_forest[0]);

    var found = false;
    for (r.diagnostics) |d| {
        if (d.code == .missing_required_key) {
            found = true;
            // Span chained home: identical to the source form's span, not
            // the manifest, not {0,0}.
            try std.testing.expectEqual(source_span.start, d.span.start);
            try std.testing.expectEqual(source_span.end, d.span.end);
        }
    }
    try std.testing.expect(found);
}

// ---------------------------------------------------------------------
// Provider extraction reaches the validator
//
// `validateDocument` runs the extraction pre-pass and then validates; the
// join between the two is one options field, and a missing one is
// invisible from either side — the pre-pass still ran, the validator
// still validated, and the only trace is that every provider-route source
// looks like an *absent* table entry rather than the answer the pre-pass
// actually recorded.
//
// The two are distinguishable by the message, which is why these assert
// on it: `Extraction.unavailable` carries a reason, an absent entry has
// none. Both paths emit `cross_ref_provider_unavailable`, so a code-only
// assertion here would pass with the table thrown away.
// ---------------------------------------------------------------------

/// A declaration-only provider: legal, and unrunnable on every host, so
/// this needs neither a wasm sidecar nor a plugin runtime.
const provider_doc: [:0]const u8 =
    \\(plugin :name probe :version "1.0.0"
    \\  (cross-ref-provider :name lines :description "One name per line.")
    \\  (form :name shader
    \\    (key :name name :type symbol :optional false)
    \\    (key :name src :type string :optional false))
    \\  (value-kind :name uniform-name
    \\    :underlying symbol
    \\    :cross-ref (cross-ref :target shader :provider lines))
    \\  (form :name bind
    \\    (key :name uniform :type uniform-name :optional false)))
    \\(shader :name main :src "u_time")
    \\(bind :uniform u_time)
    \\
;

test "provider extraction: the pre-pass's answer reaches the validator" {
    const a = std.testing.allocator;

    var r = try Host.validateDocument(a, provider_doc, .{});
    defer r.deinit();

    var found = false;
    for (r.diagnostics) |d| {
        if (d.code != .cross_ref_provider_unavailable) continue;
        found = true;
        // The table said *why*. An absent entry would have produced the
        // same code with the message stopping at `unchecked`.
        try std.testing.expect(std.mem.indexOf(u8, d.message, "nothing to run") != null);
    }
    try std.testing.expect(found);
}

test "provider extraction: an unknown member set is silent, not a miss" {
    // The poisoned-bucket rule, at the host boundary: the reference is
    // neither accepted nor reported. `cross-ref-provider-unavailable`
    // pins the same thing across the four hosts; this is the Zig-side
    // guard that keeps it from regressing between corpus runs.
    const a = std.testing.allocator;

    var r = try Host.validateDocument(a, provider_doc, .{});
    defer r.deinit();

    for (r.diagnostics) |d| try std.testing.expect(d.code != .not_cross_ref);
}

// ---------------------------------------------------------------------------
// `HostOptions.held_symbol` — the option at the host boundary.
//
// A document whose author is mid-keystroke, validated twice: once as a
// finished document (every axis reports) and once as a document being typed
// (nothing does). The pair is the whole contract, and the first half is what
// keeps the second from being "accept everything".
// ---------------------------------------------------------------------------

const held_doc: [:0]const u8 =
    \\(plugin :name hold :version "1.0.0"
    \\  (form :name kernel
    \\    (key :name name :type symbol))
    \\  (form :name warp
    \\    (key :name by :type kernel-ref)
    \\    (key :name amount :type number)
    \\    (key :name blend :type blend-mode :optional true))
    \\  (value-kind :name kernel-ref
    \\    :underlying symbol
    \\    :cross-ref (cross-ref :target kernel :name-key name))
    \\  (value-kind :name blend-mode
    \\    :underlying symbol
    \\    :members (member-set (member :name over) (member :name add))))
    \\
    \\(kernel :name flow)
    \\(warp :by _ :amount _ :blend _)
    \\
;

test "held: the ask's own document, without the option" {
    const a = std.testing.allocator;
    var r = try Host.validateDocument(a, held_doc, .{});
    defer r.deinit();

    // Three axes, three codes — exactly the transcript the ask filed.
    var saw_ref = false;
    var saw_underlying = false;
    var saw_member = false;
    for (r.diagnostics) |d| switch (d.code) {
        .not_cross_ref => saw_ref = true,
        .wrong_underlying => saw_underlying = true,
        .not_member => saw_member = true,
        else => {},
    };
    try std.testing.expect(saw_ref);
    try std.testing.expect(saw_underlying);
    try std.testing.expect(saw_member);
}

test "held: the same document with the option is clean" {
    const a = std.testing.allocator;
    var r = try Host.validateDocument(a, held_doc, .{ .held_symbol = "_" });
    defer r.deinit();

    for (r.diagnostics) |d| {
        std.debug.print("unexpected: {s}: {s}\n", .{ @tagName(d.code), d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);
    try std.testing.expect(!r.hasErrors());
}

test "held: two half-written forms do not collide at the host boundary" {
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name hold :version "1.0.0"
        \\  (form :name kernel
        \\    (key :name name :type symbol))
        \\  (value-kind :name kernel-ref
        \\    :underlying symbol
        \\    :cross-ref (cross-ref :target kernel :name-key name)))
        \\
        \\(kernel :name _)
        \\(kernel :name _)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .held_symbol = "_" });
    defer r.deinit();

    for (r.diagnostics) |d| try std.testing.expect(d.code != .duplicate_cross_ref_target);
    try std.testing.expect(!r.hasErrors());
}

test "held: the overlay the host hands back resolves a held key to its default" {
    // The other half of the feature, end to end: `HostOptions.held_symbol`
    // reaches `materializeDefaults`, so pairing `tree` with
    // `materialized_defaults` through `EffectiveView.initHeld` answers
    // `.default` rather than the author's `_`.
    const EffectiveView = sjon.EffectiveView.EffectiveView;
    const a = std.testing.allocator;
    const src: [:0]const u8 =
        \\(plugin :name p :version "1.0.0"
        \\  (form :name scene
        \\    (key :name fps :type number :default 60 :optional true)))
        \\(scene :fps _)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .held_symbol = "_" });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());

    var form_idx: ?Ast.NodeIndex = null;
    for (r.data_forest) |idx| {
        if (r.tree.tagOf(idx) == .form) form_idx = idx;
    }
    const view = EffectiveView.initHeld(&r.tree, &r.materialized_defaults, "_");
    const ev = view.getEffectiveValue(form_idx.?, "fps").?;
    try std.testing.expect(ev == .default);
    try std.testing.expectEqual(@as(f64, 60), ev.default.value.number);
    try std.testing.expect(view.isHeld(form_idx.?, "fps"));
}

// ---------------------------------------------------------------------------
// Carrying an author subtree through the staged pipeline (ask 28, verdict
// ruling 3). `test/carry-v1` reads `:value` through `LoweringInput.subtree`
// and carries the author's node into `(out :value <carry>)`; the four tests
// below are the end-to-end proof the pass-level tests cannot give: the copy
// lands in `lowering_stages[0].tree` at the author's own span, the final
// forest pass is clean, `Expr.eval` resolves it against that stage tree,
// eject prints the pinned core text, a second layer can carry the copy
// again without losing the original span, and carrying one `:name`-bearing
// node into two forms is the copy-not-move consequence.
// ---------------------------------------------------------------------------

/// The value node paired with `key` on `form`, or null when the form does
/// not carry that key.
fn kvpairValueOf(tree: *const Ast.Tree, form: Ast.NodeIndex, key: []const u8) ?Ast.NodeIndex {
    if (tree.tagOf(form) != .form) return null;
    for (tree.formHeader(form).children) |child| {
        if (tree.tagOf(child) != .kvpair) continue;
        const kv = tree.kvpairHeader(child);
        if (std.mem.eql(u8, kv.key, key)) return kv.value;
    }
    return null;
}

const CARRY_STAGE_MANIFEST =
    \\(plugin :name carry :version "1.0.0"
    \\  (form :name verb
    \\    (key :name value :type number :optional false)
    \\    :lowering (lowering :hook test/carry-v1 :produces [out]))
    \\  (form :name out
    \\    (key :name value :type number :optional false)))
    \\(verb :value (clamp (/ elapsed 2) 0 1))
    \\
;

test "D8-carry: the staged pipeline carries the author expression, and it evaluates in the stage tree" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_carry_v1);

    var r = try Host.validateDocument(a, CARRY_STAGE_MANIFEST, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());
    try std.testing.expectEqual(@as(usize, 1), r.lowering_stages.len);

    const verb = r.data_forest[0];
    const source_value = kvpairValueOf(&r.tree, verb, "value") orelse return error.TestNoSourceValue;
    const source_span = r.tree.spanOf(source_value);

    const stage = r.lowering_stages[0];
    try std.testing.expectEqual(@as(usize, 1), stage.tree.root.len);
    const root = stage.tree.root[0];
    try std.testing.expectEqualStrings("out", stage.tree.formHeader(root).head);

    // The copy lands at the author's own span, in the stage's tree.
    const copied = kvpairValueOf(&stage.tree, root, "value") orelse return error.TestNoCopiedValue;
    try std.testing.expectEqual(Ast.Tag.form, stage.tree.tagOf(copied));
    try std.testing.expectEqualStrings("clamp", stage.tree.formHeader(copied).head);
    const copied_span = stage.tree.spanOf(copied);
    try std.testing.expectEqual(source_span.start, copied_span.start);
    try std.testing.expectEqual(source_span.end, copied_span.end);

    // Machine integration: the copy is a real node in the stage tree, so
    // `Expr.eval` over that tree resolves `elapsed` from the env and
    // computes `(clamp (/ 1 2) 0 1)` = 0.5.
    const eval_schema = sjon.Schema.Schema.init(&.{sjon.plugins.core.plugin});
    const bindings = [_]Expr.Env.Binding{.{ .name = "elapsed", .value = .{ .number = 1 } }};
    const env: Expr.Env = .{ .bindings = &bindings };
    var res = try Expr.eval(a, &stage.tree, copied, &env, eval_schema);
    defer res.deinit();
    const got: f64 = switch (res.value) {
        .number => |n| n,
        .integer_i64 => |i| @floatFromInt(i),
        .integer_u64 => |u| @floatFromInt(u),
        else => return error.TestNotNumber,
    };
    try std.testing.expectApproxEqAbs(@as(f64, 0.5), got, 1e-12);
}

test "D8-carry: ejecting layer 0 prints the carried expression as pinned core text" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_carry_v1);

    var r = try Host.validateDocument(a, CARRY_STAGE_MANIFEST, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());

    const ejected = try ejectEmittedText(a, r.lowering_stages[0], r.data_forest[0]);
    defer ejected.deinit();
    try std.testing.expectEqualStrings("(out :value (clamp (/ elapsed 2) 0 1))\n", ejected.data);
}

const CARRY_FORWARD_MANIFEST =
    \\(plugin :name carry2 :version "1.0.0"
    \\  (form :name verb
    \\    (key :name value :type number :optional false)
    \\    :lowering (lowering :hook test/carry-v1 :produces [out]))
    \\  (form :name out
    \\    (key :name value :type number :optional false)
    \\    :lowering (lowering :hook test/carry-forward-v1 :produces [done]))
    \\  (form :name done
    \\    (key :name value :type number :optional false)))
    \\(verb :value (clamp (/ elapsed 2) 0 1))
    \\
;

test "D8-carry: a second-layer carry preserves the original author spans" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_carry_v1);
    try registry.register(a, Lowering_test_hooks.test_carry_forward_v1);

    var r = try Host.validateDocument(a, CARRY_FORWARD_MANIFEST, .{ .lowering_registry = &registry });
    defer r.deinit();
    try std.testing.expect(!r.hasErrors());
    try std.testing.expectEqual(@as(usize, 2), r.lowering_stages.len);

    const source_value = kvpairValueOf(&r.tree, r.data_forest[0], "value") orelse return error.TestNoSourceValue;
    const source_span = r.tree.spanOf(source_value);

    // Layer 0's copy keeps the author's span.
    const stage0 = r.lowering_stages[0];
    const out_root = stage0.tree.root[0];
    try std.testing.expectEqualStrings("out", stage0.tree.formHeader(out_root).head);
    const out_value = kvpairValueOf(&stage0.tree, out_root, "value") orelse return error.TestNoOutValue;
    const out_span = stage0.tree.spanOf(out_value);
    try std.testing.expectEqual(source_span.start, out_span.start);
    try std.testing.expectEqual(source_span.end, out_span.end);

    // Layer 1 carries the copy again; the span still indexes the original
    // author bytes, not the layer-0 form.
    const stage1 = r.lowering_stages[1];
    const done_root = stage1.tree.root[0];
    try std.testing.expectEqualStrings("done", stage1.tree.formHeader(done_root).head);
    const done_value = kvpairValueOf(&stage1.tree, done_root, "value") orelse return error.TestNoDoneValue;
    try std.testing.expectEqual(Ast.Tag.form, stage1.tree.tagOf(done_value));
    try std.testing.expectEqualStrings("clamp", stage1.tree.formHeader(done_value).head);
    const done_span = stage1.tree.spanOf(done_value);
    try std.testing.expectEqual(source_span.start, done_span.start);
    try std.testing.expectEqual(source_span.end, done_span.end);
}

const CARRY_TWICE_MANIFEST =
    \\(plugin :name dup :version "1.0.0"
    \\  (value-kind :name named-ref :underlying symbol
    \\    :cross-ref (cross-ref :target named))
    \\  (form :name named
    \\    (key :name name :type symbol :optional false))
    \\  (form :name verb
    \\    (key :name item :type form :optional false)
    \\    :lowering (lowering :hook test/carry-twice-v1 :produces [out]))
    \\  (form :name out
    \\    (key :name item :type form :optional false)))
    \\(verb :item (named :name x))
    \\
;

test "D8-carry: carrying the same named subtree twice is duplicate_cross_ref_target" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_carry_twice_v1);

    var r = try Host.validateDocument(a, CARRY_TWICE_MANIFEST, .{ .lowering_registry = &registry });
    defer r.deinit();

    // Copy, not move: the same `(named :name x)` node becomes two forms, so
    // the final forest pass registers `x` twice in one bucket.
    var duplicates: usize = 0;
    for (r.diagnostics) |d| {
        if (d.code == .duplicate_cross_ref_target) duplicates += 1;
    }
    try std.testing.expect(duplicates > 0);
}

// ---------------------------------------------------------------------------
// Schema-only document preparation (prepareSchema) — the seam a native editor
// context uses to compose `baseline ++ document` declarations without running
// the executable pipeline. The tree and document plugin results are retained;
// the baseline preload stays borrowed; only `core` is prepended, exactly once.
// ---------------------------------------------------------------------------

fn expectSchemaForm(schema: sjon.Schema.Schema, name: []const u8) !void {
    switch (schema.lookupForm(name, null)) {
        .found => {},
        else => return error.TestExpectedForm,
    }
}

test "prepareSchema: inline and resolved declarations compose after the baseline" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRootPath(a, &tmp.sub_path);
    defer a.free(root);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "resolved.sjon",
        .data =
        \\(plugin :name resolved :version "1.0.0"
        \\  (form :name resolved-form (key :name a :type number :optional false)))
        ,
    });

    const baseline_sources = [_][:0]const u8{
        \\(plugin :name baseline :version "1.0.0"
        \\  (form :name baseline-form (key :name a :type number :optional false)))
        ,
    };
    var baseline = try Host.preloadSchema(a, &baseline_sources);
    defer baseline.deinit();

    const doc: [:0]const u8 =
        \\(plugin :name inline :version "1.0.0"
        \\  (form :name inline-form (key :name a :type number :optional false)))
        \\(use-plugin "resolved" :path "resolved.sjon")
        \\
    ;

    var prepared = try Host.prepareSchema(a, doc, .{
        .preloaded = &baseline,
        .project_root = root,
        .io = std.testing.io,
    });
    defer prepared.deinit();

    try std.testing.expect(prepared.has_directives);
    try std.testing.expectEqual(@as(usize, 3), prepared.user_schema.plugins.len);
    try std.testing.expectEqualStrings("baseline", prepared.user_schema.plugins[0].name);
    try std.testing.expectEqualStrings("inline", prepared.user_schema.plugins[1].name);
    try std.testing.expectEqualStrings("resolved", prepared.user_schema.plugins[2].name);
    try expectSchemaForm(prepared.user_schema, "baseline-form");
    try expectSchemaForm(prepared.user_schema, "inline-form");
    try expectSchemaForm(prepared.user_schema, "resolved-form");

    // Document-loaded only: the inline declaration then the resolved reference.
    try std.testing.expectEqual(@as(usize, 2), prepared.plugin_results.len);
    try std.testing.expectEqualStrings("inline", prepared.plugin_results[0].plugin.name);
    try std.testing.expectEqualStrings("resolved", prepared.plugin_results[1].plugin.name);
    try std.testing.expectEqual(@as(usize, 0), prepared.diagnostics.len);
}

test "prepareSchema: core is prepended once and the baseline remains borrowed" {
    const a = std.testing.allocator;

    const baseline_sources = [_][:0]const u8{
        \\(plugin :name baseline :version "1.0.0"
        \\  (form :name baseline-form (key :name a :type number :optional false)))
        ,
    };
    var baseline = try Host.preloadSchema(a, &baseline_sources);
    defer baseline.deinit();

    const doc: [:0]const u8 =
        \\(plugin :name inline :version "1.0.0"
        \\  (form :name inline-form (key :name a :type number :optional false)))
        \\
    ;

    {
        var prepared = try Host.prepareSchema(a, doc, .{ .preloaded = &baseline });
        defer prepared.deinit();

        // User schema is preloaded ++ document; no core.
        try std.testing.expectEqual(@as(usize, 2), prepared.user_schema.plugins.len);
        try std.testing.expectEqualStrings("baseline", prepared.user_schema.plugins[0].name);
        try std.testing.expectEqualStrings("inline", prepared.user_schema.plugins[1].name);

        // Validation schema is core ++ preloaded ++ document: core appears once.
        try std.testing.expectEqual(@as(usize, 3), prepared.validation_schema.plugins.len);
        try std.testing.expectEqualStrings("core", prepared.validation_schema.plugins[0].name);
        var core_count: usize = 0;
        for (prepared.validation_schema.plugins) |p| {
            if (std.mem.eql(u8, p.name, "core")) core_count += 1;
        }
        try std.testing.expectEqual(@as(usize, 1), core_count);

        // Borrowed, not copied: the baseline plugin's string storage is the
        // same storage the preload owns.
        try std.testing.expectEqual(baseline.plugins[0].name.ptr, prepared.user_schema.plugins[0].name.ptr);
        try std.testing.expectEqual(baseline.plugins[0].name.ptr, prepared.validation_schema.plugins[1].name.ptr);
    }

    // The preload is still alive and usable after the preparation deinit.
    try std.testing.expectEqualStrings("baseline", baseline.plugins[0].name);
    try expectSchemaForm(baseline.schema, "baseline-form");
}

test "prepareSchema: malformed directives set has_directives and retain current-source diagnostics" {
    const a = std.testing.allocator;
    const doc: [:0]const u8 = "(plugin)\n(use-plugin)\n";

    var prepared = try Host.prepareSchema(a, doc, .{});
    defer prepared.deinit();

    // Both roots are directives even though neither is well formed.
    try std.testing.expect(prepared.has_directives);
    try std.testing.expect(prepared.diagnostics.len > 0);
    for (prepared.diagnostics) |d| {
        try std.testing.expectEqual(Host.Phase.manifest, d.phase);
        try std.testing.expectEqual(Ast.Diagnostic.Severity.err, d.severity);
        try std.testing.expect(d.span.start <= doc.len);
        try std.testing.expect(d.span.end <= doc.len);
    }
}

test "prepareSchema: resolved dependencies survive failed manifest loads" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRootPath(a, &tmp.sub_path);
    defer a.free(root);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "bad.sjon",
        .data = "(not-a-plugin)\n",
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "good.sjon",
        .data =
        \\(plugin :name good :version "1.0.0"
        \\  (form :name good-form (key :name a :type number :optional false)))
        ,
    });

    const doc: [:0]const u8 =
        \\(use-plugin "bad" :path "bad.sjon")
        \\(use-plugin "good" :path "good.sjon")
        \\
    ;

    var prepared = try Host.prepareSchema(a, doc, .{
        .project_root = root,
        .io = std.testing.io,
    });
    defer prepared.deinit();

    const bad_path = try a.print("{s}/bad.sjon", .{root});
    defer a.free(bad_path);
    const good_path = try a.print("{s}/good.sjon", .{root});
    defer a.free(good_path);

    // Both paths are recorded even though only one manifest loaded.
    try std.testing.expectEqual(@as(usize, 2), prepared.dependencies.len);
    try std.testing.expectEqualStrings(bad_path, prepared.dependencies[0].source_path);
    try std.testing.expectEqualStrings(good_path, prepared.dependencies[1].source_path);

    try std.testing.expectEqual(@as(usize, 1), prepared.plugin_results.len);
    try std.testing.expectEqualStrings("good", prepared.plugin_results[0].plugin.name);

    var saw_error = false;
    for (prepared.diagnostics) |d| {
        if (d.severity == .err) saw_error = true;
    }
    try std.testing.expect(saw_error);
}

test "prepareSchema: resolver root is the supplied marker directory" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRootPath(a, &tmp.sub_path);
    defer a.free(root);

    try tmp.dir.createDirPath(std.testing.io, "schemas");
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "schemas/shapes.sjon",
        .data =
        \\(plugin :name shapes :version "1.0.0"
        \\  (form :name circle (key :name r :type number :optional false)))
        ,
    });

    const doc: [:0]const u8 = "(use-plugin \"shapes\" :path \"schemas/shapes.sjon\")\n";
    var prepared = try Host.prepareSchema(a, doc, .{
        .project_root = root,
        .io = std.testing.io,
    });
    defer prepared.deinit();

    const expected = try a.print("{s}/schemas/shapes.sjon", .{root});
    defer a.free(expected);

    try std.testing.expectEqual(@as(usize, 1), prepared.plugin_results.len);
    try std.testing.expectEqualStrings("shapes", prepared.plugin_results[0].plugin.name);
    try std.testing.expectEqual(@as(usize, 1), prepared.dependencies.len);
    try std.testing.expectEqualStrings(expected, prepared.dependencies[0].source_path);
    try expectSchemaForm(prepared.user_schema, "circle");
}

test "prepareSchema: inline-only preparation does not read the project file" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRootPath(a, &tmp.sub_path);
    defer a.free(root);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sjon-project.sjon",
        .data = "(not-a-project :plugins [])\n",
    });
    const project_file = try a.print("{s}/sjon-project.sjon", .{root});
    defer a.free(project_file);

    const doc: [:0]const u8 =
        \\(plugin :name inline :version "1.0.0"
        \\  (form :name inline-form (key :name a :type number :optional false)))
        \\
    ;

    const options: Host.HostOptions = .{
        .project_root = root,
        .project_file = project_file,
        .io = std.testing.io,
    };

    // The same options through the executable pipeline do read the project
    // file, which is what makes the schema-only skip observable.
    var full = try Host.validateDocument(a, doc, options);
    defer full.deinit();
    try std.testing.expect(full.diagnostics.len > 0);

    var prepared = try Host.prepareSchema(a, doc, options);
    defer prepared.deinit();
    try std.testing.expectEqual(@as(usize, 0), prepared.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 1), prepared.plugin_results.len);
    try std.testing.expectEqual(@as(usize, 0), prepared.dependencies.len);
}

test "prepareSchema: explicit references retain applicable project diagnostics" {
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmpRootPath(a, &tmp.sub_path);
    defer a.free(root);

    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "shapes.sjon",
        .data =
        \\(plugin :name shapes :version "1.0.0"
        \\  (form :name circle (key :name r :type number :optional false)))
        ,
    });
    try tmp.dir.writeFile(std.testing.io, .{
        .sub_path = "sjon-project.sjon",
        .data = "(project :plugins [\"missing.sjon\"])\n",
    });
    const project_file = try a.print("{s}/sjon-project.sjon", .{root});
    defer a.free(project_file);

    const doc: [:0]const u8 = "(use-plugin \"shapes\" :path \"shapes.sjon\")\n";
    var prepared = try Host.prepareSchema(a, doc, .{
        .project_root = root,
        .project_file = project_file,
        .io = std.testing.io,
    });
    defer prepared.deinit();

    try std.testing.expectEqual(@as(usize, 1), prepared.plugin_results.len);
    try std.testing.expectEqualStrings("shapes", prepared.plugin_results[0].plugin.name);

    var saw_project_error = false;
    for (prepared.diagnostics) |d| {
        if (d.phase != .manifest or d.severity != .err) continue;
        if (std.mem.indexOf(u8, d.message, "missing.sjon") != null) saw_project_error = true;
    }
    try std.testing.expect(saw_project_error);
}

// ---------------------------------------------------------------------------
// P5 Task 2: identity projection onto `HostResult.identities`.
//
// The contract under test has three legs:
//   * a resolved row's address must be spendable — `Edit.resolvePath`
//     walks it back to the very form that carries the row's symbol under
//     the fixture's declared name key (the differential below);
//   * ambiguity is a first-class outcome with `address == null` — a
//     duplicate name, an ambiguous parent prefix, or two sites landing on
//     one public key never falls back to a first-wins position;
//   * a row is keyed by `(registry, stable scope prefixes, symbol)` only —
//     never by root index, AST offset, or `ScopeId` encoding.
//
// One cross-ref kind per target form per manifest, deliberately: two
// kinds over the same target re-register the same name into the same
// canonical bucket and turn every clean fixture ambiguous.
// ---------------------------------------------------------------------------

/// `probe/kernel` on a custom `:name-key id`, with an `:acyclic` edge
/// route (`:next`) and an open `wrap` form so targets can sit at root,
/// keyword, and vector positions.
const IDENTITY_ID_MANIFEST: [:0]const u8 =
    \\(plugin :name probe :version "1.0.0"
    \\  (value-kind :name kernel-id :underlying symbol
    \\    :cross-ref (cross-ref :target kernel :name-key id :acyclic true))
    \\  (form :name kernel
    \\    (key :name id :type symbol :optional false)
    \\    (key :name next :type kernel-id :optional true))
    \\  (form :name wrap :open true))
    \\
;

/// `probe/kernel` and `probe/cue` on the default `:name` key, plus a
/// provider-routed `probe/shader` (which records no identity even when
/// its extraction never runs).
const IDENTITY_NAME_MANIFEST: [:0]const u8 =
    \\(plugin :name probe :version "1.0.0"
    \\  (value-kind :name kernel-ref :underlying symbol
    \\    :cross-ref (cross-ref :target kernel))
    \\  (value-kind :name cue-ref :underlying symbol
    \\    :cross-ref (cross-ref :target cue))
    \\  (value-kind :name uniform-name :underlying symbol
    \\    :cross-ref (cross-ref :target shader :provider lines))
    \\  (cross-ref-provider :name lines :description "One name per line.")
    \\  (form :name kernel (key :name name :type symbol :optional true))
    \\  (form :name cue (key :name name :type symbol :optional false))
    \\  (form :name shader
    \\    (key :name name :type symbol :optional false)
    \\    (key :name src :type string :optional false))
    \\  (form :name wrap :open true))
    \\
;

/// A defaulted `:name` registers for lookup but is not an identity.
const IDENTITY_DEFAULT_MANIFEST: [:0]const u8 =
    \\(plugin :name scene :version "1.0.0"
    \\  (value-kind :name actor-ref :underlying symbol
    \\    :cross-ref (cross-ref :target actor :name-key name))
    \\  (form :name actor
    \\    (key :name name :type symbol :default ada :optional true)))
    \\
;

/// Lexical scopes: `music/phrase` names live inside a `music/piece`
/// scope-opener, and pieces nest (a piece inside a piece composes
/// prefixes) because `piece-ref` itself declares `:scope piece`. The
/// piece carries its identity on a custom `:name-key title` and
/// additionally feeds a target group (`[piece hold]`), so one parent
/// form can hold two stable identities.
const IDENTITY_SCOPE_MANIFEST: [:0]const u8 =
    \\(plugin :name music :version "1.0.0"
    \\  (value-kind :name phrase-name :underlying symbol
    \\    :cross-ref (cross-ref :target phrase :scope piece))
    \\  (value-kind :name piece-ref :underlying symbol
    \\    :cross-ref (cross-ref :target piece :name-key title :scope piece))
    \\  (value-kind :name duo-ref :underlying symbol
    \\    :cross-ref (cross-ref :target [piece hold]))
    \\  (form :name phrase (key :name name :type symbol :optional false))
    \\  (form :name piece :open true
    \\    (key :name title :type symbol :optional true)
    \\    (key :name name :type symbol :optional true))
    \\  (form :name hold (key :name name :type symbol :optional false)))
    \\
;

/// Lowering fixture: `(carrier …)` lowers away into `(carrier-normal …)`,
/// so the source tree and the layer tree can each hold a same-shaped
/// target. Identity addresses must come from the source tree only.
const IDENTITY_LOWERING_MANIFEST: [:0]const u8 =
    \\(plugin :name refs :version "1.0.0"
    \\  (value-kind :name producer-ref :underlying symbol
    \\    :cross-ref (cross-ref :target carrier-normal))
    \\  (form :name carrier
    \\    :lowering (lowering :hook test/identity-v1 :produces [carrier-normal])
    \\    (key :name name :type symbol))
    \\  (form :name carrier-normal
    \\    (key :name name :type symbol)))
    \\
;

/// One wanted `{registry, symbol}` entry in a row's scope prefix array.
const ScopeWant = struct { registry: []const u8, symbol: []const u8 };

fn identityKeyMatches(
    row: Host.IdentityRow,
    registry: []const u8,
    scope: []const ScopeWant,
    symbol: []const u8,
) bool {
    if (!std.mem.eql(u8, row.registry, registry)) return false;
    if (!std.mem.eql(u8, row.symbol, symbol)) return false;
    if (row.scope.len != scope.len) return false;
    for (row.scope, scope) |got, want| {
        if (!std.mem.eql(u8, got.registry, want.registry)) return false;
        if (!std.mem.eql(u8, got.symbol, want.symbol)) return false;
    }
    return true;
}

fn findIdentity(
    rows: []const Host.IdentityRow,
    registry: []const u8,
    scope: []const ScopeWant,
    symbol: []const u8,
) ?Host.IdentityRow {
    for (rows) |row| {
        if (identityKeyMatches(row, registry, scope, symbol)) return row;
    }
    return null;
}

fn expectStepsEqual(want: []const Edit.Step, got: []const Edit.Step) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        switch (w) {
            .key => |k| {
                try std.testing.expect(g == .key);
                try std.testing.expectEqualStrings(k, g.key);
            },
            .index => |i| try std.testing.expectEqual(i, g.index),
        }
    }
}

/// The differential: spend a resolved row's address through
/// `Edit.resolvePath` and require the node it names to be the form that
/// carries the row's symbol under `name_key`. An address that does not
/// walk back to the declared name — a sibling, a parent, a wrong-tree
/// node — fails here.
fn expectIdentityRoundTrip(
    r: *const Host.HostResult,
    row: Host.IdentityRow,
    name_key: []const u8,
) !void {
    const addr = row.address orelse return error.TestExpectedResolvedRow;
    try std.testing.expect(addr.root < r.tree.root.len);
    var buf: [Edit.MAX_EDIT_PATH_DEPTH]std.json.Value = undefined;
    try std.testing.expect(addr.path.len <= buf.len);
    for (addr.path, 0..) |step, i| buf[i] = step.toJsonValue();
    const node = try Edit.resolvePath(&r.tree, r.tree.root[addr.root], buf[0..addr.path.len]);
    try std.testing.expectEqual(Ast.Tag.form, r.tree.tagOf(node));
    var found = false;
    for (r.tree.formHeader(node).children) |ch| {
        if (r.tree.tagOf(ch) != .kvpair) continue;
        const kv = r.tree.kvpairHeader(ch);
        if (!std.mem.eql(u8, kv.key, name_key)) continue;
        found = true;
        try std.testing.expectEqual(Ast.Tag.symbol, r.tree.tagOf(kv.value));
        try std.testing.expectEqualStrings(row.symbol, r.tree.symbolText(kv.value));
    }
    try std.testing.expect(found);
}

/// Every resolved row in `r` round-trips under `name_key` — the loop
/// form of the differential, used by every fixture below.
fn expectAllIdentitiesRoundTrip(
    r: *const Host.HostResult,
    name_key: []const u8,
) !void {
    for (r.identities) |row| {
        if (row.status != .resolved) continue;
        try expectIdentityRoundTrip(r, row, name_key);
    }
}

/// The music fixture declares two name keys: `music/piece` rows are
/// named through the custom `:title`, every other registry through
/// `:name` (including the group bucket, whose spec kept the default).
fn expectMusicRoundTrip(r: *const Host.HostResult) !void {
    for (r.identities) |row| {
        if (row.status != .resolved) continue;
        const key = if (std.mem.eql(u8, row.registry, "music/piece")) "title" else "name";
        try expectIdentityRoundTrip(r, row, key);
    }
}

/// Index of the root form whose head is `head`, failing the test when no
/// root matches — the fixtures all know their root shapes.
fn rootIndexOf(r: *const Host.HostResult, head: []const u8) !u32 {
    for (r.tree.root, 0..) |root, i| {
        if (r.tree.tagOf(root) != .form) continue;
        if (std.mem.eql(u8, r.tree.formHeader(root).head, head)) return @intCast(i);
    }
    return error.TestRootNotFound;
}

/// Index of the first root form carrying `value` under kvpair `key` —
/// for fixtures whose same-headed roots differ only by name (three
/// `(kernel …)` roots are not distinguishable by head).
fn rootIndexByNameValue(r: *const Host.HostResult, key: []const u8, value: []const u8) !u32 {
    for (r.tree.root, 0..) |root, i| {
        if (r.tree.tagOf(root) != .form) continue;
        for (r.tree.formHeader(root).children) |ch| {
            if (r.tree.tagOf(ch) != .kvpair) continue;
            const kv = r.tree.kvpairHeader(ch);
            if (!std.mem.eql(u8, kv.key, key)) continue;
            if (r.tree.tagOf(kv.value) != .symbol) continue;
            if (std.mem.eql(u8, r.tree.symbolText(kv.value), value)) return @intCast(i);
        }
    }
    return error.TestRootNotFound;
}

test "Host identities: resolved rows round-trip to the same declared name" {
    const a = std.testing.allocator;
    const src: [:0]const u8 = IDENTITY_ID_MANIFEST ++
        \\(kernel :id flow)
        \\(wrap :kw (kernel :id kwchild) [9 (kernel :id vecchild)])
        \\(kernel :id a :next b)
        \\(kernel :id b)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);

    // Five resolved rows, none ambiguous: the root target, the keyword
    // child, the vector element, and the two acyclic-edge targets.
    try std.testing.expectEqual(@as(usize, 5), r.identities.len);
    for (r.identities) |row| {
        try std.testing.expectEqual(Host.IdentityStatus.resolved, row.status);
        try std.testing.expect(row.address != null);
        try std.testing.expectEqual(@as(usize, 0), row.scope.len);
        try std.testing.expectEqualStrings("probe/kernel", row.registry);
    }

    // Exact addresses: a root, a keyword child, a vector element. The
    // vector is wrap's positional child 0 — the kernel form is the `:kw`
    // pair's value, not a positional — so the vector element's path is
    // [0, 1].
    const wrap_root = try rootIndexOf(&r, "wrap");
    const flow_row = findIdentity(r.identities, "probe/kernel", &.{}, "flow").?;
    try std.testing.expectEqual(try rootIndexByNameValue(&r, "id", "flow"), flow_row.address.?.root);
    try expectStepsEqual(&.{}, flow_row.address.?.path);

    const kw_row = findIdentity(r.identities, "probe/kernel", &.{}, "kwchild").?;
    try std.testing.expectEqual(wrap_root, kw_row.address.?.root);
    try expectStepsEqual(&.{.{ .key = "kw" }}, kw_row.address.?.path);

    const vec_row = findIdentity(r.identities, "probe/kernel", &.{}, "vecchild").?;
    try std.testing.expectEqual(wrap_root, vec_row.address.?.root);
    try expectStepsEqual(&.{ .{ .index = 0 }, .{ .index = 1 } }, vec_row.address.?.path);

    // The claim itself: every resolved address walks back to the form
    // carrying its symbol under the declared `:name-key id`.
    try expectAllIdentitiesRoundTrip(&r, "id");
}

test "Host identities: ambiguous rows have no address and absent names are not found" {
    const a = std.testing.allocator;

    // Duplicates, anonymous, non-symbol, held, undeclared-key, and
    // provider-route forms in one document. The `twin` form's two
    // `:name` pairs are the single-site ambiguity: one registration
    // attempt whose key the duplicate pair alone makes ambiguous.
    const src: [:0]const u8 = IDENTITY_NAME_MANIFEST ++
        \\(kernel :name flow)
        \\(kernel :name flow)
        \\(kernel :name twin :name twin2)
        \\(kernel)
        \\(kernel :name "quoted")
        \\(kernel :name 3)
        \\(wrap :name notatarget)
        \\(shader :name main :src "u_time")
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();

    // Exactly two public rows, both ambiguous with no address — the
    // two-site duplicate (`flow`) and the single-site duplicate-pair
    // (`twin`). No resolved duplicate survives and no first-wins
    // fallback position appears.
    try std.testing.expectEqual(@as(usize, 2), r.identities.len);
    const flow = findIdentity(r.identities, "probe/kernel", &.{}, "flow").?;
    const twin = findIdentity(r.identities, "probe/kernel", &.{}, "twin").?;
    try std.testing.expectEqual(Host.IdentityStatus.ambiguous, flow.status);
    try std.testing.expectEqual(Host.IdentityStatus.ambiguous, twin.status);
    try std.testing.expect(flow.address == null);
    try std.testing.expect(twin.address == null);
    for (r.identities) |row| {
        try std.testing.expectEqual(Host.IdentityStatus.ambiguous, row.status);
        try std.testing.expect(row.address == null);
    }

    // An absent name is *not found* — no row, not an error and not an
    // invented entry.
    try std.testing.expect(findIdentity(r.identities, "probe/kernel", &.{}, "missing") == null);
    try std.testing.expect(findIdentity(r.identities, "probe/kernel", &.{}, "twin2") == null);

    // The pre-existing duplicate report is the only cross-ref outcome.
    var dup_count: usize = 0;
    for (r.diagnostics) |d| {
        if (d.code == .duplicate_cross_ref_target) dup_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), dup_count);

    // An absent name is *not found* — no row, not an error and not an
    // invented entry.
    try std.testing.expect(findIdentity(r.identities, "probe/kernel", &.{}, "missing") == null);

    // Held spelling: not a name, so no row at all.
    {
        const held_src: [:0]const u8 = IDENTITY_NAME_MANIFEST ++
            \\(kernel :name _)
            \\
        ;
        var hr = try Host.validateDocument(a, held_src, .{ .held_symbol = "_" });
        defer hr.deinit();
        try std.testing.expectEqual(@as(usize, 0), hr.identities.len);
    }

    // Default-only names register for lookup but contribute no row; the
    // author-written sibling beside one is the control that the defaulted
    // name really was in play.
    {
        const def_src: [:0]const u8 = IDENTITY_DEFAULT_MANIFEST ++
            \\(actor :name ada2)
            \\(actor)
            \\
        ;
        var dr = try Host.validateDocument(a, def_src, .{});
        defer dr.deinit();
        try std.testing.expectEqual(@as(usize, 1), dr.identities.len);
        try std.testing.expect(identityKeyMatches(dr.identities[0], "scene/actor", &.{}, "ada2"));
        try std.testing.expectEqual(Host.IdentityStatus.resolved, dr.identities[0].status);
        try expectAllIdentitiesRoundTrip(&dr, "name");
    }
}

test "Host identities: scope_form uses stable parent prefixes" {
    const a = std.testing.allocator;

    // Two same-named phrases under differently named piece scopes: the
    // scope prefix is the parent's stable `{registry, symbol}`, never an
    // AST offset or ScopeId encoding.
    {
        const src: [:0]const u8 = IDENTITY_SCOPE_MANIFEST ++
            \\(piece :title left (phrase :name p0))
            \\(piece :title right (phrase :name p0))
            \\
        ;
        var r = try Host.validateDocument(a, src, .{});
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);

        try std.testing.expectEqual(@as(usize, 4), r.identities.len);
        const left_scope = [_]ScopeWant{.{ .registry = "music/piece", .symbol = "left" }};
        const right_scope = [_]ScopeWant{.{ .registry = "music/piece", .symbol = "right" }};
        const left_row = findIdentity(r.identities, "music/phrase", &left_scope, "p0").?;
        const right_row = findIdentity(r.identities, "music/phrase", &right_scope, "p0").?;
        try std.testing.expectEqual(Host.IdentityStatus.resolved, left_row.status);
        try std.testing.expectEqual(Host.IdentityStatus.resolved, right_row.status);
        try std.testing.expect(left_row.address != null);
        try std.testing.expect(right_row.address != null);

        // The custom parent name key (`:title`) drives the prefix, and
        // the parents themselves resolve at document scope.
        try std.testing.expect(findIdentity(r.identities, "music/piece", &.{}, "left") != null);
        try std.testing.expect(findIdentity(r.identities, "music/piece", &.{}, "right") != null);

        try expectMusicRoundTrip(&r);
    }

    // Nested scopes stack outermost-first.
    {
        const src: [:0]const u8 = IDENTITY_SCOPE_MANIFEST ++
            \\(piece :title outer (piece :title inner (phrase :name p0)))
            \\
        ;
        var r = try Host.validateDocument(a, src, .{});
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);

        const nested = [_]ScopeWant{
            .{ .registry = "music/piece", .symbol = "outer" },
            .{ .registry = "music/piece", .symbol = "inner" },
        };
        const p0 = findIdentity(r.identities, "music/phrase", &nested, "p0").?;
        try std.testing.expectEqual(Host.IdentityStatus.resolved, p0.status);
        // The inner piece's own row carries the outer prefix.
        const outer_scope = [_]ScopeWant{.{ .registry = "music/piece", .symbol = "outer" }};
        try std.testing.expect(findIdentity(r.identities, "music/piece", &outer_scope, "inner") != null);
        try std.testing.expect(findIdentity(r.identities, "music/piece", &.{}, "outer") != null);
        try expectMusicRoundTrip(&r);
    }

    // A parent participating in two registries yields both stable
    // prefixes without merging them.
    {
        const src: [:0]const u8 = IDENTITY_SCOPE_MANIFEST ++
            \\(piece :title twin :name twin2 (phrase :name p0))
            \\(hold :name h2)
            \\
        ;
        var r = try Host.validateDocument(a, src, .{});
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);

        const own_scope = [_]ScopeWant{.{ .registry = "music/piece", .symbol = "twin" }};
        const group_scope = [_]ScopeWant{.{ .registry = "music/hold music/piece", .symbol = "twin2" }};
        try std.testing.expect(findIdentity(r.identities, "music/phrase", &own_scope, "p0") != null);
        try std.testing.expect(findIdentity(r.identities, "music/phrase", &group_scope, "p0") != null);
        // Both prefixes name the same parent form, so both rows resolve
        // to the same address — two distinct public keys, not one merged
        // prefix and not an ambiguity.
        var p0_rows: usize = 0;
        for (r.identities) |row| {
            if (std.mem.eql(u8, row.registry, "music/phrase") and std.mem.eql(u8, row.symbol, "p0")) {
                p0_rows += 1;
                try std.testing.expectEqual(Host.IdentityStatus.resolved, row.status);
                try std.testing.expect(row.address != null);
            }
        }
        try std.testing.expectEqual(@as(usize, 2), p0_rows);
        try expectMusicRoundTrip(&r);
    }

    // An anonymous scope parent suppresses descendant rows; the
    // outside-any-scope fallback still projects at document scope.
    {
        const src: [:0]const u8 = IDENTITY_SCOPE_MANIFEST ++
            \\(piece (phrase :name p0))
            \\(phrase :name top)
            \\
        ;
        var r = try Host.validateDocument(a, src, .{});
        defer r.deinit();

        try std.testing.expectEqual(@as(usize, 1), r.identities.len);
        try std.testing.expect(identityKeyMatches(r.identities[0], "music/phrase", &.{}, "top"));
        try std.testing.expectEqual(Host.IdentityStatus.resolved, r.identities[0].status);
        try expectMusicRoundTrip(&r);
    }

    // An ambiguous parent prefix forces descendant rows ambiguous and
    // never falls back to a position. `p0` sits under both same-named
    // pieces (two sites, one public key); `p1` under only the first
    // (one site) — the single-site row is the one a first-wins
    // fallback would most plausibly wrong.
    {
        const src: [:0]const u8 = IDENTITY_SCOPE_MANIFEST ++
            \\(piece :title left (phrase :name p0) (phrase :name p1))
            \\(piece :title left (phrase :name p0))
            \\
        ;
        var r = try Host.validateDocument(a, src, .{});
        defer r.deinit();

        const left_scope = [_]ScopeWant{.{ .registry = "music/piece", .symbol = "left" }};
        const p0 = findIdentity(r.identities, "music/phrase", &left_scope, "p0").?;
        try std.testing.expectEqual(Host.IdentityStatus.ambiguous, p0.status);
        try std.testing.expect(p0.address == null);
        const p1 = findIdentity(r.identities, "music/phrase", &left_scope, "p1").?;
        try std.testing.expectEqual(Host.IdentityStatus.ambiguous, p1.status);
        try std.testing.expect(p1.address == null);
        const parent = findIdentity(r.identities, "music/piece", &.{}, "left").?;
        try std.testing.expectEqual(Host.IdentityStatus.ambiguous, parent.status);
        try std.testing.expect(parent.address == null);
    }
}

test "Host identities: multi-root identity excludes root from its key" {
    const a = std.testing.allocator;
    const src: [:0]const u8 = IDENTITY_NAME_MANIFEST ++
        \\(kernel :name flow)
        \\(cue :name flow)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{});
    defer r.deinit();
    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);

    // Equal names in separate registries stay distinct — two resolved
    // rows, no ambiguity.
    try std.testing.expectEqual(@as(usize, 2), r.identities.len);
    const k = findIdentity(r.identities, "probe/kernel", &.{}, "flow").?;
    const c = findIdentity(r.identities, "probe/cue", &.{}, "flow").?;
    try std.testing.expectEqual(Host.IdentityStatus.resolved, k.status);
    try std.testing.expectEqual(Host.IdentityStatus.resolved, c.status);

    // Document scope is `scope:[]` even in a multi-root document, while
    // the addresses carry the actual root indices — no implicit root
    // zero in either the key or the address.
    try std.testing.expectEqual(@as(usize, 0), k.scope.len);
    try std.testing.expectEqual(@as(usize, 0), c.scope.len);
    try std.testing.expectEqual(try rootIndexByNameValue(&r, "name", "flow"), k.address.?.root);
    try std.testing.expectEqual(try rootIndexOf(&r, "cue"), c.address.?.root);
    try std.testing.expect(k.address.?.root != c.address.?.root);
    try expectStepsEqual(&.{}, k.address.?.path);
    try expectStepsEqual(&.{}, c.address.?.path);
    try expectAllIdentitiesRoundTrip(&r, "name");
}

test "Host identities: sibling insertion and root move preserve the key and refresh the address" {
    const a = std.testing.allocator;
    const src: [:0]const u8 = IDENTITY_NAME_MANIFEST ++
        \\(wrap [3 (kernel :name flow)])
        \\(kernel :name mover)
        \\(kernel :name anchor)
        \\
    ;
    var r0 = try Host.validateDocument(a, src, .{});
    defer r0.deinit();
    try std.testing.expectEqual(@as(usize, 0), r0.diagnostics.len);

    const wrap_root = try rootIndexOf(&r0, "wrap");
    const mover_root0 = try rootIndexByNameValue(&r0, "name", "mover");
    {
        const flow = findIdentity(r0.identities, "probe/kernel", &.{}, "flow").?;
        try std.testing.expectEqual(wrap_root, flow.address.?.root);
        // The vector is wrap's positional child 0; flow is its element 1.
        try expectStepsEqual(&.{ .{ .index = 0 }, .{ .index = 1 } }, flow.address.?.path);
        try expectAllIdentitiesRoundTrip(&r0, "name");
    }

    // Revision 1 — insert an anonymous vector sibling before the named
    // target: same key, path shifts one slot right.
    const rev1_src = try editedSource(a, src,
        \\{"op":"insert_positional","root":1,"path":[0],"index":1,"value":9}
    );
    defer a.free(rev1_src);
    var r1 = try Host.validateDocument(a, rev1_src, .{});
    defer r1.deinit();
    try std.testing.expectEqual(@as(usize, 0), r1.diagnostics.len);
    {
        const flow = findIdentity(r1.identities, "probe/kernel", &.{}, "flow").?;
        try std.testing.expectEqual(Host.IdentityStatus.resolved, flow.status);
        try std.testing.expectEqual(wrap_root, flow.address.?.root);
        try expectStepsEqual(&.{ .{ .index = 0 }, .{ .index = 2 } }, flow.address.?.path);
        try expectAllIdentitiesRoundTrip(&r1, "name");
        const mover = findIdentity(r1.identities, "probe/kernel", &.{}, "mover").?;
        try std.testing.expectEqual(mover_root0, mover.address.?.root);
    }

    // Revision 2 — remove a named root and reinsert it at a new index:
    // same key, refreshed root. Canonical edit values, no identity
    // action.
    const removed = try editedSource(a, rev1_src,
        \\{"op":"remove_root","index":2}
    );
    defer a.free(removed);
    const rev2_src = try editedSource(a, removed,
        \\{"op":"insert_root","index":3,"value":{"$form":"kernel","name":{"$sym":"mover"}}}
    );
    defer a.free(rev2_src);
    var r2 = try Host.validateDocument(a, rev2_src, .{});
    defer r2.deinit();
    try std.testing.expectEqual(@as(usize, 0), r2.diagnostics.len);
    {
        const mover = findIdentity(r2.identities, "probe/kernel", &.{}, "mover").?;
        try std.testing.expectEqual(Host.IdentityStatus.resolved, mover.status);
        try std.testing.expectEqual(mover_root0 + 1, mover.address.?.root);
        try expectStepsEqual(&.{}, mover.address.?.path);
        const flow = findIdentity(r2.identities, "probe/kernel", &.{}, "flow").?;
        try std.testing.expectEqual(wrap_root, flow.address.?.root);
        try expectStepsEqual(&.{ .{ .index = 0 }, .{ .index = 2 } }, flow.address.?.path);
        try expectAllIdentitiesRoundTrip(&r2, "name");
    }
}

/// Apply one JSON edit action to `src` and return the reprinted source
/// as a sentinel-terminated slice the next `validateDocument` call (or
/// the next edit) can consume. Caller frees.
fn editedSource(a: std.mem.Allocator, src: [:0]const u8, action: []const u8) ![:0]const u8 {
    var bytes = try Edit.applyEditFromJsonString(a, src, action, .{});
    defer bytes.deinit();
    return try a.dupeSentinel(u8, bytes.data, 0);
}

test "Host identities: rows are deterministic and index-arena independent" {
    const a = std.testing.allocator;
    const src: [:0]const u8 = IDENTITY_SCOPE_MANIFEST ++
        \\(piece :title left (phrase :name p0))
        \\(piece :title right (phrase :name p0))
        \\
    ;

    // Two validations, both results alive at once: the second run's
    // validator index (and its arena) is already destroyed by the time
    // these rows are compared, so any borrow that survived it is a
    // use-after-free the leak-checking allocator and the deep field
    // comparison below both hunt for.
    var r1 = try Host.validateDocument(a, src, .{});
    defer r1.deinit();
    var r2 = try Host.validateDocument(a, src, .{});
    defer r2.deinit();

    try std.testing.expectEqual(@as(usize, 4), r1.identities.len);
    try std.testing.expectEqual(r1.identities.len, r2.identities.len);
    for (r1.identities, r2.identities) |w, g| {
        try std.testing.expectEqualStrings(w.registry, g.registry);
        try std.testing.expectEqual(w.scope.len, g.scope.len);
        for (w.scope, g.scope) |ws, gs| {
            try std.testing.expectEqualStrings(ws.registry, gs.registry);
            try std.testing.expectEqualStrings(ws.symbol, gs.symbol);
        }
        try std.testing.expectEqualStrings(w.symbol, g.symbol);
        try std.testing.expectEqual(w.status, g.status);
        const wa = w.address orelse {
            try std.testing.expect(g.address == null);
            continue;
        };
        const ga = g.address orelse return error.TestExpectedAddress;
        try std.testing.expectEqual(wa.root, ga.root);
        try expectStepsEqual(wa.path, ga.path);
    }

    // Deterministic lexical order: registry, then scope prefix, then
    // symbol — never hash-map iteration order.
    var i: usize = 1;
    while (i < r1.identities.len) : (i += 1) {
        try std.testing.expect(identityRowKeyLess(r1.identities[i - 1], r1.identities[i]));
    }
}

fn identityRowKeyLess(x: Host.IdentityRow, y: Host.IdentityRow) bool {
    switch (std.mem.order(u8, x.registry, y.registry)) {
        .lt => return true,
        .gt => return false,
        .eq => {},
    }
    const n = @min(x.scope.len, y.scope.len);
    for (x.scope[0..n], y.scope[0..n]) |xs, ys| {
        switch (std.mem.order(u8, xs.registry, ys.registry)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
        switch (std.mem.order(u8, xs.symbol, ys.symbol)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
    }
    if (x.scope.len != y.scope.len) return x.scope.len < y.scope.len;
    return std.mem.order(u8, x.symbol, y.symbol) == .lt;
}

test "Host identities: lowering never cross-joins a layer tree with the source tree" {
    const a = std.testing.allocator;
    var registry: Lowering.LoweringRegistry = .{};
    defer registry.deinit(a);
    try registry.register(a, Lowering_test_hooks.test_identity_v1);

    // `(carrier :name later)` lowers away and the hook emits a same-
    // shaped `(carrier-normal :name later)` in the layer tree; the
    // unlowered source target sits beside them. Only the source-tree
    // target may carry an address.
    const src: [:0]const u8 = IDENTITY_LOWERING_MANIFEST ++
        \\(carrier-normal :name here)
        \\(carrier :name later)
        \\
    ;
    var r = try Host.validateDocument(a, src, .{ .lowering_registry = &registry });
    defer r.deinit();

    // Lowering actually ran, and the pre-existing diagnostics surface is
    // unchanged: clean in, clean out.
    try std.testing.expectEqual(@as(usize, 1), r.lowering_stages.len);
    try std.testing.expectEqual(@as(usize, 0), r.diagnostics.len);

    try std.testing.expectEqual(@as(usize, 1), r.identities.len);
    const row = r.identities[0];
    try std.testing.expect(identityKeyMatches(row, "refs/carrier-normal", &.{}, "here"));
    try std.testing.expectEqual(Host.IdentityStatus.resolved, row.status);
    try std.testing.expect(row.address != null);

    // The lowered-away source form and the hook-emitted form contribute
    // no rows, and the surviving address resolves against the source
    // tree `r.tree`.
    try std.testing.expect(findIdentity(r.identities, "refs/carrier-normal", &.{}, "later") == null);
    try expectAllIdentitiesRoundTrip(&r, "name");
    try std.testing.expectEqual(try rootIndexOf(&r, "carrier-normal"), row.address.?.root);
    try expectStepsEqual(&.{}, row.address.?.path);
}

test "Host identities: empty schema and document project an empty identities slice" {
    const a = std.testing.allocator;

    // Empty document: no schema, no roots, no identities — but a result
    // that still deinits cleanly.
    {
        var r = try Host.validateDocument(a, "", .{});
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 0), r.identities.len);
    }

    // Declaration-only document: a schema with no data forest and no
    // cross-refs.
    {
        const src: [:0]const u8 = IDENTITY_NAME_MANIFEST;
        var r = try Host.validateDocument(a, src, .{});
        defer r.deinit();
        try std.testing.expectEqual(@as(usize, 0), r.data_forest.len);
        try std.testing.expectEqual(@as(usize, 0), r.identities.len);
    }
}
