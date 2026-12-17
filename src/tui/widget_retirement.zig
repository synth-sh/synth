const std = @import("std");

const Retirement = @This();

pub const Node = struct {
    next: ?*Node = null,
    destroy: ?*const fn (*Node, std.mem.Allocator) void = null,

    pub fn isRetired(self: Node) bool {
        return self.destroy != null;
    }
};

head: ?*Node = null,
redrawn: bool = false,

pub fn retire(self: *Retirement, widget: anytype) void {
    const Widget = @typeInfo(@TypeOf(widget)).pointer.child;
    widget.retirement = .{
        .next = self.head,
        .destroy = struct {
            fn run(node: *Node, allocator: std.mem.Allocator) void {
                const retired: *Widget = @fieldParentPtr("retirement", node);
                allocator.destroy(retired);
            }
        }.run,
    };
    self.head = &widget.retirement;
    self.redrawn = false;
}

pub fn afterDraw(self: *Retirement) void {
    self.redrawn = true;
}

pub fn collect(self: *Retirement, allocator: std.mem.Allocator) void {
    // vxfw sends mouse_leave to widgets from the old frame after drawing its replacement.
    if (self.redrawn) self.deinit(allocator);
}

pub fn deinit(self: *Retirement, allocator: std.mem.Allocator) void {
    while (self.head) |node| {
        self.head = node.next;
        node.destroy.?(node, allocator);
    }
    self.redrawn = false;
}
