//! avoids clutter in lib.zig.
const std = @import("std");
const Io = std.Io;
const linux = std.os.linux;
const c = std.c;
const using_libc = std.os.requiresLibC();

pub fn hasField(comptime T: type, comptime field: []const u8) bool {
	return if (std.meta.fieldIndex(T, field)) |_| true else false;
}

pub fn isTuple(comptime T: type) bool {
	const info = @typeInfo(T);
	return if (info == .@"struct" and info.@"struct".is_tuple) true else false;
}

pub fn isPointer(comptime T: type) bool {
	const info = @typeInfo(T);
	return info == .pointer and info.pointer.size != .slice;
}

pub fn unpoint(comptime T: type) type {
	const info = @typeInfo(T);
	if (isPointer(T)) return unpoint(info.pointer.child);
	return T;
}

pub fn arrayLen(comptime T: type) ?comptime_int {
	const info = @typeInfo(T);
	if (info == .pointer and info.pointer.size == .slice) {
		return -1;
	}
	if (info == .array)
		return info.array.len;
	if (tupleArrayLen(T)) |i| {
		return i;
	}
	return null;
}

pub fn Elem(comptime T: type) type {
	const info = @typeInfo(T);
	if (tupleArrayLen(T)) |_| {
		return info.@"struct".field_types[0];
	}
	return std.meta.Elem(T);
}

fn tupleArrayLen(comptime T: type) ?comptime_int {
	const info = @typeInfo(T);
	if (isTuple(T)) {
		var sum = 0;
		for (info.@"struct".field_types) |_| {
			// just assume that all elements are the same and let coercion do its thing...
			// if (t != info.@"struct".field_types[0]) return null;
			sum += 1;
		}
		return sum;
	}
	return null;
}

pub fn readStreamingAll(file: Io.File, io: Io, buffer: []u8) Io.File.ReadStreamingError!void {
	var index: usize = 0;
	while (index < buffer.len) {
		index += try file.readStreaming(io, &.{buffer[index..]});
	}
}

pub const StatBufType = if (using_libc) c.Stat else linux.Statx;
pub fn stat(dir: Io.Dir, sub_path: []const u8) Io.Dir.StatFileError!StatBufType {
	var buf: [std.posix.PATH_MAX]u8 = undefined;
	const path = try Io.Threaded.pathToPosix(sub_path, &buf);
	const fd = dir.handle;
	var statbuf: StatBufType = undefined;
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
