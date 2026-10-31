const std = @import("std");
const Io = std.Io;
const c = std.c;
const linux = std.os.linux;
const log = std.log;
const print = std.debug.print;

// ponder exposing file type
/// Possible comparison results for files.
pub const CmpResult = enum {
	/// File content (or function) is the same.
	same,
	/// File content or type differs.
	different,
	/// Files link to the same inode.
	link,
	/// Files are directories.
	directory,
	/// Files can't be compared (FIFOs, sockets).
	incomparable,
	/// Specific to linux procfs.
	magic,
};

/// Type for comparing files with each other to determine equality.
pub const Cmp = struct {
	io: Io,
	alloc: std.mem.Allocator,

	pub fn compare(self: Cmp, dir1: Io.Dir, dir2: Io.Dir, name1: []const u8, name2: []const u8) anyerror!CmpResult {
		const stat1: linux.Statx = try statx(dir1, name1);
		const stat2: linux.Statx = try statx(dir2, name2);
	
		if (stat1.mode != stat2.mode) return .different;
		if (
			stat1.dev_major == stat2.dev_major and
			stat1.dev_minor == stat2.dev_minor and
			stat1.ino == stat2.ino
		) return .link;

		const mode = stat1.mode & linux.S.IFMT;
		switch (mode) {
			linux.S.IFREG, linux.S.IFLNK => {
				const size = stat1.size;
				if (size != stat2.size) return .different;

				switch (mode) {
					linux.S.IFREG => {
						const bufsiz = 2 * if (stat1.blksize >= stat2.blksize)
						stat1.blksize else stat2.blksize;
						const file1 = try dir1.openFile(self.io, name1, .{});
						defer file1.close(self.io);
						const file2 = try dir2.openFile(self.io, name2, .{});
						defer file2.close(self.io);
						return cmp_data(self, file1, file2, bufsiz);
					},
					linux.S.IFLNK => {
						if (size == 0) return .magic;
						const buf1 = try self.alloc.alloc(u8, size);
						defer self.alloc.free(buf1);
						const buf2 = try self.alloc.alloc(u8, size);
						defer self.alloc.free(buf2);

						_ = try dir1.readLink(self.io, name1, buf1);
						_ = try dir2.readLink(self.io, name2, buf2);
						return if (std.mem.eql(u8, buf1, buf2)) .same else .different;
					},
					else => unreachable,
				}
			},
			linux.S.IFDIR => {
				return .directory;
			},
			linux.S.IFBLK,
			linux.S.IFCHR => {
				if (
					stat1.rdev_major == stat2.rdev_major and
					stat1.rdev_minor == stat2.rdev_minor
				) return .same else return .different;
			},
			linux.S.IFIFO,
			linux.S.IFSOCK => {
				return .incomparable;
			},
			else => return Io.File.StatError.Unexpected,
		}
	}

	pub fn compare_single(alloc: std.mem.Allocator, io: Io, name1: []const u8, name2: []const u8) !CmpResult {
		const cwd = Io.Dir.cwd();
		const cmp: Cmp = .{ .alloc = alloc, .io = io };
		return cmp.compare(cwd, cwd, name1, name2);
	}

};

fn cmp_data(cmp: Cmp, file1: Io.File, file2: Io.File, buf_size: usize) !CmpResult {
	const buf1: []u8 = try cmp.alloc.alloc(u8, buf_size);
	defer cmp.alloc.free(buf1);
	const buf2: []u8 = try cmp.alloc.alloc(u8, buf_size);
	defer cmp.alloc.free(buf2);

	// comptime note!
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
		if (!std.mem.eql(u8, buf1, buf2)) return .different;
	}
	return .same;
}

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

