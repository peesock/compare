//! Tests that directory traversal is correct.

const std = @import("std");
const tst = std.testing;
const expectEqual = tst.expectEqual;
const Io = std.Io;
const io: Io = tst.io;
const linux = std.os.linux;
const gpa: std.mem.Allocator = tst.allocator;
var arena = std.heap.ArenaAllocator.init(gpa);
const print = std.debug.print;

const cmp = @import("cmp");

fn iterateAll (trunk: []const u8, branch: []const u8, func: cmp.CmpIterator.Func) !void {
	return cmp.CmpIterator.iterateAll(gpa, io, trunk, branch, func);
}

// dir1: Io.Dir,
// dir2: Io.Dir,
// file1: Io.File,
// file2: Io.File,

// fn double(self: @This) !void {
// }

fn setup() !void {
	const work_path = "./work/tree";

	const cwd = Io.Dir.cwd();
	var make = false;
	const work = cwd.openDir(io, work_path, .{}) catch |err| blk: {
		if (err == Io.Dir.AccessError.FileNotFound) {
			make = true;
			break :blk try cwd.createDirPathOpen(io, work_path, .{});
		}
		return err;
	};
	defer std.process.setCurrentDir(io, work) catch unreachable;

	if (!make) return;
	std.debug.print("Creating files in '{s}'\n", .{work_path});

	// const same_path = "../same-small-1";
	// const diff_path = "../diff-small";
	// var dir1 = try work.createDirPathOpen(io, "simple-1", .{});
	// var dir2 = try work.createDirPathOpen(io, "simple-2", .{});
}

// cases:
// unrelated dirs
// dirs that contain each other, swappable
// dir and non-dir, swappable
// dirs with different depths, swappable
// empty dirs, swappable
// total 9 tests.

test "tests:beforeAll" { try setup(); }

fn guh(res: anyerror!cmp.CmpResult, iter: *cmp.CmpIterator) anyerror!void {
	_ = iter;
	print("{any}\n", .{res});
}

test "simple" {
	// _ = try std.process.spawn(io, .{ .argv = &.{"env"} });
	try iterateAll("simple-1", "simple-2", guh);
}
