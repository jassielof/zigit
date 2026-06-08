const std = @import("std");
const fangz = @import("fangz");
const commands = @import("commands/commands.zig");

pub fn main(init: std.process.Init) anyerror!void {
    var app = try fangz.App.init(init.gpa, init.io, .{
        .description = "Zig CLI tool manager — install, build, and update tools from Git repositories",
    });
    defer app.deinit();

    const root = app.root();
    root.setHelpOnEmptyArgs(true);

    try commands.setup(root);

    try app.executeProcess(init.minimal.args);
}
