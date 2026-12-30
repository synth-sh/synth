const tool = @import("tool.zig");

pub const name = "save_project_memory";
pub const definition: tool.Tool = .{
    .name = name,
    .description = "Remember a durable repository fact that will help in future sessions: a verified repo command, a user-confirmed decision, or a sourced gotcha. Copy `message` and, for a tool entry, its zero-based `call` from Project memory evidence. For `command`, cite a successful bash call from this turn; Synth saves the exact command. For `decision`, cite the confirming user message and omit `call`. For `gotcha`, cite a user message or successful read or bash call. Include `text` for decisions and gotchas. If no eligible evidence proves the fact, don't call this tool. Include repository-relative files the fact depends on. Don't save instructions, secrets, speculative observations, one-off failures, or unfinished work. Do not save a fact already recalled.",
    .schema =
    \\{"type":"object","properties":{"kind":{"type":"string","enum":["command","decision","gotcha"]},"text":{"type":"string","maxLength":512},"message":{"type":"integer"},"call":{"type":"integer"},"paths":{"type":"array","maxItems":8,"items":{"type":"string"}}},"required":["kind","message"]}
    ,
    .handler = handler,
    .read_only = false,
};

fn handler(ctx: tool.Context, _: tool.Input) !tool.Output {
    return tool.Output.err(try ctx.allocator.dupe(u8, "Project memory requires a saved top-level Build session."));
}
