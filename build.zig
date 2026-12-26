const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    // ReleaseSafe by default: the tests spend their time in x17's emulator, and std builds in the
    // root module's mode, so a Debug test binary runs the emulator's std calls in Debug
    const optimize = b.option(std.builtin.Optimize, "optimize", "Prioritize performance, safety, or binary size (default safe)") orelse .safe;

    const ref_mod = b.addModule("ref", .{
        .root_source_file = b.path("ref/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run the reference model tests");
    const ref_t = b.addTest(.{ .root_module = ref_mod });
    test_step.dependOn(&b.addRunArtifact(ref_t).step);

    // Opus: its own module on top of ref's fixed-point helpers
    const opus_mod = b.addModule("opus", .{
        .root_source_file = b.path("ref/opus/opus.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "ref", .module = ref_mod }},
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = opus_mod })).step);

    // the stage libraries in dsp/lib, run in x17's emulator against ref/dsp
    const x17 = b.dependency("x17", .{ .target = target, .optimize = optimize });
    const filter = b.option([]const u8, "test-filter", "Run only the dsp tests whose name contains this");
    const stats = b.option(bool, "stats", "Print the sizes and speeds the dsp tests measure") orelse false;
    const dsp_t = b.addTest(.{ .filters = if (filter) |f| b.dupeStrings(&.{f}) else &.{}, .test_runner = .{ .path = b.path("dsp/test_runner.zig"), .mode = .simple }, .root_module = b.createModule(.{
        .root_source_file = b.path("dsp/tests.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "ref", .module = ref_mod },
            .{ .name = "opus", .module = opus_mod },
            .{ .name = "asm", .module = x17.module("asm") },
            .{ .name = "emu", .module = x17.module("emu") },
            .{ .name = "host", .module = x17.module("host") },
            .{ .name = "image", .module = x17.module("image") },
            .{ .name = "play", .module = x17.module("play") },
        },
    }) });
    // the access units aacdec dumped, for aac_packet's test
    for ([_][]const u8{ "tone.aac_at", "sweep.ff_tns", "pink.ff_pns", "pink.ff_is", "clicks.aac_at" }) |name| {
        const file = b.fmt("{s}.pkts", .{name});
        dsp_t.root_module.addAnonymousImport(file, .{ .root_source_file = b.path(b.fmt("testdata/aac/{s}", .{file})) });
    }
    // the packets alacdec dumped, for alac_packet's test
    for ([_][]const u8{ "mono.at", "tone.at", "white24.at", "clicks.c0.ff", "clicks.o30.ff", "mono.at.int", "tone.at.int" }) |name| {
        const file = b.fmt("{s}.pkts", .{name});
        dsp_t.root_module.addAnonymousImport(file, .{ .root_source_file = b.path(b.fmt("testdata/alac/{s}", .{file})) });
    }
    // whole MP3 files, cut into frames by the test, for the MP3 program's tests
    for ([_][]const u8{ "clicks.vbr.mp3", "mono.cbr.mp3", "clicks.m2.mp3", "clicks.m25_8k.mp3", "heavy.cbr.mp3" }) |file| {
        dsp_t.root_module.addAnonymousImport(file, .{ .root_source_file = b.path(b.fmt("testdata/{s}", .{file})) });
    }
    // Opus packets opusdec dumped (each behind its u32 length), for the Opus program's tests
    for ([_][]const u8{ "modes.pkts", "celt_lm0.pkts", "celt_lm1.pkts", "celt_lm2.pkts", "silk_nb.pkts", "silk_mb.pkts", "silk_wb.pkts", "silk_wb10.pkts", "silk_wb60.pkts", "silk_dc.pkts", "celt_st24.pkts", "celt_st64.pkts", "celt_st128.pkts", "celt_stsm.pkts", "celt_stpan.pkts", "celt_stloud.pkts" }) |file| {
        dsp_t.root_module.addAnonymousImport(file, .{ .root_source_file = b.path(b.fmt("testdata/opus/{s}", .{file})) });
    }
    // one binary, run as shards side by side: the tests are emulator-bound and single-threaded.
    // Round-robin over 16: the whole-stream MP3 tests are one test per fixture, so they spread.
    const shards = 16;
    for (0..shards) |k| {
        const run = b.addRunArtifact(dsp_t);
        run.addArg(b.fmt("--shard={d}/{d}", .{ k, shards }));
        if (stats) run.addArg("--stats");
        run.expectExitCode(0); // checked stdio, not inherited: inherit takes a global lock
        test_step.dependOn(&run.step);
    }

    // ALAC on sm1, played through x17's host model
    const dspplay = b.addExecutable(.{
        .name = "dspplay",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/dspplay/main.zig"),
            .target = target,
            // the emulator is the hot path: Debug is far below real time
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "ref", .module = ref_mod },
                .{ .name = "opus", .module = opus_mod },
                .{ .name = "dsp", .module = b.createModule(.{
                    .root_source_file = b.path("dsp/player.zig"),
                    .target = target,
                    .optimize = .ReleaseFast,
                    .imports = &.{
                        .{ .name = "ref", .module = ref_mod },
                        .{ .name = "opus", .module = opus_mod },
                        .{ .name = "asm", .module = x17.module("asm") },
                        .{ .name = "emu", .module = x17.module("emu") },
                        .{ .name = "host", .module = x17.module("host") },
                    },
                }) },
            },
        }),
    });
    b.installArtifact(dspplay);

    // an Opus image's bundles a packet, its libraries read at run time
    const opusbench = b.addExecutable(.{
        .name = "opusbench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/opusbench/main.zig"),
            .target = target,
            .optimize = .ReleaseFast,
            .imports = &.{
                .{ .name = "opus", .module = opus_mod },
                .{ .name = "asm", .module = x17.module("asm") },
                .{ .name = "dsp", .module = dspplay.root_module.import_table.get("dsp").? },
            },
        }),
    });
    b.installArtifact(opusbench);

    // the decoders as x17 images: tools/sm1image writes each source, x17 image assembles it
    const sm1image = b.addExecutable(.{
        .name = "sm1image",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/sm1image/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "dsp", .module = dspplay.root_module.import_table.get("dsp").? }},
        }),
    });
    const sm1 = b.step("sm1", "Build zig-out/sm1/{aac,mp3,alac,opus,opus_music}.x17i, the decoders' x17 images");
    // x17 image reads the sources' .include files from dsp/lib itself: list each as an input,
    // since a directory argument alone does not rerun the step when a file in it changes
    var lib_sm: std.ArrayList(std.Build.LazyPath) = .empty;
    {
        const io = b.graph.io;
        var dir = b.root.root_dir.handle.openDir(io, b.pathJoin(&.{ b.root.sub_path, "dsp/lib" }), .{ .iterate = true }) catch @panic("dsp/lib");
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch @panic("dsp/lib")) |e| {
            if (e.kind == .file and std.mem.endsWith(u8, e.name, ".sm"))
                lib_sm.append(b.allocator, b.path(b.fmt("dsp/lib/{s}", .{e.name}))) catch @panic("OOM");
        }
    }
    for ([_][]const u8{ "aac", "mp3", "alac", "opus", "opus_music" }) |codec| {
        const gen = b.addRunArtifact(sm1image);
        gen.addArg(codec);
        gen.addDirectoryArg(b.path("dsp/lib"));
        const img = b.addRunArtifact(x17.artifact("x17"));
        for (lib_sm.items) |f| img.addFileInput(f);
        img.addArgs(&.{ "image", "-o" });
        const x17i = img.addOutputFileArg(b.fmt("{s}.x17i", .{codec}));
        img.addArg("-g");
        const dbg = img.addOutputFileArg(b.fmt("{s}.json", .{codec}));
        img.addFileArg(gen.captureStdOut(.{ .basename = b.fmt("{s}.sm", .{codec}) }));
        sm1.dependOn(&b.addInstallFileWithDir(x17i, .{ .custom = "sm1" }, b.fmt("{s}.x17i", .{codec})).step);
        sm1.dependOn(&b.addInstallFileWithDir(dbg, .{ .custom = "sm1" }, b.fmt("{s}.json", .{codec})).step);
    }

    const compare = b.addExecutable(.{
        .name = "compare",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/compare/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "ref", .module = ref_mod }},
        }),
    });
    b.installArtifact(compare);

    const alacdec = b.addExecutable(.{
        .name = "alacdec",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/alacdec/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "ref", .module = ref_mod }},
        }),
    });
    b.installArtifact(alacdec);

    const aacdec = b.addExecutable(.{
        .name = "aacdec",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/aacdec/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "ref", .module = ref_mod }},
        }),
    });
    b.installArtifact(aacdec);

    const opusdec = b.addExecutable(.{
        .name = "opusdec",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/opusdec/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{ .{ .name = "opus", .module = opus_mod }, .{ .name = "ref", .module = ref_mod } },
        }),
    });
    b.installArtifact(opusdec);

    const opuscompare = b.addExecutable(.{
        .name = "opuscompare",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/opusdec/compare.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    b.installArtifact(opuscompare);
}
