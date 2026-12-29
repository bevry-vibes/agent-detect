// Unless explicitly acquired and licensed from Licensor under another
// license, the contents of this file are subject to the Reciprocal Public
// License ("RPL") Version 1.5, or subsequent versions as allowed by the RPL,
// and You may not copy or use this file in either source code or executable
// form, except in compliance with the terms and conditions of the RPL.
//
// All software distributed under the RPL is provided strictly on an "AS IS" basis, WITHOUT WARRANTY OF ANY KIND. See LICENSE.md (RPL-1.5).

// local-bin-symlink — build-time helper for the default native `zig build` step.
//
// Links the just-installed local binary into the developer's bin directory:
//   - `XDG_BIN_HOME` when set and non-empty, otherwise `$HOME/.local/bin` (Unix)
//     or `%USERPROFILE%\.local\bin` (Windows);
//   - never replaces an existing entry (file, directory, symlink, or broken symlink);
//   - Windows symlink-privilege failures warn and succeed; POSIX failures fail the build.

const std = @import("std");
const builtin = @import("builtin");

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const a = init.arena.allocator();

    var args = std.process.Args.Iterator.initAllocator(init.minimal.args, a) catch {
        writeStderr(io, "zig build: local-bin-symlink: failed to read arguments\n");
        return 1;
    };
    defer args.deinit();
    _ = args.skip();
    const binary_arg = args.next() orelse {
        writeStderr(io, "usage: local-bin-symlink <installed-binary-path>\n");
        return 2;
    };

    const target_abs = std.Io.Dir.cwd().realPathFileAlloc(io, binary_arg, a) catch |err| {
        writeMsg(io, a, "zig build: local-bin-symlink: cannot resolve the installed binary {s}: {s}\n", .{ binary_arg, @errorName(err) });
        return 1;
    };

    const env = init.environ_map;
    const dest_dir_raw: []const u8 = blk: {
        if (env.get("XDG_BIN_HOME")) |xdg| {
            if (xdg.len != 0) break :blk xdg;
        }
        if (builtin.os.tag == .windows) {
            const profile = env.get("USERPROFILE") orelse {
                writeStderr(io, "zig build: local-bin-symlink: neither XDG_BIN_HOME nor USERPROFILE is set\n");
                return 1;
            };
            break :blk std.fs.path.join(a, &.{ profile, ".local", "bin" }) catch return 1;
        }
        const home = env.get("HOME") orelse {
            writeStderr(io, "zig build: local-bin-symlink: neither XDG_BIN_HOME nor HOME is set\n");
            return 1;
        };
        break :blk std.fs.path.join(a, &.{ home, ".local", "bin" }) catch return 1;
    };

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = std.Io.Dir.cwd().realPath(io, &cwd_buf) catch |err| {
        writeMsg(io, a, "zig build: local-bin-symlink: cannot resolve the current directory: {s}\n", .{@errorName(err)});
        return 1;
    };
    const dest_dir_abs = std.fs.path.resolveAlloc(a, &.{ cwd_buf[0..cwd_len], dest_dir_raw }) catch return 1;

    std.Io.Dir.cwd().createDirPath(io, dest_dir_abs) catch |err| {
        writeMsg(io, a, "zig build: local-bin-symlink: cannot create {s}: {s}\n", .{ dest_dir_abs, @errorName(err) });
        return 1;
    };

    const link_name = std.fs.path.basename(target_abs);
    const link_abs = std.fs.path.join(a, &.{ dest_dir_abs, link_name }) catch return 1;

    std.Io.Dir.cwd().symLink(io, target_abs, link_abs, .{ .is_directory = false }) catch |err| switch (err) {
        // Any existing entry at the destination (regular file, directory, symlink, or dangling symlink) is left untouched.
        error.PathAlreadyExists => return 0,
        error.AccessDenied, error.PermissionDenied => {
            if (builtin.os.tag == .windows) {
                writeMsg(io, a, "zig build: warning: could not create the local build symlink\n  link:   {s}\n  target: {s}\nWindows needs Developer Mode or administrator rights to create symbolic links.\nEnable Developer Mode (Settings > System > For developers), or run in an elevated terminal:\n  mklink \"{s}\" \"{s}\"\nThe build succeeded; run {s} directly or add its directory to PATH.\n", .{ link_abs, target_abs, link_abs, target_abs, target_abs });
                return 0;
            }
            writeMsg(io, a, "zig build: cannot create the local build symlink {s} -> {s}: {s}\n", .{ link_abs, target_abs, @errorName(err) });
            return 1;
        },
        else => {
            writeMsg(io, a, "zig build: cannot create the local build symlink {s} -> {s}: {s}\n", .{ link_abs, target_abs, @errorName(err) });
            return 1;
        },
    };

    writeMsg(io, a, "zig build: linked {s} -> {s}\n", .{ link_abs, target_abs });
    return 0;
}

fn writeStderr(io: std.Io, bytes: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(io, bytes) catch {};
}

fn writeMsg(io: std.Io, a: std.mem.Allocator, comptime fmt: []const u8, args: anytype) void {
    const msg = std.fmt.allocPrint(a, fmt, args) catch return;
    writeStderr(io, msg);
}
