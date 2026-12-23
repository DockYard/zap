//! One test per outcome, for build.zig's checks of selectable_test_runner.zig.

test "passes" {}

test "is skipped" {
    return error.SkipZigTest;
}

test "fails" {
    return error.TestUnexpectedResult;
}
