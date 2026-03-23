//! External implements termio over an already-open PTY master file descriptor.
//! It mirrors the write/read behavior of Exec without any subprocess lifecycle.
const External = @This();

const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const posix = std.posix;
const xev = @import("../global.zig").xev;
const crash = @import("../crash/main.zig");
const fastmem = @import("../fastmem.zig");
const internal_os = @import("../os/main.zig");
const renderer = @import("../renderer.zig");
const terminal = @import("../terminal/main.zig");
const termio = @import("../termio.zig");
const SegmentedPool = @import("../datastruct/main.zig").SegmentedPool;
const ptypkg = @import("../pty.zig");
const winsize = ptypkg.winsize;

const log = std.log.scoped(.io_external);

master_fd: posix.fd_t,

pub const Config = struct {
    master_fd: posix.fd_t,
};

pub fn init(cfg: Config) !External {
    return .{
        .master_fd = cfg.master_fd,
    };
}

pub fn deinit(self: *External) void {
    _ = self;
}

pub fn initTerminal(self: *External, term: *terminal.Terminal) void {
    self.resize(.{
        .columns = term.cols,
        .rows = term.rows,
    }, .{
        .width = term.width_px,
        .height = term.height_px,
    }) catch unreachable;
}

pub fn threadEnter(
    self: *External,
    _: Allocator,
    io: *termio.Termio,
    td: *termio.Termio.ThreadData,
) !void {
    log.info("threadEnter master_fd={}", .{self.master_fd});
    const pipe = try internal_os.pipe();
    errdefer posix.close(pipe[0]);
    errdefer posix.close(pipe[1]);

        var stream = xev.Stream.initFd(self.master_fd);
    errdefer stream.deinit();

    const read_thread = try std.Thread.spawn(
        .{},
        ReadThread.threadMainPosix,
        .{ self.master_fd, io, pipe[0] },
    );
    read_thread.setName("io-external-reader") catch {};

    td.backend = .{ .external = .{
        .write_stream = stream,
        .read_thread = read_thread,
        .read_thread_pipe = pipe[1],
        .read_thread_fd = self.master_fd,
    } };
}

pub fn threadExit(self: *External, td: *termio.Termio.ThreadData) void {
    _ = self;

    const external = &td.backend.external;
    _ = posix.write(external.read_thread_pipe, "x") catch |err| switch (err) {
        error.BrokenPipe => {},
        else => log.warn("error writing to read thread quit pipe err={}", .{err}),
    };
    external.read_thread.join();
}

pub fn focusGained(
    self: *External,
    td: *termio.Termio.ThreadData,
    focused: bool,
) !void {
    _ = self;
    _ = td;
    _ = focused;
}

pub fn resize(
    self: *External,
    grid_size: renderer.GridSize,
    screen_size: renderer.ScreenSize,
) !void {
    var ws: winsize = .{
        .ws_row = grid_size.rows,
        .ws_col = grid_size.columns,
        .ws_xpixel = @intCast(screen_size.width),
        .ws_ypixel = @intCast(screen_size.height),
    };

    switch (builtin.os.tag) {
        .ios => {
            const c = @cImport({
                @cInclude("sys/ioctl.h");
            });
            if (c.ioctl(self.master_fd, c.TIOCSWINSZ, @intFromPtr(&ws)) < 0) {
                return error.IoctlFailed;
            }
        },

        else => {
            var pty = ptypkg.Pty{
                .master = self.master_fd,
                .slave = self.master_fd,
            };
            try pty.setSize(ws);
        },
    }
}

pub fn queueWrite(
    self: *External,
    alloc: Allocator,
    td: *termio.Termio.ThreadData,
    data: []const u8,
    linefeed: bool,
) !void {
    _ = self;
    const external = &td.backend.external;

    var i: usize = 0;
    while (i < data.len) {
        const req = try external.write_req_pool.getGrow(alloc);
        const buf = try external.write_buf_pool.getGrow(alloc);
        const slice = slice: {
            const max = @min(data.len, i + buf.len);

            if (!linefeed) {
                fastmem.copy(u8, buf, data[i..max]);
                const len = max - i;
                i = max;
                break :slice buf[0..len];
            }

            var buf_i: usize = 0;
            while (i < data.len and buf_i < buf.len - 1) {
                const ch = data[i];
                i += 1;

                if (ch != '\r') {
                    buf[buf_i] = ch;
                    buf_i += 1;
                    continue;
                }

                buf[buf_i] = '\r';
                buf[buf_i + 1] = '\n';
                buf_i += 2;
            }

            break :slice buf[0..buf_i];
        };

        external.write_stream.queueWrite(
            td.loop,
            &external.write_queue,
            req,
            .{ .slice = slice },
            ThreadData,
            external,
            ttyWrite,
        );
    }
}

