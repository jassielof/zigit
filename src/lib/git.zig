//! Git operations using bare clone + worktree strategy.
//!
//! All git interaction is via `std.process.Child` shelling out to the `git`
//! binary. No C library binding is used.

const std = @import("std");
const vereda = @import("vereda");
const io_util = @import("io_util.zig");
const Allocator = std.mem.Allocator;

fn io() std.Io {
    return io_util.defaultIo();
}

fn cwdOption(cwd: ?[]const u8) std.process.Child.Cwd {
    return if (cwd) |c| .{ .path = c } else .inherit;
}

pub const GitError = error{
    GitNotFound,
    CommandFailed,
    ParseError,
    OutOfMemory,
};

pub const RefKind = enum {
    branches,
    local_branches,
    tags,
};

pub const RefInfo = struct {
    name: []u8,
    commit: []u8,

    pub fn deinit(self: *RefInfo, allocator: Allocator) void {
        allocator.free(self.name);
        allocator.free(self.commit);
    }
};

/// Parsed components of a git remote URL.
pub const ParsedUrl = struct {
    host: []const u8,
    owner: []const u8,
    repo: []const u8,

    pub fn deinit(self: *const ParsedUrl, allocator: Allocator) void {
        allocator.free(self.host);
        allocator.free(self.owner);
        allocator.free(self.repo);
    }
};

/// Parse a git URL into (host, owner, repo).
///
/// Handles:
///   https://github.com/owner/repo
///   https://github.com/owner/repo.git
///   git@github.com:owner/repo.git
///   github.com/owner/repo
///   gh/owner/repo
pub fn parseUrl(allocator: Allocator, url: []const u8) !ParsedUrl {
    var work = url;
    var normalized_owned: ?[]u8 = null;
    defer if (normalized_owned) |b| allocator.free(b);

    if (std.mem.indexOfScalar(u8, work, '\\') != null) {
        const normalized = try allocator.dupe(u8, work);
        for (normalized) |*ch| {
            if (ch.* == '\\') ch.* = '/';
        }
        normalized_owned = normalized;
        work = normalized;
    }

    if (std.mem.startsWith(u8, work, "gh/")) {
        work = try std.fmt.allocPrint(allocator, "github.com/{s}", .{work[3..]});
        defer allocator.free(work);
    }

    // Strip trailing .git
    if (std.mem.endsWith(u8, work, ".git")) {
        work = work[0 .. work.len - 4];
    }

    if (std.mem.startsWith(u8, work, "git@")) {
        // git@host:owner/repo
        const after_at = work[4..];
        const colon = std.mem.indexOfScalar(u8, after_at, ':') orelse return error.ParseError;
        const host = after_at[0..colon];
        const rest = after_at[colon + 1 ..];
        const slash = std.mem.lastIndexOfScalar(u8, rest, '/') orelse return error.ParseError;
        return ParsedUrl{
            .host = try allocator.dupe(u8, host),
            .owner = try allocator.dupe(u8, rest[0..slash]),
            .repo = try allocator.dupe(u8, rest[slash + 1 ..]),
        };
    }

    if (std.mem.indexOf(u8, work, "://")) |proto_end| {
        const after_proto = work[proto_end + 3 ..];
        const first_slash = std.mem.indexOfScalar(u8, after_proto, '/') orelse return error.ParseError;
        const host = after_proto[0..first_slash];
        const path = after_proto[first_slash + 1 ..];
        const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return error.ParseError;
        return ParsedUrl{
            .host = try allocator.dupe(u8, host),
            .owner = try allocator.dupe(u8, path[0..slash]),
            .repo = try allocator.dupe(u8, path[slash + 1 ..]),
        };
    }

    // host/owner/repo shorthand without protocol
    {
        const first_slash = std.mem.indexOfScalar(u8, work, '/') orelse return error.ParseError;
        const host = work[0..first_slash];
        const path = work[first_slash + 1 ..];
        const slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return error.ParseError;
        return ParsedUrl{
            .host = try allocator.dupe(u8, host),
            .owner = try allocator.dupe(u8, path[0..slash]),
            .repo = try allocator.dupe(u8, path[slash + 1 ..]),
        };
    }
}

/// Classified install source: remote shorthand/URL vs existing directory.
pub const InstallTarget = union(enum) {
    remote: ParsedUrl,
    /// Absolute filesystem path; caller frees with `allocator.free`.
    local: []u8,
};

