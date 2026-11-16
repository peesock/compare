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
	diffkind: struct { Kind, Kind },
	/// Files link to the same inode.
	link: Kind,
	/// Files can't be compared (directories, FIFOs, sockets).
	incomparable: Kind,
	/// Specific to linux procfs.
	magic,
	/// A file operation returned an error.
	err: struct { FileError, enum { file1, file2 }},
	/// Unknown file, can't compare.
	unknown,
};
pub const ResultTag = enum {
	same,
	different,
	diffkind,
	link,
	incomparable,
	magic,
	err,
	unknown,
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
!Result {
	const stat1: linux.Statx = utils.statx(dir1, name1) catch |err| return .{ .err = .{ err, .file1 } };
	const stat2: linux.Statx = utils.statx(dir2, name2) catch |err| return .{ .err = .{ err, .file2 } };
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
			const file1 = dir1.openFile(self.io, name1, .{}) catch |err| return .{ .err = .{ err, .file1 } };
			defer file1.close(self.io);
			const file2 = dir2.openFile(self.io, name2, .{}) catch |err| return .{ .err = .{ err, .file2 } };
			defer file2.close(self.io);

			// note: try using 1 allocation and 2 slices
			const buf1: []u8 = try self.alloc.alloc(u8, bufsiz);
			defer self.alloc.free(buf1);
			const buf2: []u8 = try self.alloc.alloc(u8, bufsiz);
			defer self.alloc.free(buf2);

			var eos = false;
			while (!eos) {
				utils.readStreamingAll(file1, self.io, buf1) catch |err| {
					if (err != Io.File.ReadStreamingError.EndOfStream) return .{ .err = .{ err, .file1 } };
					eos = true;
				};
				utils.readStreamingAll(file2, self.io, buf2) catch |err| {
					if (err != Io.File.ReadStreamingError.EndOfStream) return .{ .err = .{ err, .file2 } };
					eos = true;
				};
				if (!std.mem.eql(u8, buf1, buf2)) return .{ .different = kind };
			}
			return .{ .same = kind };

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
		iter: Io.Dir.Iterator = undefined,
		// this gets large for windows. consider ArrayList
		name_buf: [Io.Dir.max_name_bytes]u8 = undefined,
		name_len: u16 = 0,

		// note: pointer??
		pub fn name(self: *const @This()) []const u8 {
			return self.name_buf[0..self.name_len];
		}
	};

	pub const Dirs = struct {
		trunk: Dir,
		branch: Dir,
	};

	cmp: Cmp,
	dirsList: std.ArrayList(Dirs),
	current: *Dirs,
	result: Result = undefined,

	/// Also run deinit() to free resources.
	pub fn init(cmp: Cmp, trunk_path: []const u8, branch_path: []const u8) !TrunkIterator {
		const cwd = Io.Dir.cwd();
		const trunk = try cwd.openDir(cmp.io, trunk_path, .{ .follow_symlinks = false, .iterate = true });
		const branch = try cwd.openDir(cmp.io, branch_path, .{ .follow_symlinks = false });
		const dirs = Dirs {
			.trunk = Dir {
				.dir = trunk,
				.iter = trunk.iterate(),
			},
			.branch = Dir {
				.dir = branch,
			},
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
			self.result = .unknown;
			const trunk = try self.current.trunk.dir.openDir(self.cmp.io, self.current.trunk.name(), .{ .follow_symlinks = false, .iterate = true });
			const branch = try self.current.branch.dir.openDir(self.cmp.io, self.current.trunk.name(), .{ .follow_symlinks = false });
			const dirs = Dirs{
				.trunk = Dir {
					.dir = trunk,
					.iter = trunk.iterate(),
				},
				.branch = Dir {
					.dir = branch,
				},
			};
			self.current = try self.dirsList.addOne(self.cmp.alloc);
			self.current.* = dirs;

		}
		var dentry: Io.Dir.Entry = undefined;
		while (true) {
			// iterate current dir!
			self.current = self.dirsList.lastPtr() orelse return null;
			dentry = self.current.trunk.iter.next(self.cmp.io) catch |err| {
				// strange error, but keep going anyway...
				self.dirsRemove();
				return err;
			} orelse {
				self.dirsRemove();
				// make exception for root dirs and return null
				self.current = self.dirsList.lastPtr() orelse return null;
				continue;
			};
			break;
		}
		self.current.trunk.name_len = @intCast(dentry.name.len);
		@memcpy(self.current.trunk.name_buf[0..dentry.name.len], dentry.name);

		// NOTE: handle permission denied?
		self.result = try self.cmp.compare(self.current.branch.dir, self.current.trunk.dir, dentry.name, dentry.name);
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
