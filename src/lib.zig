//! Type for comparing files with each other to determine equality.
const std = @import("std");
const utils = @import("utils.zig");
const Io = std.Io;
const c = std.c;
const linux = std.os.linux;
const log = std.log;
const print = std.debug.print;

const Kind = Io.File.Kind;
const statxKind = Io.Threaded.statxKind;

const Cmp = @This();

pub const FileError = Io.Dir.StatFileError || Io.Dir.AccessError || Io.File.ReadStreamingError;

// todo:
// optimize allocators for compare() and friends
// figure out comptime to optimize for d_ino and d_type in Cmp.compare()
//
// future todo:
// arbitrary number of comparisons using arraylist instead of binary file pairs

/// Possible results for file-by-file comparison.
pub const Result = union(ResultTag) {
	/// File content (or function) is the same.
	same: Kind,
	/// File content differs.
	different: Kind,
	/// File type differs.
	diffkind,
	// diffkind: struct { Kind, Kind },
	/// Files link to the same inode.
	link: Kind,
	/// Files can't be compared (directories, FIFOs, sockets).
	incomparable: Kind,
	/// A file operation returned an error.
	err: struct { FileError, usize },
	/// Unknown file, can't compare.
	unknown,
};
pub const ResultTag = enum {
	same,
	different,
	diffkind,
	link,
	incomparable,
	err,
	unknown,
};

pub const Input = struct {
	dir: Io.Dir,
	name: []const u8,
};

io: Io,
alloc: std.mem.Allocator,

/// Quickly compare 2 files.
pub fn compareSingle(alloc: std.mem.Allocator, io: Io, name1: []const u8, name2: []const u8) !Result {
	const cwd = Io.Dir.cwd();
	const cmp: Cmp = .{ .alloc = alloc, .io = io };
	var args = [_]Input { .{ .dir = cwd, .name = name1 }, .{ .dir = cwd, .name = name2 } };
	return cmp.compare(&args);
}

/// Compare number of files given slice of parent directories and slice of filenames.
pub fn compare(self: @This(), input: []Input) !Result {
	std.debug.assert(input.len >= 2);
	const len = input.len;
	const stats: []linux.Statx = try self.alloc.alloc(linux.Statx, input.len);
	defer self.alloc.free(stats);
	for (input, 0..) |item, i| {
		stats[i] = utils.statx(item.dir, item.name) catch |err| return .{ .err = .{ err, i } };
	}
	const kinds: []Kind = try self.alloc.alloc(Kind, input.len);
	defer self.alloc.free(kinds);
	for (stats, 0..) |stat, i| {
		kinds[i] = statxKind(stat.mode);
	}
	var i: usize = 1;
	var link = true;
	const kind = kinds[0];
	while (i < len) : (i += 1) {
			if (kind != kinds[i]) return .diffkind;
			if (link) {
				if (
				stats[0].ino       != stats[i].ino       or
				stats[0].dev_minor != stats[i].dev_minor or
				stats[0].dev_major != stats[i].dev_major
				) link = false;
			}
	}
	if (link) return .{ .link = kind };

	switch (kind) {

		.file => {
			i = 1;
			var bufsiz: usize = stats[0].blksize;
			while (i < len) : (i += 1) {
				if (stats[0].size != stats[i].size) return .{ .different = kind };
				if (stats[i].blksize > bufsiz) bufsiz = stats[i].blksize;
			}
			bufsiz *= 4;

			// note: try using 1 allocation and 2 slices
			const buf0: []u8 = try self.alloc.alloc(u8, bufsiz);
			defer self.alloc.free(buf0);
			const buf: []u8 = try self.alloc.alloc(u8, bufsiz);
			defer self.alloc.free(buf);

			const file0 = input[0].dir.openFile(self.io, input[0].name, .{}) catch |err| return .{ .err = .{ err, 0 } };
			defer file0.close(self.io);
			i = 1;
			var file: Io.File = undefined;
			var eos = false;
			while (i < len) : (i += 1) {
				file = input[i].dir.openFile(self.io, input[i].name, .{}) catch |err| return .{ .err = .{ err, i } };
				defer file.close(self.io);
				eos = false;
				while (!eos) {
					utils.readStreamingAll(file0, self.io, buf0) catch |err| {
						if (err != Io.File.ReadStreamingError.EndOfStream) return .{ .err = .{ err, 0 } };
						eos = true;
					};
					utils.readStreamingAll(file, self.io, buf) catch |err| {
						if (err != Io.File.ReadStreamingError.EndOfStream) return .{ .err = .{ err, i } };
						eos = true;
					};
					if (!std.mem.eql(u8, buf0, buf)) return .{ .different = kind };
				}
			}

			return .{ .same = kind };
		},

		.sym_link => {
			i = 1;
			const size = stats[0].size;
			while (i < len) : (i += 1) {
				if (size != stats[i].size) return .{ .different = kind };
			}
			if (size == 0) return .{ .incomparable = .unknown }; // linux "magic" symlink
			const buf0 = try self.alloc.alloc(u8, size);
			defer self.alloc.free(buf0);
			const buf = try self.alloc.alloc(u8, size);
			defer self.alloc.free(buf);

			i = 1;
			_ = try input[0].dir.readLink(self.io, input[0].name, buf0);
			while (i < len) : (i += 1) {
				_ = try input[i].dir.readLink(self.io, input[i].name, buf);
				if (!std.mem.eql(u8, buf0, buf)) return .{ .different = kind };
			}
			return .{ .same = kind };

		},
		.block_device,
		.character_device => {
			i = 1;
			while (i < len) : (i += 1) {
				if (stats[0].rdev_minor != stats[i].rdev_minor or stats[0].rdev_major != stats[i].rdev_major)
					return .{ .different = kind };
			}
			return .{ .same = kind };
		},
		.directory,
		.named_pipe,
		.unix_domain_socket => {
			return .{ .incomparable = kind };
		},
		else => return .unknown
	}
}

