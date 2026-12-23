const std = @import("std");

// ============================================================
// Multi-file project support
//
// Builds dependency graphs, detects cycles, and determines
// compilation order.
// ============================================================

pub const FileUnit = struct {
    path: []const u8,
    stem: []const u8,
    source: []const u8,
    defines_types: []const []const u8,
    defines_structs: []const []const u8,
    defines_functions: []const []const u8 = &.{},
    references_types: []const []const u8,
    references_structs: []const []const u8,
    has_main: bool,
};

pub const DependencyGraph = struct {
    allocator: std.mem.Allocator,
    files: []const FileUnit,
    /// edges[i] = list of file indices that file i depends on
    edges: []const []const usize,

    pub fn init(allocator: std.mem.Allocator, files: []const FileUnit) !DependencyGraph {
        var edges = try allocator.alloc([]const usize, files.len);
        var initialized_edges: usize = 0;
        errdefer {
            for (edges[0..initialized_edges]) |deps| {
                allocator.free(deps);
            }
            allocator.free(edges);
        }

        for (files, 0..) |file, i| {
            var deps: std.ArrayList(usize) = .empty;
            errdefer deps.deinit(allocator);

            for (file.references_types) |ref_type| {
                // Find which file defines this type
                for (files, 0..) |other, j| {
                    if (i == j) continue;
                    for (other.defines_types) |def_type| {
                        if (std.mem.eql(u8, ref_type, def_type)) {
                            // Check not already in deps
                            var found = false;
                            for (deps.items) |d| {
                                if (d == j) {
                                    found = true;
                                    break;
                                }
                            }
                            if (!found) {
                                try deps.append(allocator, j);
                            }
                        }
                    }
                }
            }
            for (file.references_structs) |ref_mod| {
                for (files, 0..) |other, j| {
                    if (i == j) continue;
                    for (other.defines_structs) |def_mod| {
                        if (std.mem.eql(u8, ref_mod, def_mod)) {
                            var found = false;
                            for (deps.items) |d| {
                                if (d == j) {
                                    found = true;
                                    break;
                                }
                            }
                            if (!found) {
                                try deps.append(allocator, j);
                            }
                        }
                    }
                }
            }
            edges[i] = try deps.toOwnedSlice(allocator);
            initialized_edges += 1;
        }
        return .{
            .allocator = allocator,
            .files = files,
            .edges = edges,
        };
    }

    /// Free dependency edge storage allocated by init.
    pub fn deinit(self: *DependencyGraph) void {
        const allocator = self.allocator;
        for (self.edges) |deps| {
            allocator.free(deps);
        }
        allocator.free(self.edges);
        self.* = .{
            .allocator = allocator,
            .files = &.{},
            .edges = &.{},
        };
    }

    /// Topological sort. Returns file indices in dependency order.
    /// Returns error if a cycle is detected.
    pub fn topologicalSort(self: *const DependencyGraph, allocator: std.mem.Allocator) ![]const usize {
        const file_count = self.files.len;
        var in_degree = try allocator.alloc(usize, file_count);
        defer allocator.free(in_degree);

        for (0..file_count) |file_index| {
            in_degree[file_index] = self.edges[file_index].len;
        }

        var queue: std.ArrayList(usize) = .empty;
        defer queue.deinit(allocator);

        for (0..file_count) |file_index| {
            if (in_degree[file_index] == 0) {
                try queue.append(allocator, file_index);
            }
        }

        // Build reverse edges: reverse_edges[j] = files that depend on j
        var reverse_edges = try allocator.alloc(std.ArrayList(usize), file_count);
        for (0..file_count) |file_index| {
            reverse_edges[file_index] = .empty;
        }
        defer {
            for (reverse_edges) |*dependents| {
                dependents.deinit(allocator);
            }
            allocator.free(reverse_edges);
        }

        for (0..file_count) |file_index| {
            for (self.edges[file_index]) |dependency_index| {
                try reverse_edges[dependency_index].append(allocator, file_index);
            }
        }

        var result: std.ArrayList(usize) = .empty;
        errdefer result.deinit(allocator);

        var head: usize = 0;
        while (head < queue.items.len) {
            const current = queue.items[head];
            head += 1;
            try result.append(allocator, current);

            for (reverse_edges[current].items) |dependent| {
                in_degree[dependent] -= 1;
                if (in_degree[dependent] == 0) {
                    try queue.append(allocator, dependent);
                }
            }
        }

        if (result.items.len != file_count) {
            return error.CircularDependency;
        }

        return try result.toOwnedSlice(allocator);
    }

    /// Format a human-readable circular dependency error message.
    /// Call this after topologicalSort returns CircularDependency.
    pub fn formatCycleError(self: *const DependencyGraph, allocator: std.mem.Allocator) ![]const u8 {
        var msg: std.ArrayList(u8) = .empty;
        errdefer msg.deinit(allocator);

        try msg.appendSlice(allocator, "error: circular dependency between files\n");

        // Find files involved in cycles (those not processed by topo sort)
        const file_count = self.files.len;
        var in_degree = try allocator.alloc(usize, file_count);
        defer allocator.free(in_degree);

        for (0..file_count) |file_index| {
            in_degree[file_index] = self.edges[file_index].len;
        }

        // Run partial topo sort to find remaining cycle members
        var processed = try allocator.alloc(bool, file_count);
        defer allocator.free(processed);

        @memset(processed, false);
        var changed = true;
        while (changed) {
            changed = false;
            for (0..file_count) |file_index| {
                if (!processed[file_index] and in_degree[file_index] == 0) {
                    processed[file_index] = true;
                    changed = true;
                    for (0..file_count) |dependent_index| {
                        for (self.edges[dependent_index]) |dependency_index| {
                            if (dependency_index == file_index) {
                                in_degree[dependent_index] -= 1;
                            }
                        }
                    }
                }
            }
        }

        // Report cycle edges
        for (0..file_count) |file_index| {
            if (processed[file_index]) continue;
            for (self.edges[file_index]) |dependency_index| {
                if (processed[dependency_index]) continue;
                {
                    const line = try std.fmt.allocPrint(allocator, "  {s} depends on {s}\n", .{
                        self.files[file_index].path,
                        self.files[dependency_index].path,
                    });
                    defer allocator.free(line);

                    try msg.appendSlice(allocator, line);
                }
            }
        }

        try msg.appendSlice(allocator, "  = help: move related types into the same file, or break the cycle\n");
        return try msg.toOwnedSlice(allocator);
    }

    /// Find the main file (the one with def main()).
    pub fn findMainFile(self: *const DependencyGraph) !usize {
        var main_idx: ?usize = null;
        for (self.files, 0..) |file, i| {
            if (file.has_main) {
                if (main_idx != null) {
                    return error.MultipleMainFiles;
                }
                main_idx = i;
            }
        }
        return main_idx orelse error.NoMainFile;
    }
};

