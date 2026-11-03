//! Tests that directory traversal is correct.

const std = @import("std");
const tst = std.testing;
const expectEqual = tst.expectEqual;
const Io = std.Io;
const io: Io = tst.io;
const linux = std.os.linux;
// var alloc_wrapper = std.heap.DebugAllocator(.{}).init;
var alloc_wrapper = std.heap.SafeAllocator.init(std.heap.page_allocator, .{});
const alloc = alloc_wrapper.allocator();
// const alloc = std.heap.smp_allocator;
var arena = std.heap.ArenaAllocator.init(alloc);
const print = std.debug.print;

const Cmp = @import("cmp");
const TrunkIterator = Cmp.TrunkIterator;

fn iterateAll (trunk: []const u8, branch: []const u8, func: TrunkIterator.Func) !void {
	return TrunkIterator.iterateAll(alloc, io, trunk, branch, func);
}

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

	// extract tar...
}

// cases:
// unrelated dirs
// dirs that contain each other, swappable
// dir and non-dir, swappable
// dirs with different depths, swappable
// empty dirs, swappable
// total 9 tests.

test "tests:beforeAll" { try setup(); }

fn treeInfo(res: anyerror!Cmp.Result, iter: *TrunkIterator) anyerror!void {
	const path = try iter.fullName(alloc);
	print("{s}: {any}\n", .{ path, @as(Cmp.ResultTag, try res) });
	alloc.free(path);
}

const NameToResultTag = []struct {
	[]const u8, Cmp.ResultTag
};

test "simple" {
	try iterateAll("simple-1", "simple-2", treeInfo);
}
