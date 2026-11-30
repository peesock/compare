const std = @import("std");
const builtin = @import("builtin");

pub fn build(b: *std.Build) void {
	const link_libc: bool = switch (builtin.target.os.tag) {
		.linux => false,
		else => true
	};
	const target = b.standardTargetOptions(.{});
	const optimize = b.standardOptimizeOption(.{});

	const mod = b.addModule("cmp", .{
		.root_source_file = b.path("src/lib.zig"),
		.target = target,
		.optimize = optimize,
		.link_libc = link_libc,
	});

	const exe = b.addExecutable(.{
		.name = "dedupe",
		.root_module = b.createModule(.{
			.root_source_file = b.path("src/main.zig"),
			.target = target,
			.optimize = optimize,
			.link_libc = link_libc,
			.imports = &.{
				.{ .name = "cmp", .module = mod },
			},
		}),
	});

	b.installArtifact(exe);

	const run_step = b.step("run", "Run the app");

	const run_cmd = b.addRunArtifact(exe);
	run_step.dependOn(&run_cmd.step);

	run_cmd.step.dependOn(b.getInstallStep());

	run_cmd.addPassthruArgs();

	const test_tree = b.addTest(.{
		.root_module = b.createModule(.{
			.root_source_file = b.path("tests/tree.zig"),
			.target = target,
			.optimize = optimize,
			.link_libc = link_libc,
			.imports = &.{
				.{ .name = "cmp", .module = mod },
			},
		}),
		.test_runner = .{
			.mode = .simple,
			.path = b.path("test_runner.zig"),
		},
	});

	const test_single = b.addTest(.{
		.root_module = b.createModule(.{
			.root_source_file = b.path("tests/single.zig"),
			.target = target,
			.optimize = optimize,
			.link_libc = link_libc,
			.imports = &.{
				.{ .name = "cmp", .module = mod },
			},
		}),
		.test_runner = .{
			.mode = .simple,
			.path = b.path("test_runner.zig"),
		},
	});

	const run_test_single = b.addRunArtifact(test_single);

	const run_test_tree = b.addRunArtifact(test_tree);

	const test_step = b.step("test", "Run tests");
	// test_step.dependOn(&run_test_single.step);
	test_step.dependOn(&run_test_tree.step);
	run_test_tree.step.dependOn(&run_test_single.step);
}
