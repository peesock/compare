//! Type for comparing files with each other to determine equality.
const std = @import("std");
const utils = @import("utils.zig");
const Io = std.Io;
const linux = std.os.linux;
const print = std.debug.print;

const Kind = Io.File.Kind;
const statxKind = Io.Threaded.statxKind;
const Allocator = std.mem.Allocator;

pub const FileError = Io.Dir.StatFileError || Io.Dir.AccessError || Io.File.ReadStreamingError;

// todo:
// optimize allocators for compare() and friends
// maybe optimize for d_ino and d_type in compare()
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

/// Creates generic type required for compare functions
fn Input(input: anytype) InputType(@TypeOf(input)) {
	const T = InputType(@TypeOf(input));
	return T { .input = T.makeSubType(input) };
}

fn InputType(input_type: type) type {
	const Simple = enum { full, name, dir };
	comptime var array_len: comptime_int = undefined;
	const intype = utils.unpoint(input_type);
	const info = @typeInfo(intype);
	const simple: Simple, const Coerced: type = comptime blk: {
		if (info == .@"struct") {
			if (utils.hasField(intype, "name") and
			    utils.hasField(intype, "dirs")) {
				const i = std.meta.fieldIndex(intype, "dirs").?;
				const t = utils.unpoint(info.@"struct".field_types[i]);
				array_len = utils.arrayLen(t) orelse @compileError("wrong type");
				break :blk .{ .name, struct {
					name: []const u8,
					dirs: if (array_len > 0) [array_len]Io.Dir else []Io.Dir,
				}};
			}
			else
			if (utils.hasField(intype, "dir")  and
			    utils.hasField(intype, "names")) {
				const i = std.meta.fieldIndex(intype, "names").?;
				const t = utils.unpoint(info.@"struct".field_types[i]);
				array_len = utils.arrayLen(t) orelse @compileError("wrong type");
				break :blk .{ .dir, struct {
					names: if (array_len > 0) [array_len][]const u8 else []const []const u8,
					dir: Io.Dir
				}};
			}
		}
		else {
			array_len = utils.arrayLen(intype) orelse @compileError("wrong type");
			const child = utils.Elem(intype);
			const Struct = struct {
				name: []const u8,
				dir: Io.Dir
			};
			if (utils.hasField(child, "name") and
			    utils.hasField(child, "dir")) break :blk .{ .full,
				if (array_len > 0) [array_len]Struct else []Struct
			};
		}
		@compileError("Wrong type.");
	};


	return struct {
		input: SubType,

		pub const Self = @This();
		pub const SubType: type = Coerced;
		pub const SubTypeEnum: Simple = simple;
		pub const Int: type = if (array_len > 0) comptime_int else usize;
		pub const len: comptime_int = array_len;
		pub const array: bool = array_len > 0;

		fn makeSubType(input: anytype) SubType {
			switch (simple) {
				.full => {
					unreachable; // TODO
				},
				.dir => {
					const t = @TypeOf(input.names);
					const pointer = comptime utils.isPointer(t);
					return .{
						.dir = input.dir,
						.names = if (pointer) input.names.* else input.names,
					};
				},
				.name => return .{
					.name = input.name,
					.dirs = input.dirs,
				},
			}
		}

		fn getLen(self: Self) usize {
			return switch (simple) {
				.full => self.input.len,
				.dir => self.input.names.len,
				.name => self.input.dirs.len
			};
		}

		fn getDir(self: Self, index: anytype) Io.Dir {
			return switch (simple) {
				.full => self.input[index].dir,
				.dir => self.input.dir,
				.name => self.input.dirs[index],
			};
		}

		fn getName(self: Self, index: anytype) []const u8 {
			return switch (simple) {
				.full => self.input[index].name,
				.dir => self.input.names[index],
				.name => self.input.name,
			};
		}
	};
}

