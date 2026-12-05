//! Tests that directory traversal is correct.

const std = @import("std");
const tst = std.testing;
const expectEqual = tst.expectEqual;
const Io = std.Io;
const io: Io = tst.io;
const linux = std.os.linux;
// var alloc_wrapper = std.heap.DebugAllocator(.{}).init;
// const alloc = alloc_wrapper.allocator();
const alloc = tst.allocator;
// const alloc = std.heap.smp_allocator;
const print = std.debug.print;

const Cmp = @import("cmp");
const TrunkIterator = Cmp.TrunkIterator;

var Work: Io.Dir = undefined;
const default_opts = Cmp.TrunkOpts {
	.store_names = true
};
/// Create TrunkIterator and iterate through it with `func` and `data` all at once.
pub fn iterateAll (names: anytype, comptime opts: Cmp.TrunkOpts, comptime func: anytype, data: anytype) anyerror!void {
	const funcType = @TypeOf(func);
	if (@typeInfo(funcType) != .@"fn") @compileError("func should be a function.");

	const Func = if (@TypeOf(data) == void)
		fn (iter: anytype, res: Cmp.Result) anyerror!void else
		fn (iter: anytype, res: Cmp.Result, data: anytype) anyerror!void;

	if (funcType != Func) @compileError("func parameters are wrong.");

	const args = .{.dir = Work, .names = names};
	var iter = try TrunkIterator(@TypeOf(args), opts).init(alloc, io, args);
	defer iter.deinit();
	while (true) {
		const out = try iter.next() orelse break;
		if (@TypeOf(data) == void)
			try func(&iter, out)
		else {
			try func(&iter, out, data);
		}
	}
}

fn setup() !void {
	const work_path = "./work/tree";
	const cwd = Io.Dir.cwd();

	Work = cwd.openDir(io, work_path, .{}) catch |err| blk: {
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
}

test "tests:beforeAll" {
	try setup();
	try Io.sleep(io, .fromMilliseconds(300), .awake);
}

fn outInfo(iter: anytype, res: Cmp.Result) anyerror!void {
	print("{s}: {any}\n", .{ iter.nameFile(), @as(Cmp.ResultTag, res) });
}

fn treeInfo(iter: anytype, res: Cmp.Result) anyerror!void {
	print("{s}: {any}\n", .{ try iter.nameFull(), @as(Cmp.ResultTag, res) });
}

fn treeTest(iter: anytype, res: Cmp.Result, set: anytype) anyerror!void {
	try treeInfo(iter, res);
	var buf: [256]u8 = undefined;
	const key = try std.mem.print(&buf, "{s}: {any}", .{try iter.nameFull(), @as(Cmp.ResultTag, res)});
	if (set.getEntry(key)) |entry| {
		alloc.free(entry.key_ptr.*);
		_ = set.removeByPtr(entry.key_ptr);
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

fn iterateTest(paths: anytype, comptime opts: Cmp.TrunkOpts, results: []const PathToResultTag) !void {
	var set = try makeSet(results);
	defer set.deinit();
	try iterateAll(paths, opts, treeTest, &set);
	if (set.count() != 0) {
		tst.failPrint("treeTest failure: {any} keys remain.\n", .{ set.count() });
		try tst.expect(false);
	}
}

test "simple" {
	const results = [_]PathToResultTag {
		.{"same1", .same},
		.{"diff1", .different},
		.{"noexist1", .err},
		.{"dir", .directory},
		.{"dir/same2", .same},
		.{"dir/diff2", .different},
		.{"dir/noexist2", .err},
	};
	try iterateTest(&.{"./simple-1", "./simple-2"}, default_opts, &results);
}

test "hiearchy-1" {
	const results = [_]PathToResultTag {
		.{"same", .same},
		.{"diff", .different},
		.{"noexist", .err},
		.{"hiearchy", .err},
	};
	try iterateTest(&.{"./hiearchy", "./hiearchy/hiearchy"}, default_opts, &results);
}
test "hiearchy-2" {
	const results = [_]PathToResultTag {
		.{"same", .same},
		.{"diff", .different},
	};
	try iterateTest(&.{"./hiearchy/hiearchy", "./hiearchy"}, default_opts, &results);
}

test "non-dir" {
	iterateAll(&.{"simple-1", "file"}, default_opts, treeInfo, {}) catch |err| {
		if (err == Io.Dir.OpenError.NotDir) return;
		return err;
	};
	iterateAll(&.{"file", "simple-1"}, default_opts, treeInfo, {}) catch |err| {
		if (err == Io.Dir.OpenError.NotDir) return;
		return err;
	};
}

test "empty-1" {
	const results = [_]PathToResultTag {};
	try iterateTest(&.{"empty", "simple-1"}, default_opts, &results);
}
test "empty-2" {
	const results = [_]PathToResultTag {
		.{"same1", .err},
		.{"diff1", .err},
		.{"noexist1", .err},
		.{"dir", .err},
	};
	try iterateTest(&.{"simple-1", "empty"}, default_opts, &results);
}

test "depth-1" {
	const results = [_]PathToResultTag {
		.{"dir1", .directory},
		.{"dir1/file", .err},
	};
	try iterateTest(&.{"depth-1", "depth-2"}, default_opts, &results);
}
test "depth-2" {
	const results = [_]PathToResultTag {
		.{"dir1", .directory},
		.{"dir1/dir2", .err},
	};
	try iterateTest(&.{"depth-2", "depth-1"}, default_opts, &results);
}

test "deep" {
	const results = [_]PathToResultTag {
		.{"dir1", .directory},
		.{"dir1/dir22", .directory},
		.{"dir1/dir22/dir333", .directory},
		.{"dir1/dir22/dir333/same", .same},
	};
	try iterateTest(&.{"deep-1", "deep-2"}, default_opts, &results);
}

test "simple emit dirs on exit" {
	const results1 = [_]PathToResultTag {
		.{"same1", .same},
		.{"diff1", .different},
		.{"noexist1", .err},
		.{"dir", .directory},
		.{"dir/same2", .same},
		.{"dir/diff2", .different},
		.{"dir/noexist2", .err},
	};
	try iterateTest(&.{"./simple-1", "./simple-2"}, .{.dirs_emit_on_exit = true}, &results1);
	const results2 = [_]PathToResultTag {
		.{"dir1", .directory},
		.{"dir1/dir22", .directory},
		.{"dir1/dir22/dir333", .directory},
		.{"dir1/dir22/dir333/same", .same},
	};
	try iterateTest(&.{"deep-1", "deep-2"}, .{.dirs_emit_on_exit = true}, &results2);
}

test "triples" {
	const results1 = [_]PathToResultTag {
		.{"same1", .same},
		.{"diff1", .different},
		.{"noexist1", .err},
		.{"dir", .directory},
		.{"dir/same2", .same},
		.{"dir/diff2", .different},
		.{"dir/noexist2", .err},
	};
	try iterateTest(&.{"./simple-1", "./simple-2", "./simple-3"}, default_opts, &results1);
	const results2 = [_]PathToResultTag {
		.{"same1", .same},
		.{"diff1", .different},
		.{"dir", .directory},
		.{"dir/same2", .same},
		.{"dir/diff2", .different},
	};
	try iterateTest(&.{"./simple-3", "./simple-1", "./simple-2"}, default_opts, &results2);
}

test "no names" {
	try iterateAll(&.{"simple-1", "simple-2"}, .{}, outInfo, {});
}
