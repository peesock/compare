//! Tests whether file-by-file comparisons function correctly.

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
fn compareSingle(name1: []const u8, name2: []const u8) !cmp.CmpEql {
	return try cmp.Cmp.compareSingle(gpa, io, name1, name2);
}

fn setup() !void {
	const small = 1024;
	const big = small * 1024 * 100;
	const work_path = "./work";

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
	std.debug.print("Creating files in './work'\n", .{});

	var tmp: Io.File = undefined;
	tmp = try work.createFile(io, "empty-1", .{});
	try tmp.hardLink(io, work, "link-empty-1", .{});
	tmp.close(io);
	(try work.createFile(io, "empty-2", .{})).close(io);

	var rng_engine = std.Random.DefaultPrng.init(69);
	const rng = rng_engine.random();
	const rand_big: []u8 = try gpa.alloc(u8, big);
	defer gpa.free(rand_big);
	const rand_small: []u8 = try gpa.alloc(u8, small);
	defer gpa.free(rand_small);
	rng.bytes(rand_big);
	rng.bytes(rand_small);

	rand_big[rand_big.len-1] = 'A';
	rand_small[rand_small.len-1] = 'A';

	tmp = try work.createFile(io, "same-big-1", .{});
	try tmp.writeStreamingAll(io, rand_big);
	try tmp.hardLink(io, work, "link-same-big-1", .{});
	tmp.close(io);
	tmp = try work.createFile(io, "same-big-2", .{});
	try tmp.writeStreamingAll(io, rand_big);
	tmp.close(io);

	tmp = try work.createFile(io, "same-small-1", .{});
	try tmp.writeStreamingAll(io, rand_small);
	tmp.close(io);
	tmp = try work.createFile(io, "same-small-2", .{});
	try tmp.writeStreamingAll(io, rand_small);
	tmp.close(io);

	rand_big[rand_big.len-1] = 'B';
	rand_small[rand_small.len-1] = 'B';

	tmp = try work.createFile(io, "diff-big", .{});
	try tmp.writeStreamingAll(io, rand_big);
	tmp.close(io);
	tmp = try work.createFile(io, "diff-small", .{});
	try tmp.writeStreamingAll(io, rand_small);
	tmp.close(io);

	try work.symLink(io, "textA", "symlink--textA-1", .{});
	try work.symLink(io, "textA", "symlink--textA-2", .{});
	try work.symLink(io, "textB", "symlink--textB", .{});
	try work.symLink(io, "text", "symlink--text", .{});
	try work.hardLink("symlink--text", work, "link-symlink--text", io, .{});

	try work.createDir(io, "dir-1", @fromBackingInt(0o644));
	try work.createDir(io, "dir-2", @fromBackingInt(0o644));

	const mode: linux.mode_t = 0o666;

	if (std.os.linux.mknodat(work.handle, "fifo-1", linux.S.IFIFO | mode, 0) < 0){
		return Io.Dir.OpenError.Unexpected;
	}
	if (std.os.linux.mknodat(work.handle, "fifo-2", linux.S.IFIFO | mode, 0) < 0){
		return Io.Dir.OpenError.Unexpected;
	}
	try work.hardLink("fifo-1", work, "link-fifo-1", io, .{});

	if (std.os.linux.mknodat(work.handle, "char-1", linux.S.IFCHR | mode, 0) < 0){
		return Io.Dir.OpenError.Unexpected;
	}
	if (std.os.linux.mknodat(work.handle, "char-2", linux.S.IFCHR | mode, 0) < 0){
		return Io.Dir.OpenError.Unexpected;
	}
	try work.hardLink("char-1", work, "link-char-1", io, .{});
}

test "tests:beforeAll" { try setup(); }

test "trolling!" {
	print("AHHHHHH!!!\n", .{});
	var iter: cmp.CmpIterator = try cmp.CmpIterator.init(gpa, io, "./test1", "./test2");
	print("AHHHHHH!!!\n", .{});
	defer iter.deinit();
	while (try iter.next()) |_| {
	}
}

test "regular same" {
	try expectEqual(.same, try compareSingle("same-small-1", "same-small-2"));
	try expectEqual(.same, try compareSingle("same-big-1", "same-big-2"));
	try expectEqual(.same, try compareSingle("empty-1", "empty-2"));
}

test "regular different" {
	try expectEqual(.different, try compareSingle("same-small-1", "diff-small"));
	try expectEqual(.different, try compareSingle("same-big-1", "diff-big"));
	try expectEqual(.different, try compareSingle("same-small-1", "same-big-1"));
	try expectEqual(.different, try compareSingle("same-big-1", "empty-1"));
}

test "regular hardlink" {
	try expectEqual(.link, try compareSingle("link-same-big-1", "same-big-1"));
	try expectEqual(.same, try compareSingle("link-same-big-1", "same-big-2"));
	try expectEqual(.link, try compareSingle("link-empty-1", "empty-1"));
	try expectEqual(.same, try compareSingle("link-empty-1", "empty-2"));
}

test "symlink nofollow" {
	try expectEqual(.same, try compareSingle("symlink--textA-1", "symlink--textA-2"));
	try expectEqual(.different, try compareSingle("symlink--textA-1", "symlink--textB"));
	try expectEqual(.different, try compareSingle("symlink--textA-1", "symlink--text"));
}

test "symlink hardlink" {
	try expectEqual(.link, try compareSingle("link-symlink--text", "symlink--text"));
}

test "directory" {
	try expectEqual(.directory, try compareSingle("dir-1", "dir-2"));
}

test "fifo" {
	try expectEqual(.incomparable, try compareSingle("fifo-1", "fifo-2"));
}

test "fifo hardlink" {
	try expectEqual(.link, try compareSingle("link-fifo-1", "fifo-1"));
}

test "char" {
	try expectEqual(.same, try compareSingle("char-1", "char-2"));
	try expectEqual(.different, try compareSingle("char-1", "/dev/urandom"));
}

test "char hardlink" {
	try expectEqual(.link, try compareSingle("link-char-1", "char-1"));
}

test "non-existent" {
	if (compareSingle("same-big-1", "file_of_lies")) |val| {
		try expectEqual(Io.Dir.AccessError.FileNotFound, val);
	} else |err| {
		try expectEqual(Io.Dir.AccessError.FileNotFound, err);
	}
}

test "different filetypes" {
	try expectEqual(.diffkind, try compareSingle("same-big-1", "symlink--textA-1"));
	try expectEqual(.diffkind, try compareSingle("same-big-1", "fifo-1"));
	try expectEqual(.diffkind, try compareSingle("same-big-1", "char-1"));
	try expectEqual(.diffkind, try compareSingle("same-big-1", "dir-1"));
	try expectEqual(.diffkind, try compareSingle("fifo-1", "char-1"));
}
