//! avoids clutter in lib.zig.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;

pub fn readStreamingAll(file: Io.File, io: Io, buffer: []u8) Io.File.ReadStreamingError!void {
	var index: usize = 0;
	while (index < buffer.len) {
		index += try file.readStreaming(io, &.{buffer[index..]});
	}
}

pub fn statx(dir: Io.Dir, sub_path: []const u8) Io.Dir.StatFileError!linux.Statx {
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
