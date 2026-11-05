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

// todo:
// optimize allocators for compare() and friends
// figure out comptime to optimize for d_ino and d_type in Cmp.compare()
// don't use anyerror

/// Possible results for file-by-file comparison.
pub const Result = union(ResultTag) {
	/// File content (or function) is the same.
	same: Kind,
	/// File content differs.
	different: Kind,
	/// File type differs.
	diffkind: struct { Kind, Kind },
	/// Files link to the same inode.
	link: Kind,
	/// Files are directories (incomparable, but can be iterated).
	directory,
	/// Files can't be compared (FIFOs, sockets).
	incomparable: Kind,
	/// Specific to linux procfs.
	magic,
	/// A file doesn't exist: 0 = file 1, 1 = file 2.
	noexist: u1,
	/// Unknown file, can't compare.
	unknown,
	/// Used for iterators --- directory has ended.
	eod,
};
pub const ResultTag = enum {
	same,
	different,
	diffkind,
	link,
	directory,
	incomparable,
	magic,
	noexist,
	unknown,
	eod,
};

io: Io,
alloc: std.mem.Allocator,

/// Quickly compare 2 files.
pub fn compareSingle(alloc: std.mem.Allocator, io: Io, name1: []const u8, name2: []const u8) !Result {
	const cwd = Io.Dir.cwd();
	const cmp: Cmp = .{ .alloc = alloc, .io = io };
	return cmp.compare(cwd, cwd, name1, name2);
}

/// Compare 2 files given 2 parent directories and 2 names.
pub fn compare(self: @This(), dir1: Io.Dir, dir2: Io.Dir, name1: []const u8, name2: []const u8)
anyerror!Result {
	const stat1: linux.Statx = utils.statx(dir1, name1) catch |err| {
		if (err == Io.Dir.StatFileError.FileNotFound) return .{ .noexist = 0 };
		return err;
	};
	const stat2: linux.Statx = utils.statx(dir2, name2) catch |err| {
		if (err == Io.Dir.StatFileError.FileNotFound) return .{ .noexist = 1 };
		return err;
	};
	const kind = statxKind(stat1.mode);
	const kind2 = statxKind(stat2.mode);
	if (kind != kind2) return .{ .diffkind = .{ statxKind(stat1.mode), statxKind(stat2.mode) } };
	if (
		stat1.dev_major == stat2.dev_major and
		stat1.dev_minor == stat2.dev_minor and
		stat1.ino == stat2.ino
	) return .{ .link = kind };

	switch (kind) {

		.file => {
			if (stat1.size != stat2.size) return .{ .different = kind };
			const bufsiz = 2 * if (stat1.blksize >= stat2.blksize)
				stat1.blksize else stat2.blksize;
			const file1 = try dir1.openFile(self.io, name1, .{});
			defer file1.close(self.io);
			const file2 = try dir2.openFile(self.io, name2, .{});
			defer file2.close(self.io);
			return if (try self.dataIsEqual(file1, file2, bufsiz))
				.{ .same = .file } else .{ .different = .file };
		},
		.sym_link => {
			if (stat1.size != stat2.size) return .{ .different = kind };
			if (stat1.size == 0) return .magic;
			const buf1 = try self.alloc.alloc(u8, stat1.size);
			defer self.alloc.free(buf1);
			const buf2 = try self.alloc.alloc(u8, stat1.size);
			defer self.alloc.free(buf2);

			_ = try dir1.readLink(self.io, name1, buf1);
			_ = try dir2.readLink(self.io, name2, buf2);
			return if (std.mem.eql(u8, buf1, buf2))
				.{ .same = .sym_link } else .{ .different = .sym_link };
		},
		.block_device,
		.character_device => {
			return
				if (stat1.rdev_major == stat2.rdev_major and stat1.rdev_minor == stat2.rdev_minor)
				.{ .same = kind } else .{ .different = kind };
		},
		.directory => return .directory,
		.named_pipe,
		.unix_domain_socket => {
			return .{ .incomparable = kind };
		},
		else => return .unknown
	}
}

/// Compares file contents from file pointers using a buffer of buf_size.
fn dataIsEqual(self: Cmp, file1: Io.File, file2: Io.File, buf_size: usize) !bool {
	const buf1: []u8 = try self.alloc.alloc(u8, buf_size);
	defer self.alloc.free(buf1);
	const buf2: []u8 = try self.alloc.alloc(u8, buf_size);
	defer self.alloc.free(buf2);

	var eos = false;
	while (!eos) {
		utils.readStreamingAll(file1, self.io, buf1) catch |err| {
			if (err != Io.File.ReadStreamingError.EndOfStream) return err;
			eos = true;
		};
		utils.readStreamingAll(file2, self.io, buf2) catch |err| {
			if (err != Io.File.ReadStreamingError.EndOfStream) return err;
			eos = true;
		};
		if (!std.mem.eql(u8, buf1, buf2)) return false;
	}
	return true;
}

