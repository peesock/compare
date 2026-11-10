const std = @import("std");
const Io = std.Io;
const log = std.log;
const print = std.debug.print;

const cmp = @import("cmp");

// feature list:
// compare files and show result, with or without names
// compare trees and show result, with 1 name per result
// filter files based on result
pub fn main(init: std.process.Init) !void {
	// Prints to stderr, unbuffered, ignoring potential errors.
	print("All your {s} are belong to us.\n", .{"codebase"});

	// This is appropriate for anything that lives as long as the process.
	const arena: std.mem.Allocator = init.arena.allocator();
	// const gpa: std.mem.Allocator = std.heap.SafeAllocator;

	// Accessing command line arguments:
	const args = try init.minimal.args.toSlice(arena);
	for (args) |arg| {
		log.info("arg: {s}", .{arg});
	}

	// In order to do I/O operations need an `Io` instance.
	const io = init.io;

	const out = cmp.compare_single(init.arena, io, "./test1", "./test2");
	print("{any}\n", .{out});
}