/// Compare number of files given slice of parent directories and slice of filenames.
/// Asserts that input.len >= 2.
/// `input` takes the following forms:
/// - [] struct or [_] struct {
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
	// const typer = InputType(@TypeOf(input1));
	const in = Input(input);
	const In = @TypeOf(in);
	const len = if (In.array) In.len else in.getLen();
	std.debug.assert(len >= 2);

	// note: benchmark this for allocation with arrays.
	const stats = try alloc.alloc(utils.StatBufType, len);
	defer alloc.free(stats);
	for (0..len) |i| {
		stats[i] = utils.stat(in.getDir(i), in.getName(i)) catch |err| {
			return .{ .err = .{ err, i } };
		};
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
				if (utils.StatBufType == std.c.Stat) {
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

			const file0 = in.getDir(0).openFile(io, in.getName(0), .{}) catch |err| return .{ .err = .{ err, 0 } };
			defer file0.close(io);
			i = 1;
			var file: Io.File = undefined;
			var eos = false;
			while (i < len) : (i += 1) {
				const dir = in.getDir(i);
				const name = in.getName(i);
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
			_ = try in.getDir(0).readLink(io, in.getName(0), buf0);
			while (i < len) : (i += 1) {
				_ = try in.getDir(i).readLink(io, in.getName(i), buf);
				if (!std.mem.eql(u8, buf0, buf)) return .{ .different = kind };
			}
			return .{ .same = kind };

		},
		.block_device,
		.character_device => {
			i = 1;
			while (i < len) : (i += 1) {
				if (utils.StatBufType == std.c.Stat) {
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
	store_names: bool = false,
	/// directory results will be deferred until they end, implies use_names.
	dirs_emit_on_exit: bool = false
};

// I think zig is not smart enough to let me use runtime anytype here.
/// T must be same type as Compare()'s input.
pub fn TrunkIterator(T: type, comptime Opts: TrunkOpts) type {
	const using_names = if (Opts.dirs_emit_on_exit or Opts.store_names) true else false;

	const In = comptime InputType(T);

	return struct {
		alloc: Allocator,
		io: Io,
		levels: std.ArrayList(Level),
		current: *Level,
		info: enum { iterate, dir_enter, dir_exit, dir_remove } = .iterate,
		dentry: Io.Dir.Entry = undefined,
		dirsbuf: if (using_names) std.ArrayList(u8) else void,

		const Self = @This();
		const Level = struct {
			iter: Io.Dir.Iterator,
			branches: Branches,
			start: if (using_names) usize else void,
		};
		pub const Branches = if (In.array) [In.len]Io.Dir else []Io.Dir;

		/// Run deinit() when done.
		pub fn init(alloc: Allocator, io: Io, input: anytype) !Self {
			// todo: option to make trunk the dir with smallest st_size.
			const in = Input(input);
			const len = if (In.array) In.len else in.getLen();
			var branches: Branches = if (In.array) undefined else try alloc.alloc(Io.Dir, len);
			errdefer if (!In.array) alloc.free(branches);
			branches[0] = try in.getDir(0).openDir(io, in.getName(0), .{
				.follow_symlinks = false,
				.iterate = true
			});
			for (1..len) |i| {
				branches[i] = try in.getDir(i).openDir(io, in.getName(i), .{
					.follow_symlinks = false
				});
			}
			const level = Level {
				.iter = branches[0].iterate(),
				.branches = branches,
				.start = if (using_names) 0 else {},
			};
			var levels = try std.ArrayList(Level).initCapacity(alloc, 1);
			levels.appendAssumeCapacity(level);
			const pathbuf = if (using_names) try std.ArrayList(u8).initCapacity(alloc, 256) else {};
			return Self {
				.alloc = alloc,
				.io = io,
				.levels = levels,
				.current = &levels.items[0],
				.dirsbuf = if (using_names) pathbuf else {},
			};
		}

		/// Frees resources.
		pub fn deinit(self: *Self) void {
			for (self.levels.items) |dirs| {
				for (dirs.branches) |dir| {
					dir.close(self.io);
				}
				if (!In.array) self.alloc.free(dirs.branches);
			}
			self.levels.deinit(self.alloc);
			if (using_names) self.dirsbuf.deinit(self.alloc);
		}

		pub fn next(self: *Self) !?Result {
			sw: switch (self.info) {
				.iterate => {
					// iterate current dir!
					self.dentry = self.current.iter.next(self.io) catch |err| {
						self.info = .dir_exit;
						return err;
					} orelse {
						continue :sw .dir_exit;
					};

					errdefer self.info = .iterate;
					const result = try compare(self.alloc, self.io, .{
						.name = self.dentry.name,
						.dirs = self.current.branches,
					});
					if (result == .directory) {
						if (Opts.dirs_emit_on_exit) continue :sw .dir_enter
						else self.info = .dir_enter;
					}
					return result;
				},

				.dir_exit => {
					if (self.levels.items.len == 1) return null;
					if (Opts.dirs_emit_on_exit) {
						self.dentry.name = self.dirsbuf.items[self.current.start .. self.dirsbuf.items.len-1];
						self.dirsbuf.items = self.dirsbuf.items[0..self.current.start];
						self.info = .dir_remove;
						return .directory;
					}

					continue :sw .dir_remove;
				},
				
				.dir_remove => {
					self.info = .iterate;
					for (self.current.branches) |dir| dir.close(self.io);
					if (!In.array) self.alloc.free(self.current.branches);
					if (using_names) {
						self.dirsbuf.shrinkRetainingCapacity(self.current.start);
					}
					const len = self.levels.items.len;
					self.levels.shrinkRetainingCapacity(len-1);
					self.current = &self.levels.items[len-2];
					continue :sw .iterate;
				},

				.dir_enter => {
					errdefer if (Opts.dirs_emit_on_exit) { self.info = .iterate; };
					if (!Opts.dirs_emit_on_exit) self.info = .iterate;

					const new_start = if (using_names) self.dirsbuf.items.len else {};
					if (using_names) {
						const slice = try self.dirsbuf.addManyAsSlice(self.alloc, self.dentry.name.len + 1);
						@memcpy(slice[0..self.dentry.name.len], self.dentry.name);
						slice[self.dentry.name.len] = std.fs.path.sep;
					}

					const branches = try self.createBranches();
					const ptr = try self.levels.addOne(self.alloc);

					ptr.* = Level {
						.iter = branches[0].iterate(),
						.branches = branches,
						.start = new_start
					};
					self.current = ptr;

					continue :sw .iterate;
				},
			}

		}

		/// Get current result's file name. Probably expires after next call to next().
		pub fn nameFile(self: Self) []const u8 {
			return self.dentry.name;
		}

		pub fn nameDir(self: Self) []const u8 {
			if (self.dirsbuf.items.len == 0) return self.dirsbuf.items;
			return self.dirsbuf.items[0..self.dirsbuf.items.len-1];
		}

		pub fn nameFull(self: *Self) ![]const u8 {
			const file = self.nameFile();
			try self.dirsbuf.ensureUnusedCapacity(self.alloc, file.len);
			const ptr: [*]u8 = self.dirsbuf.items.ptr;
			@memmove(ptr[self.dirsbuf.items.len..][0..file.len], file);
			return ptr[0.. self.dirsbuf.items.len + file.len];
		}

		fn createBranches(self: *Self) !Branches {
			var branches: Branches = if (!In.array) try self.alloc.alloc(Io.Dir, self.current.branches.len) else undefined;
			errdefer if (!In.array) self.alloc.free(branches);
			const trunk = try self.current.branches[0].openDir(self.io, self.dentry.name, .{
				.follow_symlinks = false,
				.iterate = true
			});
			branches[0] = trunk;
			var i: usize = 1;
			while (i < self.current.branches.len) : (i += 1) {
				branches[i] = try self.current.branches[i].openDir(self.io, self.dentry.name, .{
					.follow_symlinks = false
				});
			}
			return branches;

		}
	};
}
