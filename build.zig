const std = @import("std");

const Example = struct {
    name: []const u8,
    file: []const u8,
};

const examples = [_]Example{
    .{
        .name = "connect",
        .file = "connect.zig",
    },
    .{
        .name = "handshake",
        .file = "handshake.zig",
    },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const x11 = b.addModule("x11", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const tests = b.addTest(.{
        .root_module = x11,
    });

    const run_tests = b.addRunArtifact(tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_tests.step);

    const examples_step = b.step("examples", "Build examples");

    const integration = b.addExecutable(.{
        .name = "integration",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    integration.root_module.addImport("x11", x11);
    const integration_build_step = b.step(
        "integration-build",
        "Build the X11 server integration executable without running it",
    );
    integration_build_step.dependOn(&integration.step);

    const run_integration = b.addRunArtifact(integration);
    const integration_step = b.step("integration", "Run X11 server integration checks");
    integration_step.dependOn(&run_integration.step);

    const benchmark = b.addExecutable(.{
        .name = "request_submission",
        .root_module = b.createModule(.{
            .root_source_file = b.path("benchmarks/request_submission.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    benchmark.root_module.addImport("x11", x11);

    const benchmark_build_step = b.step(
        "bench-build",
        "Build the request-submission benchmark",
    );
    benchmark_build_step.dependOn(&benchmark.step);

    const run_benchmark = b.addRunArtifact(benchmark);
    const benchmark_step = b.step(
        "bench",
        "Run the X11 request-submission benchmark",
    );
    benchmark_step.dependOn(&run_benchmark.step);

    for (examples) |example| {
        const executable = addExample(b, x11, target, optimize, example);

        examples_step.dependOn(&executable.step);
    }
}

fn addExample(
    b: *std.Build,
    x11: *std.Build.Module,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    example: Example,
) *std.Build.Step.Compile {
    const executable = b.addExecutable(.{
        .name = example.name,
        .root_module = b.createModule(.{
            .root_source_file = b.path(
                b.fmt("examples/{s}", .{example.file}),
            ),
            .target = target,
            .optimize = optimize,
        }),
    });

    executable.root_module.addImport("x11", x11);

    const run = b.addRunArtifact(executable);

    const run_step = b.step(
        b.fmt("run-{s}", .{example.name}),
        b.fmt("Run the {s} example", .{example.name}),
    );

    run_step.dependOn(&run.step);

    return executable;
}
