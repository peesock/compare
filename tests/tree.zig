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
fn iterateAll (paths: []const []const u8, comptime func: anytype, data: anytype) anyerror!void {
	return Cmp.iterateAll(alloc, io, paths, func, data);
}

fn setup() !void {
	const work_path = "./work/tree";

	const cwd = Io.Dir.cwd();
	const work = cwd.openDir(io, work_path, .{}) catch |err| blk: {
		if (err == Io.Dir.AccessError.FileNotFound) {
			std.debug.print("Creating files in '{s}'\n", .{work_path});
			const work = try cwd.openDir(io, "./work", .{});
			const tarFile = try cwd.openFile(io, "./tests/tree.tar", .{});
			var buf: [8192]u8 = undefined;
			var reader = tarFile.reader(io, &buf);
			try std.tar.extract(io, work, &reader.interface, .{});
			break :blk try cwd.openDir(io, work_path, .{});
		}
		return err;
	};
	std.process.setCurrentDir(io, work) catch unreachable;
}

test "tests:beforeAll" {
	try setup();
	try Io.sleep(io, .fromMilliseconds(300), .awake);
}

fn treeInfo(iter: anytype) anyerror!void {
	const path = try iter.fullName(alloc);
	print("{s}: {any}\n", .{ path, @as(Cmp.ResultTag, iter.result) });
	alloc.free(path);
}

fn treeTest(iter: anytype, map: *Set) anyerror!void {
	try treeInfo(iter);
	const path = try iter.fullName(alloc);
	defer alloc.free(path);
	var buf: [256]u8 = undefined;
	const key = try std.mem.print(&buf, "{s}: {any}", .{path, @as(Cmp.ResultTag, iter.result)});
	if (map.getEntry(key)) |entry| {
		alloc.free(entry.key_ptr.*);
		_ = map.removeByPtr(entry.key_ptr);
	} else {
		tst.failPrint("treeTest FAILURE with key: {s}\n", .{ key });
		// try tst.expect(false);
	}
}

const PathToResultTag = struct { []const u8, anyerror!Cmp.ResultTag };
const Set = std.StringHashMap(void);

fn makeSet(stuff: []const PathToResultTag) !Set {
	var set: Set = .init(alloc);
	for (stuff) |item| {
		var buf: []u8 = try alloc.alloc(u8, 256);
		const tmp = try std.mem.print(buf, "{s}: {any}", .{item.@"0", item.@"1"});
		buf = try alloc.realloc(buf, tmp.len);
		try set.put(buf, {});
		// print("ADDED: {s}\n", .{buf});
	}
	return set;
}

fn iterateTest(paths: []const []const u8, results: []const PathToResultTag) !void {
	var set = try makeSet(results);
	defer set.deinit();
	try iterateAll(paths, treeTest, &set);
	if (set.count() != 0) {
		tst.failPrint("treeTest failure: {any} keys remain.\n", .{ set.count() });
		try tst.expect(false);
	}
}

test "simple" {
	const results = [_]PathToResultTag {
		.{"same", .same},
		.{"diff", .different},
		.{"noexist", .err},
		.{"dir", .incomparable},
		.{"dir/same", .same},
		.{"dir/diff", .different},
		.{"dir/noexist", .err},
	};
	try iterateTest(&.{"./simple-1", "./simple-2"}, &results);
}

test "hiearchy-1" {
	const results = [_]PathToResultTag {
		.{"same", .same},
		.{"diff", .different},
		.{"noexist", .err},
		.{"hiearchy", .err},
	};
	try iterateTest(&.{"./hiearchy", "./hiearchy/hiearchy"}, &results);
}
test "hiearchy-2" {
	const results = [_]PathToResultTag {
		.{"same", .same},
		.{"diff", .different},
	};
	try iterateTest(&.{"./hiearchy/hiearchy", "./hiearchy"}, &results);
}

test "non-dir" {
	iterateAll(&.{"simple-1", "file"}, treeInfo, {}) catch |err| {
		if (err == Io.Dir.OpenError.NotDir) return;
		return err;
	};
	iterateAll(&.{"file", "simple-1"}, treeInfo, {}) catch |err| {
		if (err == Io.Dir.OpenError.NotDir) return;
		return err;
	};
}

test "empty-1" {
	const results = [_]PathToResultTag {};
	try iterateTest(&.{"empty", "simple-1"}, &results);
}
test "empty-2" {
	const results = [_]PathToResultTag {
		.{"same", .err},
		.{"diff", .err},
		.{"noexist", .err},
		.{"dir", .err},
	};
	try iterateTest(&.{"simple-1", "empty"}, &results);
}

test "depth-1" {
	const results = [_]PathToResultTag {
		.{"dir", .incomparable},
		.{"dir/file", .err},
	};
	try iterateTest(&.{"depth-1", "depth-2"}, &results);
}
test "depth-2" {
	const results = [_]PathToResultTag {
		.{"dir", .incomparable},
		.{"dir/dir", .err},
	};
	try iterateTest(&.{"depth-2", "depth-1"}, &results);
}

test "triples" {
	const results1 = [_]PathToResultTag {
		.{"same", .same},
		.{"diff", .different},
		.{"noexist", .err},
		.{"dir", .incomparable},
		.{"dir/same", .same},
		.{"dir/diff", .different},
		.{"dir/noexist", .err},
	};
	try iterateTest(&.{"./simple-1", "./simple-2", "./simple-3"}, &results1);
	const results2 = [_]PathToResultTag {
		.{"same", .same},
		.{"diff", .different},
		.{"dir", .incomparable},
		.{"dir/same", .same},
		.{"dir/diff", .different},
	};
	try iterateTest(&.{"./simple-3", "./simple-1", "./simple-2"}, &results2);
}

test "tests:afterAll" {
	_ = alloc_wrapper.deinit();
}
