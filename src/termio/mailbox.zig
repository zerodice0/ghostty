const std = @import("std");
const Allocator = std.mem.Allocator;
const global = @import("../global.zig");
const xev = global.xev;
const renderer = @import("../renderer.zig");
const termio = @import("../termio.zig");
const BlockingQueue = @import("../datastruct/main.zig").BlockingQueue;

const log = std.log.scoped(.io_writer);

/// A queue used for storing messages that is periodically drained.
/// Typically used by a multi-threaded application. The capacity is
/// hardcoded to a value that empirically has made sense for Ghostty usage
/// but I'm open to changing it with good arguments.
const queue_capacity = 64;
const Queue = BlockingQueue(termio.Message, queue_capacity);

/// The location to where write-related messages are sent.
pub const Mailbox = union(enum) {
    // /// Write messages to an unbounded list backed by an allocator.
    // /// This is useful for single-threaded applications where you're not
    // /// afraid of running out of memory. You should be careful that you're
    // /// processing this in a timely manner though since some heavy workloads
    // /// will produce a LOT of messages.
    // ///
    // /// At the time of authoring this, the primary use case for this is
    // /// testing more than anything, but it probably will have a use case
    // /// in libghostty eventually.
    // unbounded: std.ArrayList(termio.Message),

    /// Write messages to a SPSC queue for multi-threaded applications.
    spsc: struct {
        queue: *Queue,
        wakeup: xev.Async,
    },

    /// Init the SPSC writer.
    pub fn initSPSC(alloc: Allocator) !Mailbox {
        var queue = try Queue.create(alloc);
        errdefer queue.destroy(alloc);

        var wakeup = try xev.Async.init();
        errdefer wakeup.deinit();

        return .{ .spsc = .{ .queue = queue, .wakeup = wakeup } };
    }

    pub fn deinit(self: *Mailbox, alloc: Allocator) void {
        switch (self.*) {
            .spsc => |*v| {
                while (v.queue.pop(global.io())) |msg| msg.deinit();
                v.queue.destroy(alloc);
                v.wakeup.deinit();
            },
        }
    }

    pub const WriteBatch = struct {
        messages: [queue_capacity]termio.Message = undefined,
        chunks: [queue_capacity][]const u8 = undefined,
        len: usize = 0,

        pub fn slices(self: *WriteBatch) []const []const u8 {
            for (self.messages[0..self.len], self.chunks[0..self.len]) |*msg, *chunk| {
                chunk.* = switch (msg.*) {
                    .write_small => |*v| v.data[0..v.len],
                    .write_stable => |v| v,
                    .write_alloc => |v| v.data,
                    else => unreachable,
                };
            }
            return self.chunks[0..self.len];
        }

        pub fn deinit(self: *WriteBatch) void {
            for (self.messages[0..self.len]) |*msg| msg.deinit();
            self.len = 0;
        }
    };

    const Next = union(enum) {
        empty,
        writes,
        control: termio.Message,
    };

    pub fn pop(self: *Mailbox, writes: *WriteBatch) Next {
        return popBatch(self.spsc.queue, global.io(), writes);
    }

    fn popBatch(queue: *Queue, io: std.Io, writes: *WriteBatch) Next {
        var it = queue.drain(io);
        defer it.deinit(io);

        // Leave controls in the queue until earlier writes are submitted.
        // Neither the PTY nor control handlers run with the queue locked.
        while (it.peek()) |msg| switch (msg.*) {
            .write_small, .write_stable, .write_alloc => {
                writes.messages[writes.len] = it.next().?;
                writes.len += 1;
            },
            else => return if (writes.len == 0)
                .{ .control = it.next().? }
            else
                .writes,
        };

        return if (writes.len == 0) .empty else .writes;
    }

    /// Sends the given message without notifying there are messages.
    ///
    /// If the optional mutex is given, it must already be LOCKED. If the
    /// send would block, we'll unlock this mutex, resend the message, and
    /// lock it again. This handles an edge case where queues are full.
    /// This may not apply to all writer types.
    pub fn send(
        self: *Mailbox,
        msg: termio.Message,
        mutex: ?*std.Io.Mutex,
    ) void {
        switch (self.*) {
            .spsc => |*mb| send: {
                // Try to write to the queue with an instant timeout. This is the
                // fast path because we can queue without a lock.
                if (mb.queue.push(global.io(), msg, .{ .instant = {} }) > 0) break :send;

                // If we enter this conditional, the queue is full. We wake up
                // the writer thread so that it can process messages to clear up
                // space. However, the writer thread may require the renderer
                // lock so we need to unlock.
                mb.wakeup.notify() catch |err| {
                    log.warn("failed to wake up writer, data will be dropped err={}", .{err});
                    msg.deinit();
                    return;
                };

                // Unlock the renderer state so the writer thread can acquire it.
                // Then try to queue our message before continuing. This is a very
                // slow path because we are having a lot of contention for data.
                // But this only gets triggered in certain pathological cases.
                //
                // Note that writes themselves don't require a lock, but there
                // are other messages in the writer queue (resize, focus) that
                // could acquire the lock. This is why we have to release our lock
                // here.
                if (mutex) |m| m.unlock(global.io());
                defer if (mutex) |m| m.lockUncancelable(global.io());
                _ = mb.queue.push(global.io(), msg, .{ .forever = {} });
            },
        }
    }

    /// Notify that there are new messages. This may be a noop depending
    /// on the writer type.
    pub fn notify(self: *Mailbox) void {
        switch (self.*) {
            .spsc => |*v| v.wakeup.notify() catch |err| {
                log.warn("failed to notify writer, data will be dropped err={}", .{err});
            },
        }
    }
};

test "mailbox batches consecutive PTY writes up to a control or empty queue" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const io = testing.io;
    var queue: Queue = .{};
    defer while (queue.pop(io)) |msg| msg.deinit();

    const small = try termio.Message.writeReq(alloc, @as([]const u8, "small\r"));
    const owned = try alloc.dupe(u8, "owned");
    _ = queue.push(io, small, .instant);
    _ = queue.push(io, .{ .write_stable = "stable" }, .instant);
    _ = queue.push(io, .{ .write_alloc = .{ .alloc = alloc, .data = owned } }, .instant);
    _ = queue.push(io, .{ .linefeed_mode = true }, .instant);
    _ = queue.push(io, .{ .write_stable = "\rafter" }, .instant);

    var batch: Mailbox.WriteBatch = .{};
    defer batch.deinit();

    try testing.expect(Mailbox.popBatch(&queue, io, &batch) == .writes);
    const chunks = batch.slices();
    try testing.expectEqual(3, chunks.len);
    try testing.expectEqualStrings("small\r", chunks[0]);
    try testing.expectEqualStrings("stable", chunks[1]);
    try testing.expectEqualStrings("owned", chunks[2]);
    batch.deinit();

    const next = Mailbox.popBatch(&queue, io, &batch);
    try testing.expect(next == .control and next.control == .linefeed_mode);
    try testing.expect(next.control.linefeed_mode);

    try testing.expect(Mailbox.popBatch(&queue, io, &batch) == .writes);
    try testing.expectEqual(1, batch.len);
    try testing.expectEqualStrings("\rafter", batch.slices()[0]);
    batch.deinit();
    try testing.expect(Mailbox.popBatch(&queue, io, &batch) == .empty);
}
