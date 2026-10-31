const std = @import("std");

pub fn build(b: *std.Build) void {
	const target = b.standardTargetOptions(.{});
	const optimize = b.standardOptimizeOption(.{});

	const mod = b.addModule("cmp", .{
		.root_source_file = b.path("src/lib.zig"),
		.target = target,
		.optimize = optimize,
	});

	const exe = b.addExecutable(.{
		.name = "dedupe",
		.root_module = b.createModule(.{
			.root_source_file = b.path("src/main.zig"),
			.target = target,
			.optimize = optimize,
			.imports = &.{
				.{ .name = "cmp", .module = mod },
			},
		}),
	});

	const test_single = b.createModule(.{
		.root_source_file = b.path("tests/single.zig"),
		.target = target,
		.optimize = .debug,
		.imports = &.{
			.{ .name = "cmp", .module = mod },
		},
	});

	b.installArtifact(exe);

	const run_step = b.step("run", "Run the app");

	const run_cmd = b.addRunArtifact(exe);
	run_step.dependOn(&run_cmd.step);

	run_cmd.step.dependOn(b.getInstallStep());

	run_cmd.addPassthruArgs();

	const mod_tests = b.addTest(.{
		.root_module = test_single,
		.test_runner = .{
			.mode = .simple,
			.path = b.path("test_runner.zig"),
		},
	});

	const run_mod_tests = b.addRunArtifact(mod_tests);

	// const exe_tests = b.addTest(.{
	// .root_module = exe.root_module,
	// });

	// const run_exe_tests = b.addRunArtifact(exe_tests);

	const test_step = b.step("test", "Run tests");
	test_step.dependOn(&run_mod_tests.step);
	// test_step.dependOn(&run_exe_tests.step);
}
