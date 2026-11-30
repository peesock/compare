//! Type for comparing files with each other to determine equality.
const std = @import("std");
const utils = @import("utils.zig");
const Io = std.Io;
const linux = std.os.linux;
const log = std.log;
const print = std.debug.print;

const Kind = Io.File.Kind;
const statxKind = Io.Threaded.statxKind;
const Allocator = std.mem.Allocator;

pub const FileError = Io.Dir.StatFileError || Io.Dir.AccessError || Io.File.ReadStreamingError;

// todo:
// optimize allocators for compare() and friends
// maybe optimize for d_ino and d_type in compare()
// close and reopen files upon changing hiearchies for resource usage?
// make compatible with other unix-likes
// docs
// other notes i spread around in the code,,,
// tests for bad permissions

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
	/// Files can't be compared (FIFOs, sockets, unknown files).
	incomparable: Kind,
	/// Files are directories.
	directory,
	/// A file operation returned an error.
	err: struct { FileError, usize },
};
pub const ResultTag = enum {
	same,
	different,
	diffkind,
	link,
	incomparable,
	directory,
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
	const stats = try alloc.alloc(utils.BufType, len);
	defer alloc.free(stats);
	for (list, 0..) |item, i| {
		stats[i] = switch (in_type) {
			.full => utils.stat(item.dir, item.name),
			.dir => utils.stat(input.dir, item),
			.name => utils.stat(item, input.name),
		} catch |err| return .{ .err = .{ err, i } };
	}
	const kinds = try alloc.alloc(Kind, len);
	defer alloc.free(kinds);
	for (stats, 0..) |stat, i| {
		kinds[i] = statxKind(@intCast(stat.mode));
	}
	var i: usize = 1;
	var link = true;
	const kind = kinds[0];
	while (i < len) : (i += 1) {
			if (kind != kinds[i]) return .diffkind;
			if (link) {
				if (utils.BufType == std.c.Stat) {
					if (stats[0].ino != stats[i].ino or
					    stats[0].dev != stats[i].dev)
					link = false;
				}
				else {
					if (stats[0].ino       != stats[i].ino       or
					    stats[0].dev_minor != stats[i].dev_minor or
					    stats[0].dev_major != stats[i].dev_major)
					link = false;
				}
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
			const size: usize = @intCast(stats[0].size);
			if (size == 0) return .{ .same = kind };
			const default_bufsiz = 128 * 1024;
			const bufsiz: usize = if (size > default_bufsiz) blk: {
				var b: usize = @intCast(stats[0].blksize);
				while (i < len) : (i += 1) {
					if (stats[i].blksize > b) b = @intCast(stats[i].blksize);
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
			const size: usize = @intCast(stats[0].size);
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
				if (utils.BufType == std.c.Stat) {
					if (stats[0].rdev != stats[i].rdev)
						return .{ .different = kind };
				} else {
					if (stats[0].rdev_minor != stats[i].rdev_minor or stats[0].rdev_major != stats[i].rdev_major)
						return .{ .different = kind };
				}
			}
			return .{ .same = kind };
		},
		.directory => return .directory,
		else => return .{ .incomparable = kind }
	}
}


pub const TrunkOpts = struct {
	/// store names for each directory in iterator.
	use_names: bool = false,
	/// directory results will be deferred until they end, implies use_names.
	dirs_emit_on_exit: bool = false
};

// I think zig is not smart enough to let me use runtime anytype here.
/// T must be TypeOf array or slice of []const u8. Use the actual value in `init()`.
pub fn TrunkIterator(comptime T: type, comptime Opts: TrunkOpts) type {
	const opts: TrunkOpts = comptime blk: {
		var opts = Opts;
		if (opts.dirs_emit_on_exit) opts.use_names = true;
		break :blk opts;
	};
	comptime var T_coerced = T;
	const T_info = @typeInfo(T);
	const is_array = utils.isArray(T_info) orelse blk: {
		if (T_info == .pointer) {
			const info = @typeInfo(T_info.pointer.child);
			if (info == .@"struct" and info.@"struct".is_tuple) {
				// equivalent type is a slice:
				T_coerced = []const []const u8;
				break :blk false;
			}
		}
		if (T_info == .@"struct" and T_info.@"struct".is_tuple) {
			// equivalent type is an array:
			T_coerced = [T_info.@"struct".field_names.len][]const u8;
			break :blk true;
		}
		@compileError("wrong type");
	};
	if (std.meta.Elem(T_coerced) != []const u8) @compileError("Must be array or slice of []const u8.");

	return struct {
		alloc: Allocator,
		io: Io,
		levels: std.ArrayList(Level),
		current: *Level = undefined,
		info: enum { normal, dir, dir_err, dir_emit } = .normal,
		dentry: Io.Dir.Entry = undefined,

		const Self = @This();
		const Level = struct {
			iter: Io.Dir.Iterator,
			branches: Branches,
			name: if (opts.use_names) Name else void,
		};
		pub const Branches = if (is_array) [@typeInfo(T_coerced).array.len]Io.Dir else []Io.Dir;

		const Name = struct {
			name_buf: [Io.Dir.max_name_bytes]u8 = undefined, // this gets large for windows.
			name_len: u16 = 0,

			pub fn slice(self: *const @This()) []const u8 {
				return self.name_buf[0..self.name_len];
			}
			pub fn set(self: *@This(), string: []const u8) void {
				self.name_len = @intCast(string.len);
				@memcpy(self.name_buf[0..string.len], string);
			}
		};

		/// Run deinit() when done.
		pub fn init(alloc: Allocator, io: Io, paths: T_coerced) !Self {
			const level = try createLevel(alloc, io, paths);
			var levels = try std.ArrayList(Level).initCapacity(alloc, 1);
			levels.appendAssumeCapacity(level);
			return Self {
				.alloc = alloc,
				.io = io,
				.levels = levels,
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

		/// Output of next().
		pub const Item = struct {
			result: Result,
			name: []const u8,
			dirfds: Branches,
		};

		pub fn next(self: *Self) !?Item {
			self.current = self.levels.lastPtr() orelse return null;
			outer: while (true) {
				switch (self.info) {
					.dir => {
						errdefer self.info = .normal;
						const level = try createLevel(self.alloc, self.io, .{self.current, self.dentry.name});
						if (opts.use_names) {
							self.current.name.set(self.dentry.name);
						}
						const ptr = try self.levels.addOne(self.alloc);
						ptr.* = level;
						self.current = ptr;
					},
					.dir_err => {
						if (opts.dirs_emit_on_exit) {
							self.info = .normal;
							return self.emitDir();
						}
					},
					else => {}
				}
				while (true) {
					// iterate current dir!
					self.dentry = self.current.iter.next(self.io) catch |err| {
						// error, end dir
						self.info = .dir_err;
						self.dirsRemove();
						return err;
					} orelse {
						// normal end of dir
						self.dirsRemove();
						self.current = self.levels.lastPtr() orelse return null;
						if (opts.dirs_emit_on_exit) {
							return self.emitDir();
						}
						continue;
					};
					break;
				}

				const result = try compare(self.alloc, self.io, .{
					.name = self.dentry.name,
					.dirs = self.current.branches,
				});
				if (result == .directory) {
					self.info = .dir;
					if (opts.dirs_emit_on_exit) continue :outer;
				}
				else self.info = .normal;
				return .{
					.result = result,
					.name = self.dentry.name,
					.dirfds = self.current.branches,
				};
			}
		}

		/// Allocates current full path name. Must be freed by caller.
		pub fn fullName(self: Self, alloc: Allocator) ![]const u8 {
			const list: [][]const u8 = try alloc.alloc([]const u8, self.levels.items.len);
			defer alloc.free(list);
			const levels = self.levels.items;
			const last = levels.len-1;
			if (last > 0) {
				var i: usize = 0;
				while (i < last) : (i += 1) {
					list[i] = levels[i].name.slice();
				}
			}
			list[last] = if (self.info == .dir_emit)
				levels[last].name.slice()
			else
				self.dentry.name;
			return try std.fs.path.join(alloc, list);
		}

		fn emitDir(self: *Self) Item {
			self.info = .dir_emit;
			return .{
				.name = self.current.name.slice(),
				.dirfds = self.current.branches,
				.result = .directory,
			};
		}

		fn dirsRemove(self: *Self) void {
			for (self.current.branches) |dir| dir.close(self.io);
			if (!is_array) self.alloc.free(self.current.branches);
			_ = self.levels.pop().?;
		}

		fn createLevel(alloc: Allocator, io: Io, input: anytype) !Level {
			var branches: Branches = undefined;
			var i: usize = 1;
			if (@typeInfo(@TypeOf(input)) == .@"struct") { // tuple
				const level: *Level, const trunk_name: []const u8 = input;
				if (!is_array) branches = try alloc.alloc(Io.Dir, level.branches.len);
				errdefer if (!is_array) alloc.free(branches);
				const trunk = try level.branches[0].openDir(io, trunk_name, .{
					.follow_symlinks = false,
					.iterate = true
				});
				branches[0] = trunk;
				while (i < level.branches.len) : (i += 1) {
					branches[i] = try level.branches[i].openDir(io, trunk_name, .{
						.follow_symlinks = false
					});
				}
			}
			else { // [][]const u8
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
			return Level {
				.iter = branches[0].iterate(),
				.branches = branches,
				.name = if (opts.use_names) .{} else {}
			};
		}
	};
}
