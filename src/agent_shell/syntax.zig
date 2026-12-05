//! Shell families differ in startup flags and syntax, not in the provider's argv.
const std = @import("std");
pub const Family = enum { posix, fish, csh, nushell, powershell };
pub fn family(shell: []const u8) ?Family {
    const base = std.fs.path.basename(shell);
    for ([_][]const u8{ "zsh", "bash", "sh", "dash", "ksh" }) |name| if (std.mem.eql(u8, base, name)) return .posix;
    if (std.mem.eql(u8, base, "fish")) return .fish;
    if (std.mem.eql(u8, base, "csh") or std.mem.eql(u8, base, "tcsh")) return .csh;
    if (std.mem.eql(u8, base, "nu")) return .nushell;
    if (std.mem.eql(u8, base, "pwsh") or std.mem.eql(u8, base, "pwsh-preview")) return .powershell;
    return null;
}
