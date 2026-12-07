//! Microsoft FreeHand's minimal single-bash ReAct harness, ported to junclaw.

const std = @import("std");

pub const prompt = @import("prompt.zig");
pub const meter = @import("meter.zig");
pub const bash = @import("bash.zig");
pub const transcript = @import("transcript.zig");
pub const harness = @import("harness.zig");

test {
    std.testing.refAllDecls(@This());
}