fn ttyWrite(
    td_: ?*ThreadData,
    _: *xev.Loop,
    _: *xev.Completion,
    _: xev.Stream,
    _: xev.WriteBuffer,
    r: xev.WriteError!usize,
) xev.CallbackAction {
    const td = td_.?;
    td.write_req_pool.put();
    td.write_buf_pool.put();

    _ = r catch |err| {
        log.err("write error: {}", .{err});
        return .disarm;
    };

    return .disarm;
}

pub fn childExitedAbnormally(
    self: *External,
    gpa: Allocator,
    t: *terminal.Terminal,
    exit_code: u32,
    runtime_ms: u64,
) !void {
    _ = self;
    _ = gpa;
    _ = t;
    _ = exit_code;
    _ = runtime_ms;
}

pub const ThreadData = struct {
    const WRITE_REQ_PREALLOC = std.math.pow(usize, 2, 5);

    write_stream: xev.Stream,
    write_req_pool: SegmentedPool(xev.WriteRequest, WRITE_REQ_PREALLOC) = .{},
    write_buf_pool: SegmentedPool([64]u8, WRITE_REQ_PREALLOC) = .{},
    write_queue: xev.WriteQueue = .{},

    read_thread: std.Thread,
    read_thread_pipe: posix.fd_t,
    read_thread_fd: posix.fd_t,

    pub fn deinit(self: *ThreadData, alloc: Allocator) void {
        posix.close(self.read_thread_pipe);
        self.write_req_pool.deinit(alloc);
        self.write_buf_pool.deinit(alloc);
        self.write_stream.deinit();
    }
};

pub const ReadThread = struct {
    fn threadMainPosix(fd: posix.fd_t, io: *termio.Termio, quit: posix.fd_t) void {
        defer posix.close(quit);
        log.info("read thread start fd={} quit={}", .{ fd, quit });

        if (builtin.os.tag.isDarwin()) {
            internal_os.macos.pthread_setname_np(&"io-external-reader".*);
        }

        crash.sentry.thread_state = .{
            .type = .io,
            .surface = io.surface_mailbox.surface,
        };
        defer crash.sentry.thread_state = null;

        if (posix.fcntl(fd, posix.F.GETFL, 0)) |flags| {
            _ = posix.fcntl(
                fd,
                posix.F.SETFL,
                flags | @as(u32, @bitCast(posix.O{ .NONBLOCK = true })),
            ) catch |err| {
                log.warn("read thread failed to set flags err={}", .{err});
            };
        } else |err| {
            log.warn("read thread failed to get flags err={}", .{err});
        }

        var pollfds: [2]posix.pollfd = .{
            .{ .fd = fd, .events = posix.POLL.IN, .revents = undefined },
            .{ .fd = quit, .events = posix.POLL.IN, .revents = undefined },
        };

        var buf: [1024]u8 = undefined;
        while (true) {
            while (true) {
                const n = posix.read(fd, &buf) catch |err| switch (err) {
                    error.NotOpenForReading,
                    error.InputOutput,
                    => return,
                    error.WouldBlock => break,
                    else => {
                        log.err("io reader error err={}", .{err});
                        return;
                    },
                };

                if (n == 0) break;
                log.debug("read thread bytes={}", .{n});
                @call(.always_inline, termio.Termio.processOutput, .{ io, buf[0..n] });
            }

            _ = posix.poll(&pollfds, -1) catch |err| {
                log.warn("poll failed on read thread err={}", .{err});
                return;
            };

            if (pollfds[1].revents & posix.POLL.IN != 0) return;
            if (pollfds[0].revents & posix.POLL.HUP != 0) return;
        }
    }
};
