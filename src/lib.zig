const std = @import("std");
const Io = std.Io;
const c = std.c;
const linux = std.os.linux;
const log = std.log;
const print = std.debug.print;

const Kind = Io.File.Kind;
const statxKind = Io.Threaded.statxKind;

// ponder exposing file type
/// Possible comparison results for files.
pub const CmpEql = enum {
	/// File content (or function) is the same.
	same,
	/// File content differs.
	different,
	/// File type differs.
	diffkind,
	/// Files link to the same inode.
	link,
	/// Files can't be compared (directories, FIFOs, sockets).
	incomparable,
	/// Specific to linux procfs.
	magic,
	/// Unknown file, can't compare.
	unknown,
};

pub const CmpResult = union(CmpEql) {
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
	/// Unknown file, can't compare.
	unknown,
};

/// Type for comparing files with each other to determine equality.
pub const Cmp = struct {
	io: Io,
	alloc: std.mem.Allocator,

	pub fn compareMirror(self: Cmp, trunk_path: Io.Dir, branch_path: Io.Dir, file_path: []const u8)
	anyerror!CmpResult {
		return self.compare(branch_path, trunk_path, file_path, file_path);
	}

	pub fn compare(self: Cmp, dir1: Io.Dir, dir2: Io.Dir, name1: []const u8, name2: []const u8)
	anyerror!CmpResult {
		const stat1: linux.Statx = try statx(dir1, name1);
		const stat2: linux.Statx = try statx(dir2, name2);
	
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
				return if (try self.cmpData(file1, file2, bufsiz))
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
			.directory,
			.named_pipe,
			.unix_domain_socket => {
				return .{ .incomparable = kind };
			},
			else => return .unknown
		}
	}

	pub fn compareSingle(alloc: std.mem.Allocator, io: Io, name1: []const u8, name2: []const u8) !CmpResult {
		const cwd = Io.Dir.cwd();
		const cmp: Cmp = .{ .alloc = alloc, .io = io };
		return cmp.compare(cwd, cwd, name1, name2);
	}

	/// True if equal, false if not equal
	fn cmpData(cmp: Cmp, file1: Io.File, file2: Io.File, buf_size: usize) !bool {
		const buf1: []u8 = try cmp.alloc.alloc(u8, buf_size);
		defer cmp.alloc.free(buf1);
		const buf2: []u8 = try cmp.alloc.alloc(u8, buf_size);
		defer cmp.alloc.free(buf2);

		var eos = false;
		while (!eos) {
			readStreamingAll(file1, cmp.io, buf1) catch |err| {
				if (err != Io.File.ReadStreamingError.EndOfStream) return err;
				eos = true;
			};
			readStreamingAll(file2, cmp.io, buf2) catch |err| {
				if (err != Io.File.ReadStreamingError.EndOfStream) return err;
				eos = true;
			};
			if (!std.mem.eql(u8, buf1, buf2)) return false;
		}
		return true;
	}
};

pub const CmpTree = struct {
};

// pub fn compareTree(cmp: Cmp, name1: []const u8, name2: []const u8) !CmpTree {
	// const cwd = Io.Dir.cwd();
// }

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
		// .TYPE = true, // doesn't work??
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