fn remoteInstallTargetForm(t: []const u8) bool {
    if (std.mem.indexOf(u8, t, "://") != null) return true;
    if (std.mem.startsWith(u8, t, "git@")) return true;
    if (std.mem.startsWith(u8, t, "gh/")) return true;
    return false;
}

/// Resolve `zigit install <target>`: remote URL/shorthand, or an existing directory path.
pub fn resolveInstallTarget(allocator: Allocator, raw: []const u8) !InstallTarget {
    const t = std.mem.trim(u8, raw, " \t\r\n");
    if (t.len == 0) return error.ParseError;

    if (remoteInstallTargetForm(t)) {
        return .{ .remote = try parseUrl(allocator, t) };
    }

    const abs_z = std.Io.Dir.cwd().realPathFileAlloc(io(), t, allocator) catch {
        return .{ .remote = try parseUrl(allocator, t) };
    };
    const abs_path = abs_z[0..abs_z.len];
    errdefer allocator.free(abs_path);

    {
        var dir = std.Io.Dir.cwd().openDir(io(), abs_path, .{}) catch {
            allocator.free(abs_path);
            return .{ .remote = try parseUrl(allocator, t) };
        };
        dir.close(io());
    }

    return .{ .local = try allocator.dupe(u8, abs_path) };
}

/// `git rev-parse HEAD` in `repo_path`, or the placeholder `"local"` when not a git checkout.
pub fn revParseHeadOrLocal(allocator: Allocator, repo_path: []const u8) ![]u8 {
    return run(allocator, null, &.{ "-C", repo_path, "rev-parse", "HEAD" }) catch
        try allocator.dupe(u8, "local");
}

/// Normalize accepted remote shorthand into canonical HTTPS URL ending in .git.
pub fn canonicalRemoteUrl(allocator: Allocator, raw: []const u8) ![]u8 {
    const parsed = try parseUrl(allocator, raw);
    defer parsed.deinit(allocator);
    return std.fmt.allocPrint(allocator, "https://{s}/{s}/{s}.git", .{ parsed.host, parsed.owner, parsed.repo });
}

/// Run `git` with stdin ignored and stdout/stderr inherited so fetch, clone,
/// submodule, and similar commands show live progress.
pub fn runInherit(allocator: Allocator, cwd: ?[]const u8, args: []const []const u8) !void {
    var argv = try std.ArrayList([]const u8).initCapacity(allocator, args.len + 1);
    defer argv.deinit(allocator);
    try argv.append(allocator, "git");
    for (args) |arg| try argv.append(allocator, arg);

    var child = std.process.spawn(io(), .{
        .argv = argv.items,
        .cwd = cwdOption(cwd),
        .stdin = .ignore,
        .stdout = .inherit,
        .stderr = .inherit,
    }) catch return GitError.CommandFailed;
    const term = child.wait(io()) catch return GitError.CommandFailed;

    switch (term) {
        .exited => |code| if (code != 0) return GitError.CommandFailed,
        else => return GitError.CommandFailed,
    }
}

/// Run a git command and return trimmed stdout. Caller owns the returned slice.
pub fn run(allocator: Allocator, cwd: ?[]const u8, args: []const []const u8) ![]u8 {
    var argv = try std.ArrayList([]const u8).initCapacity(allocator, args.len + 1);
    defer argv.deinit(allocator);
    try argv.append(allocator, "git");
    for (args) |arg| try argv.append(allocator, arg);

    const result = std.process.run(allocator, io(), .{
        .argv = argv.items,
        .cwd = cwdOption(cwd),
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    }) catch return GitError.CommandFailed;
    defer allocator.free(result.stderr);
    defer allocator.free(result.stdout);

    switch (result.term) {
        .exited => |code| if (code != 0) return GitError.CommandFailed,
        else => return GitError.CommandFailed,
    }

    return allocator.dupe(u8, std.mem.trim(u8, result.stdout, " \r\n\t"));
}