pub const TrunkIterator = struct {
	pub const Dir = struct {
		dir: Io.Dir,
		name_buf: [Io.Dir.max_name_bytes]u8 = undefined, // this gets large for windows.
		name_len: u16 = 0,

		pub fn name(self: *const @This()) []const u8 {
			return self.name_buf[0..self.name_len];
		}
	};

	pub const Dirs = struct {
		iter: Io.Dir.Iterator,
		trunk: Dir,
		branch: Dir,
	};

	cmp: Cmp,
	dirsList: std.ArrayList(Dirs),
	current: *Dirs,
	result: Result = .unknown,

	/// Also run deinit() to free resources.
	pub fn init(cmp: Cmp, trunk_path: []const u8, branch_path: []const u8) !TrunkIterator {
		const cwd = Io.Dir.cwd();
		const trunk = try cwd.openDir(cmp.io, trunk_path, .{ .follow_symlinks = false, .iterate = true });
		const branch = try cwd.openDir(cmp.io, branch_path, .{ .follow_symlinks = false });
		const dirs = Dirs {
			.iter = trunk.iterate(),
			.trunk = .{ .dir = trunk },
			.branch = .{ .dir = branch },
		};
		var dirsList = try std.ArrayList(Dirs).initCapacity(cmp.alloc, 1);
		// errdefer dirsList.deinit(alloc);
		dirsList.appendAssumeCapacity(dirs);
		return .{
			.cmp = cmp,
			.dirsList = dirsList,
			.current = &dirsList.items[0],
		};
	}

	/// Frees resources.
	pub fn deinit(self: *TrunkIterator) void {
		for (self.dirsList.items) |dir| {
			dir.trunk.dir.close(self.cmp.io);
			dir.branch.dir.close(self.cmp.io);
		}
		self.dirsList.deinit(self.cmp.alloc);
	}

	/// Returns current name. Unsafe.
	pub fn name(self: @This()) []const u8 {
		return self.current.trunk.name();
	}

	// Allocates current full path name. Must be freed by caller.
	pub fn fullName(self: @This(), alloc: std.mem.Allocator) ![]const u8 {
		var list = try std.ArrayList([]const u8).initCapacity(alloc, self.dirsList.items.len);
		defer list.deinit(alloc);
		for (self.dirsList.items) |*dir| {
			list.appendAssumeCapacity(dir.trunk.name());
		}
		return try std.fs.path.join(alloc, list.items);
	}

	pub fn next(self: *TrunkIterator) !?void {
		if (self.result == .incomparable and self.result.incomparable == .directory) {
			// add dir!
			const trunk_name = self.current.trunk.name();
			errdefer self.result = .unknown;
			const trunk = try self.current.trunk.dir.openDir(self.cmp.io, trunk_name, .{
				.follow_symlinks = false,
				.iterate = true
			});
			const branch = try self.current.branch.dir.openDir(self.cmp.io, trunk_name, .{
				.follow_symlinks = false
			});
			const dirs = Dirs{
				.iter = trunk.iterate(),
				.trunk = .{ .dir = trunk },
				.branch = .{ .dir = branch },
			};
			self.current = try self.dirsList.addOne(self.cmp.alloc);
			self.current.* = dirs;
		}

		var dentry: Io.Dir.Entry = undefined;
		while (true) {
			// iterate current dir!
			self.current = self.dirsList.lastPtr() orelse return null;
			dentry = self.current.iter.next(self.cmp.io) catch |err| {
				// strange error, but keep going anyway...
				self.dirsRemove();
				return err;
			} orelse {
				self.dirsRemove();
				continue;
			};
			break;
		}
		self.current.trunk.name_len = @intCast(dentry.name.len);
		@memcpy(self.current.trunk.name_buf[0..dentry.name.len], dentry.name);

		var args = [_]Input {
			.{ .dir = self.current.branch.dir, .name = dentry.name },
			.{ .dir = self.current.trunk.dir, .name = dentry.name },
		};
		self.result = try self.cmp.compare(&args);
	}

	fn dirsRemove(self: *TrunkIterator) void {
		self.current.trunk.dir.close(self.cmp.io);
		self.current.branch.dir.close(self.cmp.io);
		_ = self.dirsList.pop() orelse unreachable;
	}

	/// Create TrunkIterator and iterate through it with `func` and `data` all at once.
	/// `func` needs the following signature: `fn (iter: *TrunkIterator, data: anytype) anyerror!void`.
	/// `data` parameter can be excluded.
	/// `data` is a pointer of any type, or void.
	pub fn iterateAll (alloc: std.mem.Allocator, io: Io, trunk: []const u8, branch: []const u8, comptime func: anytype, data: anytype) anyerror!void {
		const dataType = @TypeOf(data);
		const funcType = @TypeOf(func);
		if (@typeInfo(funcType) != .@"fn") @compileError("func should be a function.");
	
		const Func = if (dataType == void)
			fn (iter: *TrunkIterator) anyerror!void
		else if (@typeInfo(dataType) == .pointer)
			fn (iter: *TrunkIterator, data: dataType) anyerror!void
		else
			@compileError("data must be void or pointer.");
		if (funcType != Func) @compileError("func parameters or data is wrong.");
	
		var iter = try TrunkIterator.init(.{.alloc = alloc, .io = io}, trunk, branch);
		defer iter.deinit();
		while (true) {
			try iter.next() orelse break;
			try if (dataType == void) func(&iter) else func(&iter, data);
		}
	}

};
