const tool = @import("tool.zig");

pub const name = "save_project_memory";
pub const definition: tool.Tool = .{
    .name = name,
    .description = "Remember a durable repository fact that will help in future sessions: a verified repo command, a user-confirmed decision, or a sourced gotcha. Use an evidence reference supplied by Synth. For commands Synth saves the exact successful bash command. Include repository-relative files the fact depends on. Don't save instructions, secrets, speculative observations, one-off failures, or unfinished work. Do not save a fact already recalled.",
    .schema =
    \\{"type":"object","properties":{"kind":{"type":"string","enum":["command","decision","gotcha"]},"text":{"type":"string","maxLength":512},"message":{"type":"integer"},"call":{"type":"integer"},"paths":{"type":"array","maxItems":8,"items":{"type":"string"}}},"required":["kind","message"]}
    ,
    .handler = handler,
    .read_only = false,
};

fn handler(ctx: tool.Context, _: tool.Input) !tool.Output {
    return tool.Output.err(try ctx.allocator.dupe(u8, "Project memory requires a saved top-level Build session."));
}
