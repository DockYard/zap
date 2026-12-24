//! The backend of `SpawnedManager.Labelled`: a standard backend that prints a
//! label for each heap that it begins.
//!
//! It is compiled from three files. `run_cached_program_inputs_acceptance.sh`
//! makes `base.zig`, a link to the standard backend, and changes `label.txt`.

const std = @import("std");
const base = @import("base.zig");

const InitOptions = @typeInfo(@TypeOf(base.init)).@"fn".params[0].type.?;

/// What `base` declares, with the `init` of this file.
pub const zap_memory_section = labelled: {
    var section = base.zap_memory_section;
    section.core.init = &init;
    break :labelled section;
};

// The object that the driver validates has the section that `base` exports.
comptime {
    _ = base;
}

fn init(options: InitOptions) callconv(.c) ?*anyopaque {
    std.debug.print("label: {s}\n", .{@embedFile("label.txt")});
    return base.init(options);
}