test "DependencyGraph cycle diagnostic lists cycle edges and help" {
    const allocator = std.testing.allocator;
    const files = [_]FileUnit{
        .{
            .path = "lib/cycle_a.zap",
            .stem = "cycle_a",
            .source = "",
            .defines_types = &.{},
            .defines_structs = &.{"CycleA"},
            .references_types = &.{},
            .references_structs = &.{"CycleB"},
            .has_main = false,
        },
        .{
            .path = "lib/cycle_b.zap",
            .stem = "cycle_b",
            .source = "",
            .defines_types = &.{},
            .defines_structs = &.{"CycleB"},
            .references_types = &.{},
            .references_structs = &.{"CycleA"},
            .has_main = false,
        },
    };

    var graph = try DependencyGraph.init(allocator, &files);
    defer graph.deinit();

    const topo_result = graph.topologicalSort(allocator);
    try std.testing.expectError(error.CircularDependency, topo_result);

    const message = try graph.formatCycleError(allocator);
    defer allocator.free(message);

    try std.testing.expect(std.mem.indexOf(u8, message, "error: circular dependency between files") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "lib/cycle_a.zap depends on lib/cycle_b.zap") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "lib/cycle_b.zap depends on lib/cycle_a.zap") != null);
    try std.testing.expect(std.mem.indexOf(u8, message, "break the cycle") != null);
}

