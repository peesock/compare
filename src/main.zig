const std = @import("std");
const Io = std.Io;
const log = std.log;
const print = std.debug.print;

const Cmp = @import("cmp");

// feature list:
// compare files and show result, with or without names
// compare trees and show result, with 1 name per result
// filter files based on result
pub fn main(init: std.process.Init) !void {
	const arena: std.mem.Allocator = init.arena.allocator();
	const io = init.io;
	const args = try init.minimal.args.toSlice(arena);

	const cmp: Cmp = .{ .alloc = arena, .io = io };
	const cwd = Io.Dir.cwd();
	const out = try cmp.compare(cwd, cwd, args[1], args[2]);
	print("{any}\n", .{out});
	if (out == .incomparable and out.incomparable == .directory) {
		var iter = try Cmp.TrunkIterator.init(cmp, args[1], args[2]);
		defer iter.deinit();
		while (try iter.next()) |_| {
			print("{any}\n", .{iter.result});
		}
	}
}
