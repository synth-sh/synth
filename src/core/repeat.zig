const std = @import("std");

pub fn bytes(comptime text: []const u8, comptime count: usize) *const [text.len * count]u8 {
    const chunks: [count][text.len]u8 = @splat(text[0..text.len].*);
    return comptime std.mem.asBytes(&chunks);
}

test "repeat bytes at comptime" {
    try std.testing.expectEqualStrings("abcabcabc", bytes("abc", 3));
    try std.testing.expectEqualStrings("", bytes("abc", 0));
}