pub const TrunkIterator = struct {
	pub const Dirs = struct {
		iter: Io.Dir.Iterator,
		trunk: Io.Dir,
		branch: Io.Dir,
		// this gets large for windows. consider ArrayList
		name_buf: [Io.Dir.max_name_bytes]u8 = undefined,
		name_len: u16 = 0,
	};

	cmp: Cmp,
	dirs: std.ArrayList(Dirs),
	current: *Dirs,
	result: Result = undefined,

	/// Returns current name. Unsafe.
	pub fn name(self: @This()) []const u8 {
		return self.current.name_buf[0..self.current.name_len];
	}

	// Allocates current full path name. Must be freed by caller.
	pub fn fullName(self: @This(), alloc: std.mem.Allocator) ![]const u8 {
		var list = try std.ArrayList([]const u8).initCapacity(alloc, self.dirs.items.len);
		defer list.deinit(alloc);
		for (self.dirs.items) |*dir| {
			list.appendAssumeCapacity(dir.name_buf[0..dir.name_len]);
		}
		return try std.fs.path.join(alloc, list.items);
	}

	pub const Func = *const fn (result: anyerror!Cmp.Result, iter: *TrunkIterator, data: *anyopaque) anyerror!void;
	/// Recursively iterate and run func for each result, in one shot.
	pub fn iterateAll(
	alloc: std.mem.Allocator,
	io: Io,
	trunk_path: []const u8,
	branch_path: []const u8,
	func: Func,
	data: *anyopaque,
) !void {
		var iter = try TrunkIterator.init(alloc, io, trunk_path, branch_path);
		defer iter.deinit();
		var res: anyerror!Result = undefined;
		while (true) {
			if (iter.next()) |value| {
				value orelse break;
				res = iter.result;
			} else |err| {
				res = err;
			}
			try func(res, &iter, data);
		}
	}

	/// Also run deinit() to free resources.
	pub fn init(alloc: std.mem.Allocator, io: Io, trunk_path: []const u8, branch_path: []const u8) !TrunkIterator {
		const cwd = Io.Dir.cwd();
		const cmp: Cmp = .{ .alloc = alloc, .io = io };
		var dirs = try std.ArrayList(Dirs).initCapacity(alloc, 1);
		errdefer dirs.deinit(alloc);
		const trunk = try cwd.openDir(io, trunk_path, .{ .iterate = true });
		try dirs.append(alloc, .{
			.iter = trunk.iterateAssumeFirstIteration(),
			.trunk = trunk,
			.branch = try cwd.openDir(io, branch_path, .{}),
		});

		return .{
			.cmp = cmp,
			.dirs = dirs,
			.current = &dirs.items[0],
		};
	}

	/// Frees resources.
	pub fn deinit(self: *TrunkIterator) void {
		self.dirs.deinit(self.cmp.alloc);
	}

	pub fn next(self: *TrunkIterator) !?void {
		var dentry: Io.Dir.Entry = undefined;
		if (self.result == .directory) {
			const cname = self.name();
			// add dir!
			const trunk = try self.current.trunk.openDir(self.cmp.io, cname, .{ .follow_symlinks = false, .iterate = true });
			var dirs = Dirs {
				.iter = trunk.iterateAssumeFirstIteration(),
				.trunk = trunk,
				.branch = try self.current.branch.openDir(self.cmp.io, cname, .{ .follow_symlinks = false }),
			};
			// we want to preemptively reach into dentry to make sure it's iterable before committing to
			// adding to self.dirs.
			dentry = try dirs.iter.next(self.cmp.io) orelse {
				// NOTE: may become reachable in future versions!
				self.current = self.dirs.lastPtr() orelse unreachable;
				self.result = .eod;
				return;
			};
			self.current = try self.dirs.addOne(self.cmp.alloc);
			self.current.* = dirs;

		} else {
			// iterate current dir!
			self.current = self.dirs.lastPtr() orelse return null;
			dentry = self.current.iter.next(self.cmp.io) catch |err| {
				// strange error, but keep going anyway...
				self.dirsRemove();
				return err;
			} orelse {
				self.dirsRemove();
				// make exception for root dirs and return null
				self.current = self.dirs.lastPtr() orelse return null;
				self.result = .eod;
				return;
			};
		}
		self.current.name_len = @intCast(dentry.name.len);
		@memcpy(self.current.name_buf[0..self.current.name_len], dentry.name);
		// NOTE: handle permission denied?
		self.result = try self.cmp.compare(self.current.branch, self.current.trunk, dentry.name, dentry.name);
	}

	fn dirsRemove(self: *TrunkIterator) void {
		self.current.trunk.close(self.cmp.io);
		self.current.branch.close(self.cmp.io);
		_ = self.dirs.pop() orelse unreachable;
	}

};
