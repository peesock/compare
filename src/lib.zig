const std = @import("std");
const Io = std.Io;
const c = std.c;
const linux = std.os.linux;
const log = std.log;
const print = std.debug.print;

const Kind = Io.File.Kind;
const statxKind = Io.Threaded.statxKind;

// todo:
// optimize allocators for compare() and friends

pub const CmpEql = enum {
	same,
	different,
	diffkind,
	link,
	directory,
	incomparable,
	magic,
	noexist,
	unknown,
};

/// Possible results for file-by-file comparison.
pub const CmpResult = union(CmpEql) {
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
};

/// Type for comparing files with each other to determine equality.
pub const Cmp = struct {
	io: Io,
	alloc: std.mem.Allocator,

	pub fn compare(self: Cmp, dir1: Io.Dir, dir2: Io.Dir, name1: []const u8, name2: []const u8)
	anyerror!CmpResult {
		const stat1: linux.Statx = statx(dir1, name1) catch |err| {
			if (err == Io.Dir.StatFileError.FileNotFound) return .{ .noexist = 0 };
			return err;
		};
		const stat2: linux.Statx = statx(dir2, name2) catch |err| {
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

	/// Quickly compare 2 files.
	pub fn compareSingle(alloc: std.mem.Allocator, io: Io, name1: []const u8, name2: []const u8) !CmpResult {
		const cwd = Io.Dir.cwd();
		const cmp: Cmp = .{ .alloc = alloc, .io = io };
		return cmp.compare(cwd, cwd, name1, name2);
	}

	/// Compares file contents from file pointers using a buffer of buf_size.
	fn dataIsEqual(self: Cmp, file1: Io.File, file2: Io.File, buf_size: usize) !bool {
		const buf1: []u8 = try self.alloc.alloc(u8, buf_size);
		defer self.alloc.free(buf1);
		const buf2: []u8 = try self.alloc.alloc(u8, buf_size);
		defer self.alloc.free(buf2);

		var eos = false;
		while (!eos) {
			readStreamingAll(file1, self.io, buf1) catch |err| {
				if (err != Io.File.ReadStreamingError.EndOfStream) return err;
				eos = true;
			};
			readStreamingAll(file2, self.io, buf2) catch |err| {
				if (err != Io.File.ReadStreamingError.EndOfStream) return err;
				eos = true;
			};
			if (!std.mem.eql(u8, buf1, buf2)) return false;
		}
		return true;
	}
};

pub const Dirs = struct {
	iter: Io.Dir.Iterator,
	trunk: Io.Dir,
	branch: Io.Dir,
};

// make an iterator with an init function, please and thank you!
pub const CmpIterator = struct {
	cmp: Cmp,
	dirs: std.ArrayList(Dirs),
	current_dirs: *Dirs,
	name_buf: [256]u8 = undefined,
	name: []u8 = undefined,

	/// Also run deinit() to free resources.
	pub fn init(alloc: std.mem.Allocator, io: Io, trunk_path: []const u8, branch_path: []const u8) !CmpIterator {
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
			.current_dirs = &dirs.items[0],
		};
	}

	/// Frees resources.
	pub fn deinit(self: *CmpIterator) void {
		self.dirs.deinit(self.cmp.alloc);
	}

	// NOTE: figure out comptime to optimize for d_ino and d_type in Cmp.compare()
	pub fn next(self: *CmpIterator) !?CmpResult {
		self.current_dirs = self.dirs.lastPtr() orelse return null;
		var dentry: Io.Dir.Entry = undefined;
		while (true) {
			dentry = self.current_dirs.iter.next(self.cmp.io) catch |err| {
				self.dirsRemove();
				return err;
			} orelse {
				self.dirsRemove();
				self.current_dirs = self.dirs.lastPtr() orelse return null;
				continue;
			};
			self.name = self.name_buf[0..dentry.name.len];
			@memcpy(self.name, dentry.name);
			// try self.name_buf.replaceRange(self.cmp.alloc, 0, dentry.name.len, dentry.name);
			break;
		}

		const result = try self.cmp.compare(self.current_dirs.branch, self.current_dirs.trunk, self.name, self.name);
		if (result == .directory) {
			self.dirsAdd() catch |err| {
				print("Couldn't open dir '{s}'. Error: {any}\n", .{self.name, err});
			};
		}
		return result;
	}

	fn dirsRemove(self: *CmpIterator) void {
		self.current_dirs.trunk.close(self.cmp.io);
		self.current_dirs.branch.close(self.cmp.io);
		_ = self.dirs.pop() orelse unreachable;
	}

	fn dirsAdd(self: *CmpIterator) !void {
		const trunk = try self.current_dirs.trunk.openDir(self.cmp.io, self.name, .{ .follow_symlinks = false, .iterate = true });
		try self.dirs.append(self.cmp.alloc, .{
			.iter = trunk.iterateAssumeFirstIteration(),
			.trunk = trunk,
			.branch = try self.current_dirs.branch.openDir(self.cmp.io, self.name, .{ .follow_symlinks = false }),
		});
	}

	pub const Func = *const fn (a: anyerror!CmpResult, b: *CmpIterator) anyerror!void;

	/// Recursively iterate and run func for each result, in one shot.
	pub fn iterateAll(
	alloc: std.mem.Allocator,
	io: Io,
	trunk_path: []const u8,
	branch_path: []const u8,
	func: Func
	) !void {
		var iter = try CmpIterator.init(alloc, io, trunk_path, branch_path);
		defer iter.deinit();
		var res: anyerror!CmpResult = undefined;
		while (true) {
			if (iter.next()) |value| {
				res = value orelse break;
			} else |err| {
				res = err;
			}
			try func(res, &iter);
		}
	}

};

fn readStreamingAll(file: Io.File, io: Io, buffer: []u8) Io.File.ReadStreamingError!void {
	var index: usize = 0;
	while (index < buffer.len) {
		index += try file.readStreaming(io, &.{buffer[index..]});
	}
}

fn statx(dir: Io.Dir, sub_path: []const u8) Io.Dir.StatFileError!linux.Statx {
	var buf: [std.posix.PATH_MAX]u8 = undefined;
	const path = try Io.Threaded.pathToPosix(sub_path, &buf);
	const fd = dir.handle;
	var statbuf: linux.Statx = undefined;
	const opts: linux.STATX = .{
		.TYPE = true, // doesn't work??
		.SIZE = true,
		.INO = true,
	};
	const out: usize = linux.statx(fd, path.ptr, linux.AT.SYMLINK_NOFOLLOW, opts, &statbuf);
	return switch (linux.errno(@as(isize, @bitCast(out)))) {
		.SUCCESS => statbuf,
		.NOENT => Io.Dir.StatFileError.FileNotFound,

		else => Io.Dir.StatFileError.Unexpected
	};
}