/// Like `run` but also captures stderr, returned alongside stdout. Caller owns both.
pub const RunResult = struct {
    stdout: []u8,
    stderr: []u8,
    exit_code: u8,

    pub fn deinit(self: *RunResult, allocator: Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

pub fn runCapture(allocator: Allocator, cwd: ?[]const u8, args: []const []const u8) !RunResult {
    var argv = try std.ArrayList([]const u8).initCapacity(allocator, args.len + 1);
    defer argv.deinit(allocator);
    try argv.append(allocator, "git");
    for (args) |arg| try argv.append(allocator, arg);

    const result = std.process.run(allocator, io(), .{
        .argv = argv.items,
        .cwd = cwdOption(cwd),
        .stdout_limit = .limited(4 * 1024 * 1024),
        .stderr_limit = .limited(4 * 1024 * 1024),
    }) catch return GitError.CommandFailed;

    const exit_code: u8 = switch (result.term) {
        .exited => |code| code,
        else => 127,
    };

    return RunResult{
        .stdout = result.stdout,
        .stderr = result.stderr,
        .exit_code = exit_code,
    };
}

/// Perform a bare shallow clone.
///
/// git clone --bare --depth 1 --single-branch [--branch <ref>] <url> <dest>
pub fn cloneBare(allocator: Allocator, url: []const u8, dest: []const u8, ref: ?[]const u8) !void {
    // Ensure parent directory exists
    const parent = std.fs.path.dirname(dest) orelse ".";
    try vereda.fs.mkdirAll(parent);

    var args = try std.ArrayList([]const u8).initCapacity(allocator, 10);
    defer args.deinit(allocator);

    try args.append(allocator, "clone");
    try args.append(allocator, "--bare");
    try args.append(allocator, "--depth");
    try args.append(allocator, "1");
    try args.append(allocator, "--single-branch");
    if (ref) |r| {
        try args.append(allocator, "--branch");
        try args.append(allocator, r);
    }
    try args.append(allocator, url);
    try args.append(allocator, dest);

    runInherit(allocator, null, args.items) catch return GitError.CommandFailed;

    // Auto-detect remote HEAD so defaultBranch() can find it later.
    // In a bare shallow clone with --single-branch, this metadata might be missing.
    const set_head = run(allocator, null, &.{ "-C", dest, "remote", "set-head", "-a", "origin" }) catch {
        // Ignore failures; not all remotes support this
        return;
    };
    allocator.free(set_head);
}

/// Fetch a ref into an existing bare repo.
///
/// git -C <bare_path> fetch --depth 1 origin <ref>
pub fn fetch(allocator: Allocator, bare_path: []const u8, ref: []const u8) !void {
    try runInherit(allocator, null, &.{ "-C", bare_path, "fetch", "--depth", "1", "origin", ref });
}

/// Resolve a ref to a full SHA. Caller owns the returned string.
pub fn revParse(allocator: Allocator, bare_path: []const u8, ref: []const u8) ![]u8 {
    return run(allocator, null, &.{ "-C", bare_path, "rev-parse", ref });
}

/// Get the remote default branch (e.g. "main" or "master"). Caller owns result.
///
/// Resolution order:
///  1. The repo's own HEAD symref → `refs/heads/<branch>` (always works for bare clones).
///  2. `refs/remotes/origin/HEAD` → `refs/remotes/origin/<branch>` (set by `remote set-head`).
///  3. First entry in `refs/remotes` (non-bare repos with remote-tracking refs).
///  4. First entry in `refs/heads` (bare clone fallback).
pub fn defaultBranch(allocator: Allocator, bare_path: []const u8) ![]u8 {
    // 1. Bare-clone HEAD: `ref: refs/heads/main`
    if (run(allocator, null, &.{ "-C", bare_path, "symbolic-ref", "HEAD" })) |head| {
        defer allocator.free(head);
        const prefix = "refs/heads/";
        if (std.mem.startsWith(u8, head, prefix) and head.len > prefix.len) {
            return allocator.dupe(u8, head[prefix.len..]);
        }
    } else |_| {}

    // 2. Remote HEAD set by `git remote set-head -a origin`
    if (run(allocator, null, &.{ "-C", bare_path, "symbolic-ref", "refs/remotes/origin/HEAD" })) |sym| {
        defer allocator.free(sym);
        const prefix = "refs/remotes/origin/";
        if (std.mem.startsWith(u8, sym, prefix) and sym.len > prefix.len) {
            return allocator.dupe(u8, sym[prefix.len..]);
        }
    } else |_| {}

    // 3. First remote-tracking branch (non-bare repos)
    if (listRemoteRefs(allocator, bare_path, .branches)) |remote_refs| {
        defer {
            for (remote_refs) |*r| r.deinit(allocator);
            allocator.free(remote_refs);
        }
        for (remote_refs) |r| {
            if (std.mem.endsWith(u8, r.name, "/HEAD")) continue;
            const slash = std.mem.indexOfScalar(u8, r.name, '/') orelse continue;
            return allocator.dupe(u8, r.name[slash + 1 ..]);
        }
    } else |_| {}

    // 4. First local branch (bare clone where refs/remotes is empty)
    const local_refs = try listRemoteRefs(allocator, bare_path, .local_branches);
    defer {
        for (local_refs) |*r| r.deinit(allocator);
        allocator.free(local_refs);
    }
    for (local_refs) |r| {
        return allocator.dupe(u8, r.name);
    }

    return error.ParseError;
}

/// Return refs from `git for-each-ref` for branches or tags.
/// The returned list and each entry's buffers are owned by the caller.
pub fn listRemoteRefs(allocator: Allocator, bare_path: []const u8, kind: RefKind) ![]RefInfo {
    const format = "%(refname:short)|%(objectname)";
    const pattern = switch (kind) {
        .branches => "refs/remotes",
        .local_branches => "refs/heads",
        .tags => "refs/tags",
    };

    const output = try run(allocator, null, &.{ "-C", bare_path, "for-each-ref", "--sort=-committerdate", "--format", format, pattern });
    defer allocator.free(output);

    var list = std.ArrayList(RefInfo).empty;
    defer list.deinit(allocator);

    var lines = std.mem.splitScalar(u8, output, '\n');
    while (lines.next()) |line_raw| {
        const line = std.mem.trim(u8, line_raw, " \r\t");
        if (line.len == 0) continue;

        const sep = std.mem.indexOfScalar(u8, line, '|') orelse continue;
        const ref_name = line[0..sep];
        const commit = std.mem.trim(u8, line[sep + 1 ..], " \r\t");
        if (commit.len == 0) continue;

        if (kind == .branches) {
            // Keep remote-qualified names explicit (e.g. origin/main, upstream/main).
            // Skip synthetic refs such as origin/HEAD and namespace-only refs like origin.
            if (std.mem.endsWith(u8, ref_name, "/HEAD")) continue;
            if (std.mem.indexOfScalar(u8, ref_name, '/') == null) continue;
        }

        try list.append(allocator, .{
            .name = try allocator.dupe(u8, ref_name),
            .commit = try allocator.dupe(u8, commit),
        });
    }

    return list.toOwnedSlice(allocator);
}

/// Add a worktree at `worktree_path` checked out at `commit`.
///
/// git -C <bare_path> worktree add <worktree_path> <commit>
pub fn worktreeAdd(allocator: Allocator, bare_path: []const u8, worktree_path: []const u8, commit: []const u8) !void {
    try runInherit(allocator, null, &.{ "-C", bare_path, "worktree", "add", "--detach", worktree_path, commit });
}

/// Attach HEAD in an existing worktree to a branch name at a specific commit.
/// This avoids detached-HEAD metadata in downstream builds while still building
/// the exact resolved commit.
///
/// git -C <worktree_path> checkout -B <branch> <commit>
pub fn checkoutBranchAtCommit(allocator: Allocator, worktree_path: []const u8, branch: []const u8, commit: []const u8) !void {
    const out = try run(allocator, null, &.{ "-C", worktree_path, "checkout", "-B", branch, commit });
    allocator.free(out);
}

/// Populate nested git submodules in a worktree (no-op when there are none).
///
/// git -C <worktree_path> submodule update --init --recursive
pub fn submoduleUpdateInit(allocator: Allocator, worktree_path: []const u8) !void {
    try runInherit(allocator, worktree_path, &.{ "submodule", "update", "--init", "--recursive" });
}

/// Remove a worktree from the bare repo.
///
/// git -C <bare_path> worktree remove --force <worktree_path>
pub fn worktreeRemove(allocator: Allocator, bare_path: []const u8, worktree_path: []const u8) void {
    const out = run(allocator, null, &.{ "-C", bare_path, "worktree", "remove", "--force", worktree_path }) catch return;
    allocator.free(out);
}

/// Prune stale worktree metadata from a bare repo.
pub fn worktreePrune(allocator: Allocator, bare_path: []const u8) void {
    const out = run(allocator, null, &.{ "-C", bare_path, "worktree", "prune" }) catch return;
    allocator.free(out);
}

/// Check whether a bare repo directory already exists.
pub fn bareExists(path: []const u8) bool {
    return vereda.fs.isDir(path);
}

/// Detect the binary name from a worktree.
/// Looks for build.zig and, if found, returns true + the exe name from the
/// worktree directory basename.
pub fn hasBuildZig(worktree_path: []const u8) bool {
    const io_handle = io();
    var dir = std.Io.Dir.cwd().openDir(io_handle, worktree_path, .{}) catch return false;
    defer dir.close(io_handle);
    const file = dir.openFile(io_handle, "build.zig", .{}) catch return false;
    file.close(io_handle);
    return true;
}
