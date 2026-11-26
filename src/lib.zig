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
// add tests for >2 comparisons
// get rid of cmp object, pass allocator and io everywhere
// optimize allocators for compare() and friends
// figure out comptime to optimize for d_ino and d_type in Cmp.compare()
// close and reopen files upon changing hiearchies for resource usage?
//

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
	/// Unknown file, can't compare.
	unknown,
	/// A file operation returned an error.
	err: struct { FileError, usize },
};
pub const ResultTag = enum {
	same,
	different,
	diffkind,
	link,
	incomparable,
	unknown,
	err,
};

pub const FullInput = struct {
	dir: Io.Dir,
	name: []const u8,
};

io: Io,
alloc: std.mem.Allocator,

/// Quickly compare 2 files.
pub fn compareSingle(alloc: std.mem.Allocator, io: Io, name1: []const u8, name2: []const u8) !Result {
	const cwd = Io.Dir.cwd();
	const cmp: Cmp = .{ .alloc = alloc, .io = io };
	const args = [_]FullInput { .{ .dir = cwd, .name = name1 }, .{ .dir = cwd, .name = name2 } };
	return cmp.compare(args);
}

fn hasField (comptime t: type, comptime field: []const u8) bool {
	return if (std.meta.fieldIndex(t, field)) |_| true else false;
}

fn isArray(comptime info: std.lang.Type) bool {
	if (info == .array or
	   (info.pointer.size == .one and @typeInfo(info.pointer.child) == .array))
	   return true;
	if (info == .pointer and info.pointer.size == .slice) return false;
	@compileError("Must be array or slice.");
}