test "DependencyGraph topologicalSort returns dependency order without leaks" {
    const allocator = std.testing.allocator;
    const files = [_]FileUnit{
        .{
            .path = "lib/app.zap",
            .stem = "app",
            .source = "",
            .defines_types = &.{},
            .defines_structs = &.{"App"},
            .references_types = &.{},
            .references_structs = &.{"Service"},
            .has_main = true,
        },
        .{
            .path = "lib/service.zap",
            .stem = "service",
            .source = "",
            .defines_types = &.{},
            .defines_structs = &.{"Service"},
            .references_types = &.{},
            .references_structs = &.{"Data"},
            .has_main = false,
        },
        .{
            .path = "lib/data.zap",
            .stem = "data",
            .source = "",
            .defines_types = &.{},
            .defines_structs = &.{"Data"},
            .references_types = &.{},
            .references_structs = &.{},
            .has_main = false,
        },
    };

    var graph = try DependencyGraph.init(allocator, &files);
    defer graph.deinit();

    const sorted = try graph.topologicalSort(allocator);
    defer allocator.free(sorted);

    try std.testing.expectEqualSlices(usize, &[_]usize{ 2, 1, 0 }, sorted);
}

test "DependencyGraph topologicalSort releases temporaries on allocator failure" {
    const files = [_]FileUnit{
        .{
            .path = "lib/app.zap",
            .stem = "app",
            .source = "",
            .defines_types = &.{},
            .defines_structs = &.{"App"},
            .references_types = &.{},
            .references_structs = &.{"Service"},
            .has_main = true,
        },
        .{
            .path = "lib/service.zap",
            .stem = "service",
            .source = "",
            .defines_types = &.{},
            .defines_structs = &.{"Service"},
            .references_types = &.{},
            .references_structs = &.{"Data"},
            .has_main = false,
        },
        .{
            .path = "lib/data.zap",
            .stem = "data",
            .source = "",
            .defines_types = &.{},
            .defines_structs = &.{"Data"},
            .references_types = &.{},
            .references_structs = &.{},
            .has_main = false,
        },
    };
    const app_edges = [_]usize{1};
    const service_edges = [_]usize{2};
    const data_edges = [_]usize{};
    const edge_lists = [_][]const usize{ &app_edges, &service_edges, &data_edges };
    const graph = DependencyGraph{
        .allocator = std.testing.allocator,
        .files = &files,
        .edges = &edge_lists,
    };

    for (0..16) |fail_index| {
        var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = fail_index,
        });
        const allocator = failing_allocator.allocator();

        const result = graph.topologicalSort(allocator);
        if (result) |sorted| {
            defer allocator.free(sorted);
            try std.testing.expectEqualSlices(usize, &[_]usize{ 2, 1, 0 }, sorted);
        } else |err| switch (err) {
            error.OutOfMemory => {},
            else => return err,
        }
    }
}

test "DependencyGraph formatCycleError releases temporaries on allocator failure" {
    const files = [_]FileUnit{
        .{
            .path = "lib/cycle_a.zap",
            .stem = "cycle_a",
            .source = "",
            .defines_types = &.{},
            .defines_structs = &.{"CycleA"},
            .references_types = &.{},
            .references_structs = &.{"CycleB"},
            .has_main = false,
        },
        .{
            .path = "lib/cycle_b.zap",
            .stem = "cycle_b",
            .source = "",
            .defines_types = &.{},
            .defines_structs = &.{"CycleB"},
            .references_types = &.{},
            .references_structs = &.{"CycleA"},
            .has_main = false,
        },
    };
    const cycle_a_edges = [_]usize{1};
    const cycle_b_edges = [_]usize{0};
    const edge_lists = [_][]const usize{ &cycle_a_edges, &cycle_b_edges };
    const graph = DependencyGraph{
        .allocator = std.testing.allocator,
        .files = &files,
        .edges = &edge_lists,
    };

    for (0..24) |fail_index| {
        var failing_allocator = std.testing.FailingAllocator.init(std.testing.allocator, .{
            .fail_index = fail_index,
        });
        const allocator = failing_allocator.allocator();

        const message = graph.formatCycleError(allocator) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer allocator.free(message);

        try std.testing.expect(std.mem.indexOf(u8, message, "lib/cycle_a.zap depends on lib/cycle_b.zap") != null);
        try std.testing.expect(std.mem.indexOf(u8, message, "lib/cycle_b.zap depends on lib/cycle_a.zap") != null);
    }
}
