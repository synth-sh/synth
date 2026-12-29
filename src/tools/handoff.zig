const tool = @import("tool.zig");

pub const name = "update_handoff";

pub const definition: tool.Tool = .{
    .name = name,
    .description = "Save a short summary so this session can pick up after a restart. Update after meaningful progress, before yielding or doing long-running work. Replace the whole handoff. Include the exact shell commands for checks you mention, even if they were not run; Synth determines verification. Call after the checks settle, not in their batch. Keep open work in todo. Do not store secrets.",
    .schema =
    \\{"type":"object","properties":{"notes":{"type":"object","properties":{"goal":{"type":"string"},"changes":{"type":"string"},"blockers":{"type":"string"},"next_action":{"type":"string"}},"required":["goal","changes","blockers","next_action"]},"checks":{"type":"array","items":{"type":"string"}}},"required":["notes","checks"]}
    ,
    .handler = handler,
    .read_only = true,
};

fn handler(ctx: tool.Context, _: tool.Input) !tool.Output {
    return tool.Output.err(try ctx.allocator.dupe(u8, "Handoffs require a saved session."));
}