/// Compare number of files given slice of parent directories and slice of filenames.
/// Asserts that input.len >= 2.
/// Takes slices or array of `FullInput`, or `ShortInput`, which = struct {
///     name: []const u8,
///     dirs: []Io.Dir, // or [_]Io.Dir
/// }.
pub fn compare(self: @This(), input: anytype) !Result {
	comptime var Short = false;
	comptime {
		const Type = @TypeOf(input);
		const Info = @typeInfo(Type);
		var FinalInfo: std.lang.Type = Info;
		if (Info == .@"struct" and
		   hasField(Type, "name") and
		   @TypeOf(input.name) == []const u8 and
		   hasField(Type, "dirs"))
		{
			FinalInfo = @typeInfo(@TypeOf(input.dirs));
			Short = true;
			if (std.meta.Elem(@TypeOf(input.dirs)) != Io.Dir) @compileError("Wrong type.");
		}
		else if (std.meta.Elem(Type) != FullInput) @compileError("Wrong type.");
	}
	
	const len = if (Short) input.dirs.len else input.len;
	std.debug.assert(len >= 2);

	const stats: []linux.Statx = try self.alloc.alloc(linux.Statx, len);
	defer self.alloc.free(stats);
	if (Short) {
		for (input.dirs, 0..) |dir, i| {
			stats[i] = utils.statx(dir, input.name) catch |err| return .{ .err = .{ err, i } };
		}
	} else {
		for (input, 0..) |item, i| {
			stats[i] = utils.statx(item.dir, item.name) catch |err| return .{ .err = .{ err, i } };
		}
	}
	const kinds: []Kind = try self.alloc.alloc(Kind, len);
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
				if (stats[0].ino       != stats[i].ino       or
				    stats[0].dev_minor != stats[i].dev_minor or
				    stats[0].dev_major != stats[i].dev_major)
				link = false;
			}
	}
	if (link) return .{ .link = kind };

	// note: try using comptime optionals?
	const dir0 = if (Short) input.dirs[0] else input[0].dir;
	const name0 = if (Short) input.name else input[0].name;
	switch (kind) {

		.file => {
			i = 1;
			while (i < len) : (i += 1) {
				if (stats[0].size != stats[i].size) return .{ .different = kind };
			}
			const size = stats[0].size;
			if (size == 0) return .{ .same = kind };
			const default_bufsiz = 128 * 1024;
			const bufsiz: usize = if (size > default_bufsiz) blk: {
				var b: usize = stats[0].blksize;
				while (i < len) : (i += 1) {
					if (stats[i].blksize > b) b = stats[i].blksize;
				}
				break :blk if (b > default_bufsiz) b else default_bufsiz;
			} else size;

			// note: try using 1 allocation and 2 slices
			const buf0: []u8 = try self.alloc.alloc(u8, bufsiz);
			defer self.alloc.free(buf0);
			const buf: []u8 = try self.alloc.alloc(u8, bufsiz);
			defer self.alloc.free(buf);

			const file0 = dir0.openFile(self.io, name0, .{}) catch |err| return .{ .err = .{ err, 0 } };
			defer file0.close(self.io);
			i = 1;
			var file: Io.File = undefined;
			var eos = false;
			while (i < len) : (i += 1) {
				const dir = if (Short) input.dirs[i] else input[i].dir;
				const name = if (Short) input.name else input[i].name;
				file = dir.openFile(self.io, name, .{}) catch |err| return .{ .err = .{ err, i } };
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
			_ = try dir0.readLink(self.io, name0, buf0);
			while (i < len) : (i += 1) {
				if (Short) _ = try input.dirs[0].readLink(self.io, input.name, buf)
				else _ = try input[i].dir.readLink(self.io, input[i].name, buf);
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



/// T must be TypeOf array or slice of []const u8. Use the actual value in `init()`.
/// I think zig is not smart enough to let me use runtime anytype here.
pub fn TrunkIterator(comptime T: type) type {
	const T_info = @typeInfo(T);
	const is_array = isArray(T_info);
	if (std.meta.Elem(T) != []const u8) @compileError("Must be array or slice of []const u8.");

	return struct {
		// cmp object used.
		cmp: Cmp,
		/// stack representing directory tree. first item is used for iteration.
		levels: std.ArrayList(Level),
		/// pointer to levels.last().
		current: *Level,
		/// compare() result from last call to next().
		result: Result = .unknown,

		const Self = @This();
		// the entire reason this is generic:
		const Branches = if (is_array) [T_info.array.len]Io.Dir else []Io.Dir;
		const Level = struct {
			iter: Io.Dir.Iterator,
			branches: Branches,
			name_buf: [Io.Dir.max_name_bytes]u8 = undefined, // this gets large for windows.
			name_len: u16 = 0,

			pub fn name(self: *const @This()) []const u8 {
				return self.name_buf[0..self.name_len];
			}
		};

		/// Run deinit() when done.
		pub fn init(cmp: Cmp, paths: T) !Self {
			const dirs = try createDirs(cmp, paths);
			var levels = try std.ArrayList(Level).initCapacity(cmp.alloc, 1);
			levels.appendAssumeCapacity(dirs);
			return Self {
				.cmp = cmp,
				.levels = levels,
				.current = &levels.items[0],
			};
		}

		/// Frees resources.
		pub fn deinit(self: *Self) void {
			for (self.levels.items) |dirs| {
				for (dirs.branches) |dir| {
					dir.close(self.cmp.io);
				}
				if (!is_array) self.cmp.alloc.free(dirs.branches);
			}
			self.levels.deinit(self.cmp.alloc);
		}

		fn createDirs(cmp: Cmp, input: anytype) !Level {
			var branches: Branches = undefined;
			var i: usize = 1;
			if (@TypeOf(input) == *Level) {
				const dir = @as(*Level, input);
				const trunk_name = dir.name();
				if (!is_array) branches = try cmp.alloc.alloc(Io.Dir, dir.branches.len);
				// errdefer if (!is_array) cmp.alloc.free(branches);
				const trunk = try dir.branches[0].openDir(cmp.io, trunk_name, .{
					.follow_symlinks = false,
					.iterate = true
				});
				branches[0] = trunk;
				while (i < dir.branches.len) : (i += 1) {
					branches[i] = try dir.branches[i].openDir(cmp.io, trunk_name, .{
						.follow_symlinks = false
					});
				}
			}
			else if (std.meta.Elem(@TypeOf(input)) == []const u8) {
				const cwd = Io.Dir.cwd();
				// todo: option to make trunk the dir with smallest st_size.
				if (!is_array) branches = try cmp.alloc.alloc(Io.Dir, input.len);
				errdefer if (!is_array) cmp.alloc.free(branches);
				const trunk = try cwd.openDir(cmp.io, input[0], .{
					.follow_symlinks = false,
					.iterate = true
				});
				branches[0] = trunk;
				while (i < input.len) : (i += 1) {
					branches[i] = try cwd.openDir(cmp.io, input[i], .{
						.follow_symlinks = false
					});
				}
			}
			else @compileError("you are so dumb");

			return Level {
				.iter = branches[0].iterate(),
				.branches = branches,
			};
		}

		/// Returns current name. Unsafe.
		pub fn name(self: Self) []const u8 {
			return self.current.name();
		}

		// Allocates current full path name. Must be freed by caller.
		pub fn fullName(self: Self, alloc: std.mem.Allocator) ![]const u8 {
			var list = try std.ArrayList([]const u8).initCapacity(alloc, self.levels.items.len);
			defer list.deinit(alloc);
			for (self.levels.items) |*dir| {
				list.appendAssumeCapacity(dir.name());
			}
			return try std.fs.path.join(alloc, list.items);
		}

		pub fn next(self: *Self) !?void {
			if (self.result == .incomparable and self.result.incomparable == .directory) {
				errdefer self.result = .unknown;
				const dir = try createDirs(self.cmp, self.current);
				self.current = try self.levels.addOne(self.cmp.alloc);
				self.current.* = dir;
			}

			var dentry: Io.Dir.Entry = undefined;
			while (true) {
				// iterate current dir!
				self.current = self.levels.lastPtr() orelse return null;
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
			self.current.name_len = @intCast(dentry.name.len);
			@memcpy(self.current.name_buf[0..dentry.name.len], dentry.name);

			const out = .{
				.name = self.name(),
				.dirs = self.current.branches,
			};
			self.result = try self.cmp.compare(out);
		}

		fn dirsRemove(self: *Self) void {
			for (self.current.branches) |dir| dir.close(self.cmp.io);
			if (!is_array) self.cmp.alloc.free(self.current.branches);
			_ = self.levels.pop().?;
		}
	};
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
		fn (iter: anytype) anyerror!void
		else if (@typeInfo(dataType) == .pointer)
			fn (iter: anytype, data: dataType) anyerror!void
			else
			@compileError("data must be void or pointer.");
	if (funcType != Func) @compileError("func parameters or data is wrong.");

	const arr = [_][]const u8{ trunk, branch };
	var iter = try TrunkIterator(@TypeOf(arr)).init(.{.alloc = alloc, .io = io}, arr);
	defer iter.deinit();
	while (true) {
		try iter.next() orelse break;
		try if (dataType == void) func(&iter) else func(&iter, data);
	}
}
