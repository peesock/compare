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
const Allocator = std.mem.Allocator;

pub const FileError = Io.Dir.StatFileError || Io.Dir.AccessError || Io.File.ReadStreamingError;

// todo:
// add .directory back
// optimize allocators for compare() and friends
// maybe optimize for d_ino and d_type in compare()
// close and reopen files upon changing hiearchies for resource usage?
// make compatible with other unix-likes
// docs
// other notes i spread around in the code,,,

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

/// Compare number of files given slice of parent directories and slice of filenames.
/// Asserts that input.len >= 2.
/// `input` takes the following forms:
/// - [] or [_] of struct {
///     name: []const u8,
///     dir: Io.Dir
/// },
/// - struct {
///     name: []const u8,
///     dirs: []Io.Dir or [_]Io.Dir
/// },
/// - struct {
///     dir: Io.Dir,
///     names: [][]const u8 or [_][]const u8
/// }.
pub fn compare(alloc: Allocator, io: Io, input: anytype) !Result {
	const in_type: enum { full, name, dir } = comptime blk: {
		var Type = @TypeOf(input);
		if (@typeInfo(Type) == .@"struct") {
			if (utils.hasField(Type, "name")      and
			    @TypeOf(input.name) == []const u8 and
			    utils.hasField(Type, "dirs")      and
			    std.meta.Elem(@TypeOf(input.dirs)) == Io.Dir) break :blk .name
			else
			if (utils.hasField(Type, "dir")   and
			    @TypeOf(input.dir) == Io.Dir  and
			    utils.hasField(Type, "names") and
			    std.meta.Elem(@TypeOf(input.names)) == []const u8) break :blk .dir;
		}
		else {
			Type = std.meta.Elem(Type);
			if (utils.hasField(Type, "name")      and
			    @TypeOf(input.name) == []const u8 and
			    utils.hasField(Type, "dir")       and
			    @TypeOf(input.dir) == Io.Dir) break :blk .full;
		}
		@compileError("Wrong type.");
	};
	
	const list = switch (in_type) {
		.full => input,
		.dir => input.names,
		.name => input.dirs
	};
	const len = list.len;
	std.debug.assert(len >= 2);

	// note: benchmark this for allocation with arrays.
	const stats: []linux.Statx = try alloc.alloc(linux.Statx, len);
	defer alloc.free(stats);
	for (list, 0..) |item, i| {
		stats[i] = switch (in_type) {
			.full => utils.statx(item.dir, item.name),
			.dir => utils.statx(input.dir, item),
			.name => utils.statx(item, input.name),
		} catch |err| return .{ .err = .{ err, i } };
	}
	const kinds: []Kind = try alloc.alloc(Kind, len);
	defer alloc.free(kinds);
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

	const Local = struct {
		fn getDir(index: usize, in: anytype) Io.Dir {
			return switch (in_type) {
				.full => in[index].dir,
				.dir => in.dir,
				.name => in.dirs[index],
			};
		}
		fn getName(index: usize, in: anytype) []const u8 {
			return switch (in_type) {
				.full => in[index].name,
				.dir => in.names[index],
				.name => in.name,
			};
		}
	};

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
			const buf0: []u8 = try alloc.alloc(u8, bufsiz);
			defer alloc.free(buf0);
			const buf: []u8 = try alloc.alloc(u8, bufsiz);
			defer alloc.free(buf);

			const file0 = Local.getDir(0, input).openFile(io, Local.getName(0, input), .{}) catch |err| return .{ .err = .{ err, 0 } };
			defer file0.close(io);
			i = 1;
			var file: Io.File = undefined;
			var eos = false;
			while (i < len) : (i += 1) {
				const dir = Local.getDir(i, input);
				const name = Local.getName(i, input);
				file = dir.openFile(io, name, .{}) catch |err| return .{ .err = .{ err, i } };
				defer file.close(io);
				eos = false;
				while (!eos) {
					utils.readStreamingAll(file0, io, buf0) catch |err| {
						if (err != Io.File.ReadStreamingError.EndOfStream) return .{ .err = .{ err, 0 } };
						eos = true;
					};
					utils.readStreamingAll(file, io, buf) catch |err| {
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
			const buf0 = try alloc.alloc(u8, size);
			defer alloc.free(buf0);
			const buf = try alloc.alloc(u8, size);
			defer alloc.free(buf);

			i = 1;
			_ = try Local.getDir(0, input).readLink(io, Local.getName(0, input), buf0);
			while (i < len) : (i += 1) {
				_ = try Local.getDir(i, input).readLink(io, Local.getName(i, input), buf);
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
	const is_array = utils.isArray(T_info);
	if (std.meta.Elem(T) != []const u8) @compileError("Must be array or slice of []const u8.");

	return struct {
		alloc: Allocator,
		io: Io,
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
		pub fn init(alloc: Allocator, io: Io, paths: T) !Self {
			const dirs = try createDirs(alloc, io, paths);
			var levels = try std.ArrayList(Level).initCapacity(alloc, 1);
			levels.appendAssumeCapacity(dirs);
			return Self {
				.alloc = alloc,
				.io = io,
				.levels = levels,
				.current = &levels.items[0],
			};
		}

		/// Frees resources.
		pub fn deinit(self: *Self) void {
			for (self.levels.items) |dirs| {
				for (dirs.branches) |dir| {
					dir.close(self.io);
				}
				if (!is_array) self.alloc.free(dirs.branches);
			}
			self.levels.deinit(self.alloc);
		}

		fn createDirs(alloc: Allocator, io: Io, input: anytype) !Level {
			var branches: Branches = undefined;
			var i: usize = 1;
			if (@TypeOf(input) == *Level) {
				const dir = @as(*Level, input);
				const trunk_name = dir.name();
				if (!is_array) branches = try alloc.alloc(Io.Dir, dir.branches.len);
				errdefer if (!is_array) alloc.free(branches);
				const trunk = try dir.branches[0].openDir(io, trunk_name, .{
					.follow_symlinks = false,
					.iterate = true
				});
				branches[0] = trunk;
				while (i < dir.branches.len) : (i += 1) {
					branches[i] = try dir.branches[i].openDir(io, trunk_name, .{
						.follow_symlinks = false
					});
				}
			}
			else if (std.meta.Elem(@TypeOf(input)) == []const u8) {
				const cwd = Io.Dir.cwd();
				// todo: option to make trunk the dir with smallest st_size.
				if (!is_array) branches = try alloc.alloc(Io.Dir, input.len);
				errdefer if (!is_array) alloc.free(branches);
				const trunk = try cwd.openDir(io, input[0], .{
					.follow_symlinks = false,
					.iterate = true
				});
				branches[0] = trunk;
				while (i < input.len) : (i += 1) {
					branches[i] = try cwd.openDir(io, input[i], .{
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
		pub fn fullName(self: Self, alloc: Allocator) ![]const u8 {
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
				const dir = try createDirs(self.alloc, self.io, self.current);
				self.current = try self.levels.addOne(self.alloc);
				self.current.* = dir;
			}

			var dentry: Io.Dir.Entry = undefined;
			while (true) {
				// iterate current dir!
				self.current = self.levels.lastPtr() orelse return null;
				dentry = self.current.iter.next(self.io) catch |err| {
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
			self.result = try compare(self.alloc, self.io, out);
		}

		fn dirsRemove(self: *Self) void {
			for (self.current.branches) |dir| dir.close(self.io);
			if (!is_array) self.alloc.free(self.current.branches);
			_ = self.levels.pop().?;
		}
	};
}

/// Create TrunkIterator and iterate through it with `func` and `data` all at once.
/// `func` needs the following signature: `fn (iter: *TrunkIterator, data: anytype) anyerror!void`.
/// `data` parameter can be excluded.
/// `data` is a pointer of any type, or void.
pub fn iterateAll (alloc: Allocator, io: Io, paths: anytype, comptime func: anytype, data: anytype) anyerror!void {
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

	var iter = try TrunkIterator(@TypeOf(paths)).init(alloc, io, paths);
	defer iter.deinit();
	while (true) {
		try iter.next() orelse break;
		try if (dataType == void) func(&iter) else func(&iter, data);
	}
}
