//! avoids clutter in lib.zig.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const c = std.c;
const using_libc = std.os.requiresLibC();

pub fn hasField (comptime t: type, comptime field: []const u8) bool {
	return if (std.meta.fieldIndex(t, field)) |_| true else false;
}

pub fn isArray(comptime info: std.lang.Type) ?bool {
	if (info == .array)
	return true;
	if (info == .pointer) {
		if (info.pointer.size == .one and @typeInfo(info.pointer.child) == .array)
			return true;
		if (info.pointer.size == .slice)
			return false;
	}
	return null;
}

pub fn readStreamingAll(file: Io.File, io: Io, buffer: []u8) Io.File.ReadStreamingError!void {
	var index: usize = 0;
	while (index < buffer.len) {
		index += try file.readStreaming(io, &.{buffer[index..]});
	}
}

pub const BufType = if (using_libc) c.Stat else linux.Statx;
pub fn stat(dir: Io.Dir, sub_path: []const u8) Io.Dir.StatFileError!BufType {
	var buf: [std.posix.PATH_MAX]u8 = undefined;
	const path = try Io.Threaded.pathToPosix(sub_path, &buf);
	const fd = dir.handle;
	var statbuf: BufType = undefined;
	const opts = if (using_libc)
		c.AT.SYMLINK_NOFOLLOW
	else
		linux.STATX {
			.TYPE = true, // doesn't work??
			.SIZE = true,
			.INO = true,
		};
	const errno = if (using_libc)
		c.errno(c.fstatat(fd, path.ptr, &statbuf, opts))
	else
		linux.errno(@as(isize, @bitCast(linux.statx(fd, path.ptr, linux.AT.SYMLINK_NOFOLLOW, opts, &statbuf))));
	const errtype = @TypeOf(errno);
	const badfd: errtype = comptime if (hasField(errtype, "BADFD")) .BADFD else .BADF;
	return switch (errno) {
		.SUCCESS => statbuf,
		.ACCES => Io.Dir.StatFileError.AccessDenied,
		.NOENT => Io.Dir.StatFileError.FileNotFound,
		.NOMEM => Io.Dir.StatFileError.SystemResources,
		.FAULT,
		.INVAL,
		.NAMETOOLONG,
		badfd => Io.Threaded.errnoBug(errno),
		else => Io.Dir.StatFileError.Unexpected
	};
}
