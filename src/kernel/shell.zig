// src/kernel/shell.zig
//
// Simple line-oriented shell for Cadenza OS.
//
// Characteristics:
//   • No dynamic allocation beyond a supplied allocator
//   • Commands are statically registered in `commands`
//   • Input is provided by the terminal subsystem
//   • Commands receive tokenised arguments ([][]const u8)
//   • Output is written through kernel console/VGA facilities
//
// This module provides command registration, command dispatch,
// shell state management, and user-facing command implementations.

const std = @import("std");
const mem = @import("memory.zig");
const vga = @import("vga.zig");
const conv = @import("convert.zig");
const root = @import("kernel.zig");
const system = @import("system.zig");
const term = root.term;
const conf = @import("config.zig");
const codafs = @import("fs/coda_fs.zig");
const CodaFs = @import("fs/coda_fs.zig").CodaFs;
const bp = @import("fs/coda_fs.zig").breakpoint;
const coda_file = @import("fs/coda_file.zig");
const ata = @import("drivers/ata.zig");
const vitals = @import("vitals.zig");
const conductor = @import("conductor.zig");
const syscall = @import("syscall.zig");
const ui_prompt = @import("ui/prompt.zig");
const keyboard = @import("inputs/keyboard");
const irupts = @import("irupts.zig");
const scheduler = @import("scheduler.zig");
const task = @import("task.zig");
const bitmap = @import("bitmap.zig");
const memory = @import("memory.zig");
const serial = @import("drivers/serial.zig");
const binfmt = @import("binfmt.zig");
const address_space = @import("address_space.zig");
const fs_access = @import("fs_access.zig");

// --------------------------------
// Task registry
// --------------------------------

/// Mapping between shell-visible task names and task entry points.
const TaskRegistryEntry = struct {
    name: []const u8,
    entry: *const fn () callconv(.c) void,
};

const task_registry = [_]TaskRegistryEntry{
    .{ .name = "taskA", .entry = &task.taskA_main },
    .{ .name = "taskB", .entry = &task.taskB_main },
};

const DirEntry = coda_file.DirEntry;
const Directory = coda_file.Directory;

const FG = 15;
const BG = 0;

// Timing information used for command latency measurements.
var last_command_tick: u64 = 0;
var current_command_tick: u64 = 0;

// Temporary stack used by shell task-testing functionality.
//
// Must remain 16-byte aligned to satisfy x86_64 ABI requirements.
var test_task_stack: [4096]u8 align(16) = @splat(0);

// -----------------------------------------------------------------------------
//  GLOBAL SHELL STATE
// -----------------------------------------------------------------------------

/// Reusable token storage populated by command-line parsing.
var parse_tokens: [conf.MAX_ARGS][]const u8 = undefined;

/// Filesystem context used by shell commands.
var g_fs: *CodaFs = undefined;

/// Allocator provided during shell initialisation.
var g_allocator: std.mem.Allocator = undefined;

/// Current working directory metadata.
var g_cwd_lba: u64 = 0;
var g_cwd_blocks: u32 = 0;
var g_cwd_name: [32]u8 = undefined;

/// Length of the current working directory name.
///
/// Starts at 1 to represent the root directory "/".
var g_cwd_name_len: usize = 1;

/// Most recently observed command latency.
var last_latency: u64 = 0;

/// Previously executed shell command.
///
/// Used by predictive and behavioural systems such as the Conductor.
var last_command: conf.CommandID = .UNKNOWN;

/// Global anomaly flag used to communicate unusual system behaviour.
var anomaly_detected: bool = false;

// Dedicated per-command allocation area.
//
// Reset after each command so temporary allocations do not accumulate
// across command executions.
var cmd_buf: [64 * 1024]u8 = undefined;
var cmd_fba = std.heap.FixedBufferAllocator.init(&cmd_buf);

// -----------------------------------------------------------------------------
//  COMMAND REGISTRATION
// -----------------------------------------------------------------------------

/// Metadata describing a shell command.
const Command = struct {
    name: []const u8,
    desc: []const u8,
    func: *const fn ([][]const u8) void,
    id: conf.CommandID = .UNKNOWN,
    needs_arg: bool = false,
};

const commands = [_]Command{

    // Utility commands
    .{ .name = "help", .desc = "Show this help message", .func = cmd_help, .id = .UNKNOWN },
    .{ .name = "keys", .desc = "Show key and control functions help", .func = cmd_keys, .id = .UNKNOWN },
    .{ .name = "clear", .desc = "Clear the screen", .func = cmd_clear, .id = .UNKNOWN },
    .{ .name = "echo", .desc = "Print arguments", .func = cmd_echo, .id = .UNKNOWN },
    .{ .name = "history", .desc = "Show command history", .func = cmd_history, .id = .UNKNOWN },

    // System commands
    .{ .name = "shutdown", .desc = "Power off the machine", .func = cmd_shutdown, .id = .SHUTDOWN },
    .{ .name = "reboot", .desc = "Reboot the machine", .func = cmd_reboot, .id = .REBOOT },
    .{ .name = "vitals", .desc = "Display vitals", .func = cmd_vitals, .id = .VITALS },
    .{ .name = "version", .desc = "Display system version information", .func = cmd_version, .id = .VERSION },
    .{ .name = "uptime", .desc = "Display time elapsed since last boot", .func = cmd_uptime, .id = .UPTIME },
    .{ .name = "spawn", .desc = "Spawn a named task", .func = cmd_spawn, .id = .SPAWN, .needs_arg = true },

    // Filesystem / Conductor-tracked commands
    .{ .name = "ls", .desc = "List root directory", .func = cmd_ls, .id = .LS },
    .{ .name = "touch", .desc = "Create a file", .func = cmd_touch, .id = .TOUCH, .needs_arg = true },
    .{ .name = "edit", .desc = "Write data into file", .func = cmd_edit, .id = .EDIT, .needs_arg = true },
    .{ .name = "del", .desc = "Delete a file", .func = cmd_del, .id = .DEL },
    .{ .name = "stat", .desc = "Read file details", .func = cmd_stat, .id = .STAT, .needs_arg = true },
    .{ .name = "cat", .desc = "Print contents of file", .func = cmd_cat, .id = .CAT, .needs_arg = true },
    .{ .name = "rename", .desc = "Rename a file", .func = cmd_rename, .id = .RENAME },
    .{ .name = "mkdir", .desc = "Create a directory", .func = cmd_mkdir, .id = .MKDIR, .needs_arg = true },
    .{ .name = "cd", .desc = "Navigate to a folder", .func = cmd_cd, .id = .CD, .needs_arg = true },
    .{ .name = "mv", .desc = "Move a file", .func = cmd_mv, .id = .MOVE },
    .{ .name = "df", .desc = "Display free disk space", .func = cmd_df, .id = .DF },

    // Conductor / policy management
    .{ .name = "policy", .desc = "View/set system policy", .func = cmd_policy, .id = .POLICY },
};

// -----------------------------------------------------------------------------
//  ARGUMENT PARSING
// -----------------------------------------------------------------------------

/// Split a command line into shell tokens.
///
/// Supports:
///   • space-separated arguments
///   • quoted arguments containing spaces
///
/// Parsed tokens are stored in the shared parse_tokens buffer and
/// remain valid only until the next parse operation.
fn parseArgs(line: []const u8) [][]const u8 {
    var count: usize = 0;
    var i: usize = 0;

    while (i < line.len) {

        // Skip leading whitespace before the next token.
        while (i < line.len and line[i] == ' ') : (i += 1) {}
        if (i >= line.len) break;

        if (line[i] == '"') {

            // Quoted token: preserve embedded spaces until the
            // closing quote is reached.
            i += 1;
            const start = i;

            while (i < line.len and line[i] != '"') : (i += 1) {}

            parse_tokens[count] = line[start..i];

            if (i < line.len and line[i] == '"')
                i += 1;
        } else {

            // Unquoted token terminated by whitespace.
            const start = i;

            while (i < line.len and line[i] != ' ') : (i += 1) {}

            parse_tokens[count] = line[start..i];
        }

        count += 1;

        // Stop if the fixed token buffer is exhausted.
        if (count >= parse_tokens.len) break;
    }

    return parse_tokens[0..count];
}

/// Convert a command name into its CommandID.
///
/// Returns .UNKNOWN if the command is not registered.
fn getCmdId(name: []const u8) conf.CommandID {
    for (commands) |c| {
        if (mem.eqlNoSimd(u8, c.name, name))
            return c.id;
    }

    return .UNKNOWN;
}

// -----------------------------------------------------------------------------
//  PUBLIC ENTRY POINT
// -----------------------------------------------------------------------------

/// Start the interactive shell.
///
/// Binds the filesystem and allocator, initialises shell state,
/// enables interrupts, and enters the main command-processing loop.
pub fn run(fs: *CodaFs, allocator: std.mem.Allocator) void {
    g_fs = fs;
    fs_access.fs = fs;
    g_allocator = allocator;

    // Connect the Conductor to the live filesystem policy.
    conductor.init(&g_fs.superblock.policy);

    g_cwd_lba = fs.superblock.root_dir_extent_start;
    g_cwd_blocks = @intCast(fs.superblock.root_dir_extent_blocks);

    g_cwd_name[0] = '/';
    g_cwd_name_len = 1;

    loadComposer();
    term.setPredictor(shellPredictor);
    last_command = .UNKNOWN;

    // Enable hardware interrupts once shell, filesystem, and
    // supporting services are fully initialised.
    asm volatile ("sti");

    // Main shell loop.
    while (true) {
        var prompt_buf: [64]u8 = undefined;

        const current_dir = g_cwd_name[0..g_cwd_name_len];

        const prompt =
            std.fmt.bufPrint(
                &prompt_buf,
                "Cadenza {s}> ",
                .{current_dir},
            ) catch "Cadenza> ";

        vga.writeString(prompt, 3, 0);
        vga.updateCursorHardware();

        term.startNewLine();
        term.refresh();

        // Block until the terminal subsystem delivers a complete line.
        serial.writeString("SH-1: calling takeLine\n");
        const line = term.takeLine();
        serial.writeString("SH-2: takeLine returned\n");

        term.commitHistory();
        serial.writeString("SH-3: commitHistory done\n");

        execute(line);

        // Release the consumed line buffer before accepting input again.
        term.consumeLine();
    }
}

/// Parse, validate, and execute a shell command line.
fn execute(line: []const u8) void {
    serial.writeString("EX-0: execute entered\n");

    // Reset all temporary command allocations before execution.
    cmd_fba.reset();

    const current_time = irupts.ticks;
    const tokens = parseArgs(line);

    if (tokens.len == 0)
        return;

    const cmd_name = tokens[0];
    const current_cmd_id = getCmdId(cmd_name);

    var found = false;

    // 1. Command tempo monitoring.
    //
    // Excessively rapid command submission may indicate automation,
    // accidental repetition, or unusual operator behaviour.
    const is_too_fast = checkEntropy(current_time);

    if (is_too_fast) {
        switch (g_fs.superblock.policy) {
            .ADMIN => {
                vga.writeString(
                    "!! SECURITY: Command velocity too high.\n",
                    0x0C,
                    0,
                );

                vga.writeString(
                    "System locked for 5 seconds...\n",
                    0x07,
                    0,
                );

                irupts.sleep(500);

                vga.writeString(
                    "System unlocked. Proceed with caution.\n",
                    0x0A,
                    0,
                );

                return;
            },

            .DEV => {
                vga.writeString(
                    "Warning: High command velocity detected.\n",
                    0x0E,
                    0,
                );
            },

            .GAMING => {
                // Intentionally ignored.
                // High command throughput is expected.
            },
        }
    }

    // 2. Behavioural analysis.
    //
    // RECORD_HABIT returns 1 when the observed command transition
    // exceeds the configured surprise threshold.
    var is_anomalous = false;

    if (current_cmd_id != .UNKNOWN) {
        const result = syscall.call(
            .RECORD_HABIT,
            @backingInt(last_command),
            @backingInt(current_cmd_id),
        );

        is_anomalous = (result == 1);
    }

    // 3. Policy-based safety checks.
    const is_critical = switch (g_fs.superblock.policy) {
        .ADMIN => (current_cmd_id == .DEL or current_cmd_id == .SHUTDOWN),
        .DEV => (current_cmd_id == .SHUTDOWN or current_cmd_id == .DEL),
        .GAMING => (current_cmd_id == .DEL),
    };

    // Delete operations always require confirmation.
    const force_prompt = (current_cmd_id == .DEL);

    if (is_critical or is_anomalous or force_prompt) {

        // Tailor the confirmation prompt to the reason it was triggered.
        const msg =
            if (is_critical)
                "!! SAFETY: Confirm critical action?"
            else
                "Unusual sequence detected. Proceed?";

        if (!ui_prompt.confirm(msg)) {
            vga.writeString("Action cancelled.\n", 0x07, 0);
            return;
        }

        // Reinforce newly accepted behaviour so repeated use becomes
        // progressively less surprising.
        if (is_anomalous) {
            _ = syscall.call(
                .RECORD_HABIT,
                @backingInt(last_command),
                @backingInt(current_cmd_id),
            );

            vga.writeString("Habit updated.\n", 0x07, 0);
        }
    }

    // 4. Command dispatch.
    for (commands) |c| {
        if (mem.eqlNoSimd(u8, c.name, cmd_name)) {
            c.func(tokens);
            found = true;
            break;
        }
    }

    // 5. Post-execution updates.
    if (found and current_cmd_id != .UNKNOWN) {

        // Record the command so future executions can evaluate
        // command-to-command transitions.
        last_command = current_cmd_id;

        // Persist behavioural learning only while the Conductor
        // considers the system healthy.
        const current_tempo =
            syscall.call(.GET_TEMPO, 0, 0);

        if (current_tempo ==
            @backingInt(conductor.ConductorState.Optimal))
        {
            saveComposer() catch |err| {
                vga.writeString("saveComposer FAILED: ", 12, 0);
                vga.writeString(@errorName(err), 12, 0);
            };
        }
    } else if (!found) {
        vga.writeString("Unknown command.\n", 0x07, 0);
    }
}

// -----------------------------------------------------------------------------
//  UTILITY COMMANDS
// -----------------------------------------------------------------------------

/// Display the list of registered shell commands and a brief
/// description of each one.
fn cmd_help(_: [][]const u8) void {
    vga.writeString("Commands:", FG, BG);

    for (commands) |c| {
        vga.putChar('\n', FG, BG);
        vga.writeRaw("  ", FG, BG);
        vga.writeRaw(c.name, FG, BG);
        vga.writeRaw(" - ", FG, BG);
        vga.writeRaw(c.desc, FG, BG);
    }

    vga.putChar('\n', FG, BG);
    vga.putChar('\n', FG, BG);
}

/// Display available keyboard navigation and editing shortcuts.
fn cmd_keys(_: [][]const u8) void {
    vga.writeString("Keyboard shortcuts:", FG, BG);

    const shortcuts = [_][]const u8{
        "  Esc        Cancel the current line",
        "  Tab        Insert 4 spaces",
        "  < >        Move cursor left/right",
        "  ^ v        Browse history",
        "  Home       Move to start of line",
        "  End        Move to end of line",
    };

    for (shortcuts) |s| {
        vga.putChar('\n', FG, BG);
        vga.writeRaw(s, FG, BG);
    }

    vga.putChar('\n', FG, BG);
    vga.putChar('\n', FG, BG);

    vga.writeString("Ctrl shortcuts:", FG, BG);

    const ctrls = [_][]const u8{
        "  Ctrl-A     Move to start of line",
        "  Ctrl-E     Move to end of line",
        "  Ctrl-U     Delete from cursor to start",
        "  Ctrl-K     Delete from cursor to end",
        "  Ctrl-W     Delete previous word",
        "  Ctrl-L     Clear screen",
        "  Ctrl-C     Abort current line",
    };

    for (ctrls) |s| {
        vga.putChar('\n', FG, BG);
        vga.writeRaw(s, FG, BG);
    }

    vga.putChar('\n', FG, BG);
}

/// Clear the VGA display.
fn cmd_clear(_: [][]const u8) void {
    vga.clearScreen(FG, BG);
}

/// Echo all supplied arguments back to the terminal.
fn cmd_echo(args: [][]const u8) void {
    var i: usize = 1;

    while (i < args.len) : (i += 1) {
        const word = args[i];

        var j: usize = 0;
        while (j < word.len) : (j += 1) {
            vga.putChar(word[j], FG, BG);
        }

        if (i + 1 < args.len) {
            vga.putChar(' ', FG, BG);
        }
    }

    vga.putChar('\n', FG, BG);
}

/// Display the current shell command history.
fn cmd_history(_: [][]const u8) void {
    if (term.history_len == 0) {
        vga.writeString("No history\n", FG, BG);
        return;
    }

    var i: usize = 0;

    while (i < term.history_len) : (i += 1) {
        if (term.getHistoryEntry(i)) |line| {
            vga.writeString(line, FG, BG);
            vga.putChar('\n', BG, FG);
        }
    }
}

// Not registered as a user command.
// Retained as a simple shell output test utility.
fn cmd_test(_: [][]const u8) void {
    var i: usize = 0;

    while (i < 100) : (i += 1) {
        vga.putChar('#', FG, BG);
    }

    vga.putChar('\n', FG, BG);
}

// -----------------------------------------------------------------------------
//  SYSTEM COMMANDS
// -----------------------------------------------------------------------------

/// Power off the machine.
fn cmd_shutdown(_: [][]const u8) void {
    vga.writeString("Shutting down...\n", FG, BG);
    system.shutdown();
}

/// Reboot the machine.
fn cmd_reboot(_: [][]const u8) void {
    vga.writeString("Rebooting...\n", FG, BG);
    system.reboot();
}

/// Display current system telemetry collected by the vitals subsystem.
fn cmd_vitals(tokens: [][]const u8) void {
    _ = tokens;

    var buf: [128]u8 = undefined;

    const line1 =
        std.fmt.bufPrint(
            &buf,
            "Total Disk Cycles: {d}\n",
            .{vitals.current_vitals.disk_cycles},
        ) catch "Error\n";

    vga.writeString(line1, 15, 0);

    const line2 =
        std.fmt.bufPrint(
            &buf,
            "Last Read Latency: {d} cycles\n",
            .{vitals.current_vitals.last_read_latency},
        ) catch "Error\n";

    vga.writeString(line2, 16, 0);
}

/// Display kernel version and build information.
fn cmd_version(args: [][]const u8) void {
    _ = args;

    const dirty_suffix =
        if (conf.build.git_dirty)
            "-dirty"
        else
            "";

    var buf: [128]u8 = undefined;

    const version_str =
        std.fmt.bufPrint(
            &buf,
            "Cadenza OS {d}.{d}.{d}+{s}{s}\nBuilt: {s}\n",
            .{
                conf.Version.major,
                conf.Version.minor,
                conf.Version.patch,
                conf.build.git_hash,
                dirty_suffix,
                conf.build.timestamp,
            },
        ) catch return;

    vga.writeString(version_str, 11, 0);

    vga.writeString("Kernel: Zig 0.17.1\n", 7, 0);
    vga.writeString("Predictive Shell: Phase 1 Context-Aware\n", 10, 0);
}

fn cmd_uptime(tokens: [][]const u8) void {
    _ = tokens;

    const total_seconds = @as(u32, @intCast(irupts.ticks / 100));

    const h = total_seconds / 3600;
    const m = (total_seconds % 3600) / 60;
    const s = total_seconds % 60;

    // Build the entire uptime string in a temporary buffer so it can
    // be written with a single VGA operation.
    var line_buf: [80]u8 = undefined;
    var pos: usize = 0;

    // Append the fixed prefix.
    const prefix = "Uptime: ";
    @memcpy(line_buf[pos .. pos + prefix.len], prefix);
    pos += prefix.len;

    var num_buf: [16]u8 = undefined;

    // Append hours when non-zero.
    if (h > 0) {
        const str = conv.u32ToStr(&num_buf, h);
        @memcpy(line_buf[pos .. pos + str.len], str);
        pos += str.len;

        line_buf[pos] = 'h';
        pos += 1;
        line_buf[pos] = ' ';
        pos += 1;
    }

    // Append minutes when relevant.
    if (m > 0 or h > 0) {
        const str = conv.u32ToStr(&num_buf, m);
        @memcpy(line_buf[pos .. pos + str.len], str);
        pos += str.len;

        line_buf[pos] = 'm';
        pos += 1;
        line_buf[pos] = ' ';
        pos += 1;
    }

    // Always display seconds.
    const s_str = conv.u32ToStr(&num_buf, s);
    @memcpy(line_buf[pos .. pos + s_str.len], s_str);
    pos += s_str.len;

    line_buf[pos] = 's';
    pos += 1;

    vga.writeString(line_buf[0..pos], 0x0F, 0);
}

// -----------------------------------------------------------------------------
//  FILESYSTEM COMMANDS
// -----------------------------------------------------------------------------

/// List the contents of the current directory or a supplied path.
fn cmd_ls(args: [][]const u8) void {
    const alloc = cmd_fba.allocator();

    var target_lba = g_cwd_lba;
    var target_blocks = g_cwd_blocks;

    if (args.len > 1) {

        // Resolve the requested path relative to the current directory.
        const result = g_fs.resolvePath(
            alloc,
            g_cwd_lba,
            args[1],
        ) catch |err| {
            vga.writeString("Error: ", 12, 0);
            vga.writeString(@errorName(err), 12, 0);
            vga.writeString("\n", 12, 0);
            return;
        };

        target_lba = result.lba;
        target_blocks = @intCast(result.blocks);

        if (!result.is_directory) {
            vga.writeString(
                "Error: Path is a file, not a directory.\n",
                12,
                0,
            );
            return;
        }
    }

    const entries =
        g_fs.listDir(
            alloc,
            target_lba,
            target_blocks,
        ) catch |err| {
            vga.writeString("ls failed: ", 12, 0);
            vga.writeString(@errorName(err), 12, 0);
            vga.putChar('\n', 15, 0);
            return;
        };

    if (entries.len == 0) {
        vga.writeString("(empty)\n", 7, 0);
        return;
    }

    for (entries) |entry| {
        const meta =
            g_fs.readFileMeta(
                alloc,
                entry.meta_extent.start_block,
            ) catch continue;

        if (meta.file_type == .Directory) {
            vga.writeString("[DIR]  ", 11, 0);
        } else {
            vga.writeString("[FILE] ", 15, 0);
        }

        const name = entry.name[0..entry.name_len];
        const color: u8 =
            if (meta.file_type == .Directory)
                11
            else
                15;

        for (name) |c| {
            vga.putChar(c, color, 0);
        }

        // Directory names are suffixed with '/' to distinguish them
        // from regular files in listings.
        if (meta.file_type == .Directory) {
            vga.putChar('/', 11, 0);
        }

        vga.putChar('\n', 15, 0);
    }
}

/// Create an empty file at the specified path.
fn cmd_touch(args: [][]const u8) void {
    if (args.len < 2) {
        vga.writeString("Usage: touch <path>\n", 0x07, 0);
        return;
    }

    const full_path = args[1];
    const last_slash_idx =
        std.mem.lastIndexOfScalar(u8, full_path, '/');

    var parent_lba: u64 = g_cwd_lba;
    var parent_blocks: u64 = g_cwd_blocks;
    var filename: []const u8 = full_path;

    if (last_slash_idx) |idx| {

        // Split the supplied path into parent directory and filename.
        const dir_part =
            if (idx == 0)
                "/"
            else
                full_path[0..idx];

        filename = full_path[idx + 1 ..];

        const result =
            g_fs.resolvePath(
                cmd_fba.allocator(),
                g_cwd_lba,
                dir_part,
            ) catch {
                vga.writeString(
                    "Error: Parent directory not found.\n",
                    0x0C,
                    0,
                );
                return;
            };

        parent_lba = result.lba;
        parent_blocks = @intCast(result.blocks);
    }

    g_fs.createFile(
        cmd_fba.allocator(),
        parent_lba,
        parent_blocks,
        filename,
    ) catch |err| {
        vga.writeString("Failed to create file: ", 0x0C, 0);
        vga.writeString(@errorName(err), 0x0C, 0);
        vga.writeString("\n", 0x07, 0);
    };
}

/// Display metadata for a file or directory.
fn cmd_stat(args: [][]const u8) void {
    if (args.len < 2) {
        vga.writeString("Usage: stat <filename>\n", FG, BG);
        return;
    }

    const alloc = cmd_fba.allocator();

    const filename = args[1];

    const lba = g_fs.findFile(alloc, g_cwd_lba, filename) catch {
        vga.writeString("File not found\n", FG, BG);
        return;
    };

    const meta = g_fs.readFileMeta(alloc, lba.meta_extent.start_block) catch {
        vga.writeString("Failed to read metadata\n", FG, BG);
        return;
    };

    var name_line: [64]u8 = undefined;

    const name_full =
        std.fmt.bufPrint(
            &name_line,
            "File: {s}",
            .{filename},
        ) catch "File: [name error]";

    vga.writeString(name_full, FG, BG);

    if (meta.file_type == .File) {
        vga.writeString("Type: Regular File", FG, BG);
    } else {
        vga.writeString("Type: Directory", FG, BG);
    }

    var size_num_buf: [16]u8 = undefined;
    const size_str =
        conv.u32ToStr(
            &size_num_buf,
            @intCast(meta.size_bytes),
        );

    var size_line: [64]u8 = undefined;
    @memset(&size_line, 0);

    const label = "Size: ";
    const suffix = " bytes";

    var cursor: usize = 0;

    @memcpy(size_line[cursor..label.len], label);
    cursor += label.len;

    @memcpy(
        size_line[cursor .. cursor + size_str.len],
        size_str,
    );
    cursor += size_str.len;

    @memcpy(
        size_line[cursor .. cursor + suffix.len],
        suffix,
    );
    cursor += suffix.len;

    vga.writeString(size_line[0..cursor], FG, BG);
}

/// Display the contents of a regular file.
fn cmd_cat(args: [][]const u8) void {
    if (args.len < 2) {
        vga.writeString("Usage: cat <filename>\n", FG, BG);
        return;
    }

    const alloc = cmd_fba.allocator();

    const filename = args[1];

    const entry = g_fs.findFile(
        alloc,
        g_cwd_lba,
        filename,
    ) catch {
        vga.writeString("Error: File not found\n", FG, BG);
        return;
    };

    const meta =
        g_fs.readFileMeta(
            alloc,
            entry.meta_extent.start_block,
        ) catch {
            vga.writeString(
                "Error: Could not read metadata\n",
                FG,
                BG,
            );
            return;
        };

    if (meta.file_type == .Directory) {
        vga.writeString(
            "Error: Cannot 'cat' a directory.\n",
            FG,
            BG,
        );
        return;
    }

    if (meta.size_bytes == 0) {
        vga.writeString("(File is empty)\n", FG, BG);
        return;
    }

    const buf = alloc.alloc(u8, conf.BLOCK_SIZE) catch return;

    var bytes_remaining = meta.size_bytes;

    // Walk each file extent and stream its contents directly
    // to the terminal.
    for (meta.extents[0..meta.extent_count]) |extent| {
        if (bytes_remaining == 0) break;

        var block_idx: u64 = 0;

        while (block_idx < extent.block_count and
            bytes_remaining > 0) : (block_idx += 1)
        {
            const current_lba =
                extent.start_block + block_idx;

            g_fs.device.readBlocks(
                g_fs.device.ctx,
                current_lba,
                buf,
            ) catch {
                vga.writeString(
                    "\nError: Disk read failure\n",
                    FG,
                    BG,
                );
                return;
            };

            // Only display valid file data from the final block.
            const chunk_size =
                if (bytes_remaining > conf.BLOCK_SIZE)
                    @as(usize, conf.BLOCK_SIZE)
                else
                    @as(usize, @intCast(bytes_remaining));

            vga.writeRaw(buf[0..chunk_size], FG, BG);

            bytes_remaining -= chunk_size;
        }
    }

    vga.writeString("\n", FG, BG);
}

/// Delete a file from the current directory.
///
/// Confirmation and policy checks are handled by the shell
/// execution layer before this command is invoked.
fn cmd_del(args: [][]const u8) void {
    if (args.len < 2) {
        vga.writeString("Usage: del <filename>\n", 15, 0);
        return;
    }

    const filename = args[1];

    g_fs.deleteFile(
        g_allocator,
        g_cwd_lba,
        filename,
    ) catch |err| {
        if (err == error.FileNotFound) {
            vga.writeString(
                "Error: File not found.\n",
                12,
                0,
            );
        } else {
            vga.writeString(
                "Error: Could not delete file.\n",
                12,
                0,
            );
        }
        return;
    };

    vga.writeString(
        "File deleted successfully.\n",
        10,
        0,
    );
}

/// Rename an entry in the current directory.
fn cmd_rename(args: [][]const u8) void {
    if (args.len < 3) {
        vga.writeString(
            "Usage: rename <old_name> <new_name>\n",
            15,
            0,
        );
        return;
    }

    const alloc = cmd_fba.allocator();

    const old_name = args[1];
    const new_name = args[2];

    const entries =
        g_fs.listDir(
            alloc,
            g_cwd_lba,
            g_cwd_blocks,
        ) catch {
            vga.writeString(
                "Error: Could not read directory.\n",
                12,
                0,
            );
            return;
        };

    var found = false;

    for (entries) |*e| {
        if (std.mem.eql(
            u8,
            e.name[0..e.name_len],
            old_name,
        )) {
            if (new_name.len > 64) {
                vga.writeString(
                    "Error: New name too long.\n",
                    12,
                    0,
                );
                return;
            }

            @memset(e.name[0..], 0);
            @memcpy(
                e.name[0..new_name.len],
                new_name,
            );

            e.name_len = @intCast(new_name.len);

            found = true;
            break;
        }
    }

    if (!found) {
        vga.writeString(
            "Error: File not found.\n",
            12,
            0,
        );
        return;
    }

    // Persist the updated directory entries.
    g_fs.saveDirectoryEntries(
        alloc,
        g_cwd_lba,
        entries,
    ) catch {
        vga.writeString(
            "Error: Failed to sync changes to disk.\n",
            12,
            0,
        );
        return;
    };

    vga.writeString(
        "Successfully renamed file.\n",
        10,
        0,
    );
}

/// Create a new directory in the current working directory.
fn cmd_mkdir(args: [][]const u8) void {
    if (args.len < 2) {
        vga.writeString(
            "Usage: mkdir <dirname>\n",
            15,
            0,
        );
        return;
    }

    const dir_name = args[1];

    g_fs.createEntry(
        cmd_fba.allocator(),
        g_cwd_lba,
        g_cwd_blocks,
        dir_name,
        .Directory,
    ) catch |err| {
        if (err == error.AlreadyExists) {
            vga.writeString(
                "Error: Name already taken.\n",
                12,
                0,
            );
        } else {
            vga.writeString(
                "Error: Could not create directory.\n",
                12,
                0,
            );
        }
        return;
    };

    vga.writeString(
        "Directory created successfully.\n",
        10,
        0,
    );
}

/// Change the current working directory.
fn cmd_cd(args: [][]const u8) void {
    if (args.len < 2) {
        vga.writeString(
            "Usage: cd <directory>\n",
            14,
            0,
        );
        return;
    }

    const alloc = cmd_fba.allocator();

    const path_str = args[1];

    const result =
        g_fs.resolvePath(
            alloc,
            g_cwd_lba,
            path_str,
        ) catch |err| {
            if (err == error.PathNotFound) {
                vga.writeString(
                    "Error: Directory not found.\n",
                    12,
                    0,
                );
            } else {
                vga.writeString(
                    "Error: Invalid path.\n",
                    12,
                    0,
                );
            }
            return;
        };

    if (result.is_directory) {
        g_cwd_lba = result.lba;
        g_cwd_blocks = @intCast(result.blocks);

        // Update the prompt path displayed to the user.
        if (path_str[0] == '/') {

            // Absolute path.
            const copy_len =
                if (path_str.len > 30)
                    30
                else
                    path_str.len;

            @memcpy(
                g_cwd_name[0..copy_len],
                path_str[0..copy_len],
            );

            g_cwd_name_len = copy_len;
        } else if (std.mem.eql(u8, path_str, ".") or
            std.mem.eql(u8, path_str, ".."))
        {

            // Prompt reconstruction for "." and ".." is handled elsewhere.
        } else {

            // Relative path beneath the current prompt location.
            if (g_cwd_name_len == 1 and g_cwd_name[0] == '/') {
                const copy_len =
                    if (path_str.len > 29)
                        29
                    else
                        path_str.len;

                @memcpy(
                    g_cwd_name[1 .. 1 + copy_len],
                    path_str[0..copy_len],
                );

                g_cwd_name_len = 1 + copy_len;
            } else {
                if (g_cwd_name_len + path_str.len + 1 < 31) {
                    g_cwd_name[g_cwd_name_len] = '/';

                    @memcpy(
                        g_cwd_name[g_cwd_name_len + 1 .. g_cwd_name_len + 1 + path_str.len],
                        path_str,
                    );

                    g_cwd_name_len += (1 + path_str.len);
                }
            }
        }

        vga.writeString(
            "Changed directory.\n",
            10,
            0,
        );
    } else {
        vga.writeString(
            "Error: Target is a file, not a directory.\n",
            12,
            0,
        );
    }
}

/// Move a directory entry from one directory to another.
fn cmd_mv(args: [][]const u8) void {
    if (args.len < 3) {
        vga.writeString(
            "Usage: mv <source_path> <dest_dir>\n",
            15,
            0,
        );
        return;
    }

    const alloc = cmd_fba.allocator();

    const src_path = args[1];
    const dest_path = args[2];

    var src_dir_path: []const u8 = ".";
    var src_filename: []const u8 = src_path;

    // Split the source path into parent directory and filename.
    if (std.mem.lastIndexOfScalar(u8, src_path, '/')) |idx| {
        src_dir_path = src_path[0..idx];
        src_filename = src_path[idx + 1 ..];

        if (src_dir_path.len == 0)
            src_dir_path = "/";
    }

    const src_parent =
        g_fs.resolvePath(
            alloc,
            g_cwd_lba,
            src_dir_path,
        ) catch {
            vga.writeString(
                "Error: Source directory not found.\n",
                12,
                0,
            );
            return;
        };

    // Remove the entry from its current directory before inserting
    // it into the destination.
    const entry_to_move =
        g_fs.findAndRemoveEntry(
            alloc,
            src_parent.lba,
            @intCast(src_parent.blocks),
            src_filename,
        ) catch |err| {
            vga.writeString(
                "Error: Could not find source file: ",
                12,
                0,
            );

            vga.writeString(
                @errorName(err),
                12,
                0,
            );

            vga.putChar('\n', 15, 0);
            return;
        };

    const dest_resolve =
        g_fs.resolvePath(
            alloc,
            g_cwd_lba,
            dest_path,
        ) catch |err| {

            // Best-effort rollback.
            _ = g_fs.insertEntry(
                alloc,
                src_parent.lba,
                entry_to_move,
            ) catch {};

            vga.writeString(
                "Error: Dest resolution failed: ",
                12,
                0,
            );

            vga.writeString(
                @errorName(err),
                12,
                0,
            );

            vga.putChar('\n', 15, 0);
            return;
        };

    if (dest_resolve.is_directory) {
        g_fs.insertEntry(
            alloc,
            dest_resolve.lba,
            entry_to_move,
        ) catch |err| {

            // Best-effort rollback if insertion fails.
            _ = g_fs.insertEntry(
                alloc,
                src_parent.lba,
                entry_to_move,
            ) catch {};

            vga.writeString(
                "Insert failed: ",
                12,
                0,
            );

            vga.writeString(
                @errorName(err),
                12,
                0,
            );

            vga.putChar('\n', 15, 0);
            return;
        };

        vga.writeString(
            "Move successful!\n",
            10,
            0,
        );
    } else {

        // Restore the source entry if the destination is not a directory.
        _ = g_fs.insertEntry(
            alloc,
            src_parent.lba,
            entry_to_move,
        ) catch {};

        vga.writeString(
            "Error: Target is a file.\n",
            12,
            0,
        );
    }
}

/// Append text to a file, creating the file if it does not already exist.
fn cmd_edit(args: [][]const u8) void {
    if (args.len < 3) {
        vga.writeString("Usage: edit <filename> <text>\n", 15, 0);
        return;
    }

    const alloc = cmd_fba.allocator();

    const filename = args[1];

    // Reconstruct the text payload from all arguments following
    // the filename, preserving spaces between arguments.
    var text_buf: [conf.TERMINAL_LINE_SIZE]u8 align(16) = undefined;
    var current_pos: usize = 0;

    for (args[2..], 0..) |arg, i| {
        if (i > 0 and current_pos < text_buf.len) {
            text_buf[current_pos] = ' ';
            current_pos += 1;
        }

        const space_left = text_buf.len - current_pos;
        const copy_len =
            if (arg.len > space_left)
                space_left
            else
                arg.len;

        @memcpy(
            text_buf[current_pos .. current_pos + copy_len],
            arg[0..copy_len],
        );

        current_pos += copy_len;
    }

    const final_text = text_buf[0..current_pos];

    var meta_lba: u64 = 0;

    // Attempt to open the target file. If it does not exist,
    // create it before continuing.
    if (g_fs.findFile(alloc, g_cwd_lba, filename)) |entry| {
        meta_lba = entry.meta_extent.start_block;
    } else |_| {
        g_fs.createFile(
            cmd_fba.allocator(),
            g_cwd_lba,
            g_cwd_blocks,
            filename,
        ) catch {
            vga.writeString(
                "Error: Could not create file\n",
                12,
                0,
            );
            return;
        };

        const new_entry =
            g_fs.findFile(
                alloc,
                g_cwd_lba,
                filename,
            ) catch {
                vga.writeString(
                    "Error: File created but not found\n",
                    12,
                    0,
                );
                return;
            };

        meta_lba = new_entry.meta_extent.start_block;
    }

    var meta = g_fs.readFileMeta(
        alloc,
        meta_lba,
    ) catch {
        vga.writeString(
            "Error: Could not read metadata\n",
            12,
            0,
        );
        return;
    };

    const old_size = meta.size_bytes;
    const total_new_size = old_size + final_text.len;

    const total_blocks_needed =
        (total_new_size + conf.BLOCK_SIZE - 1) /
        conf.BLOCK_SIZE;

    // Grow the file until enough blocks exist to hold the
    // appended data.
    while (meta.extent_count < total_blocks_needed) {
        g_fs.addBlockToFile(g_allocator, &meta) catch |err| {
            if (err == error.FileAtMaximumSize) {
                vga.writeString(
                    "Warning: File capped at 4KB.\n",
                    14,
                    0,
                );
                break;
            }

            vga.writeString(
                "Error: Disk full.\n",
                12,
                0,
            );
            return;
        };
    }

    const block_buf =
        alloc.alloc(u8, conf.BLOCK_SIZE) catch return;

    var bytes_to_append = final_text.len;
    var write_offset: usize = old_size;

    // Append data block-by-block, preserving existing contents
    // already present in partially filled blocks.
    while (bytes_to_append > 0) {
        const block_idx =
            write_offset / conf.BLOCK_SIZE;

        const offset_in_block =
            write_offset % conf.BLOCK_SIZE;

        const target_lba =
            getLbaForBlock(meta, block_idx);

        g_fs.device.readBlocks(
            g_fs.device.ctx,
            target_lba,
            block_buf,
        ) catch {
            vga.writeString(
                "Error: Read failed\n",
                12,
                0,
            );
            return;
        };

        const space_in_block =
            conf.BLOCK_SIZE - offset_in_block;

        const copy_size =
            if (bytes_to_append > space_in_block)
                space_in_block
            else
                bytes_to_append;

        const source_start =
            final_text.len - bytes_to_append;

        @memcpy(
            block_buf[offset_in_block .. offset_in_block + copy_size],
            final_text[source_start .. source_start + copy_size],
        );

        g_fs.device.writeBlocks(
            g_fs.device.ctx,
            target_lba,
            block_buf,
        ) catch {
            vga.writeString(
                "Error: Write failed\n",
                12,
                0,
            );
            return;
        };

        write_offset += copy_size;
        bytes_to_append -= copy_size;
    }

    // Persist the updated logical file size.
    meta.size_bytes = @intCast(total_new_size);

    g_fs.writeBlockStruct(
        meta_lba,
        &meta,
        @sizeOf(coda_file.FileMeta),
    ) catch {
        vga.writeString(
            "Error: Metadata sync failed\n",
            12,
            0,
        );
        return;
    };

    vga.writeString(
        "Success: Data appended to Coda FS.\n",
        10,
        0,
    );
}

/// Display filesystem capacity and usage statistics.
fn cmd_df(args: [][]const u8) void {
    _ = args;

    const total = g_fs.superblock.total_blocks;
    const free = g_fs.space_manager.getFreeBlockCount();
    const used = total - free;

    var output_buf: [256]u8 = undefined;
    var pos: usize = 0;
    var n_buf: [21]u8 = undefined;

    // Total blocks.
    const s_total = conv.u64ToStr(&n_buf, total);

    @memcpy(
        output_buf[pos .. pos + 14],
        "CodaFS: Total ",
    );
    pos += 14;

    @memcpy(
        output_buf[pos .. pos + s_total.len],
        s_total,
    );
    pos += s_total.len;

    // Used blocks.
    const s_used = conv.u64ToStr(&n_buf, used);

    @memcpy(
        output_buf[pos .. pos + 8],
        " | Used ",
    );
    pos += 8;

    @memcpy(
        output_buf[pos .. pos + s_used.len],
        s_used,
    );
    pos += s_used.len;

    // Free blocks.
    const s_free = conv.u64ToStr(&n_buf, free);

    @memcpy(
        output_buf[pos .. pos + 8],
        " | Free ",
    );
    pos += 8;

    @memcpy(
        output_buf[pos .. pos + s_free.len],
        s_free,
    );
    pos += s_free.len;

    output_buf[pos] = '\n';
    pos += 1;

    vga.writeString(output_buf[0..pos], 0x0F, 0);
}

// -----------------------------------------------------------------------------
//  POLICY / COMPOSER COMMANDS
// -----------------------------------------------------------------------------

/// View or modify the active filesystem policy.
///
/// Policy changes are applied immediately and persisted to disk.
fn cmd_policy(args: [][]const u8) void {

    // Read-only mode: display the currently active policy.
    if (args.len < 2) {
        vga.writeString("Current Policy: ", 15, 0);

        switch (g_fs.superblock.policy) {
            .ADMIN => vga.writeString("Admin\n", 14, 0),
            .DEV => vga.writeString("Dev\n", 10, 0),
            .GAMING => vga.writeString("Gaming\n", 13, 0),
        }

        return;
    }

    const new_policy = args[1];
    var changed = false;

    // Update the in-memory policy state.
    if (std.mem.eql(u8, new_policy, "admin")) {
        g_fs.superblock.policy = .ADMIN;
        vga.writeString("Policy switched to Admin\n", 14, 0);
        changed = true;
    } else if (std.mem.eql(u8, new_policy, "dev")) {
        g_fs.superblock.policy = .DEV;
        vga.writeString("Policy switched to Dev\n", 10, 0);
        changed = true;
    } else if (std.mem.eql(u8, new_policy, "gaming")) {
        g_fs.superblock.policy = .GAMING;
        vga.writeString("Policy switched to Gaming\n", 13, 0);
        changed = true;
    } else {
        vga.writeString(
            "Unknown policy. Use: admin, dev, or gaming\n",
            12,
            0,
        );
        return;
    }

    if (changed) {

        // Persist behavioural learning state.
        saveComposer() catch {};

        // Persist the updated filesystem policy stored in the superblock.
        g_fs.syncSuperblock() catch {
            vga.writeString("Error: Sync failed\n", 0x0C, 0);
        };
    }
}

/// Block the shell until the given task has terminated.
///
/// Interrupts are masked while the task state is checked, then "sti; hlt"
/// re-enables them and halts in one step. The instruction after sti runs
/// before any pending interrupt is taken, so a wakeup cannot slip in
/// between the check and the halt.
fn waitForForegroundTask(id: usize) void {
    while (true) {
        asm volatile ("cli");

        if (!scheduler.manager.isAlive(id)) {
            asm volatile ("sti");
            return;
        }

        asm volatile ("sti; hlt");
    }
}

/// Spawn either a built-in task or a program loaded from the filesystem.
fn cmd_spawn(args: [][]const u8) void {
    serial.writeString("SPAWN-0: cmd_spawn entered\n");

    if (args.len < 2) {
        vga.writeString("Usage: spawn <taskname>\n", 15, 0);
        return;
    }

    const task_name = args[1];

    // First check the compile-time task registry for built-in tasks.
    for (task_registry) |entry| {
        if (std.mem.eql(u8, entry.name, task_name)) {
            asm volatile ("cli");

            var success: u8 = 1;

            _ = scheduler.manager.registerDynamicTask(
                entry.entry,
                null,
                0,
                &.{},
            ) catch {
                success = 0;
            };

            asm volatile ("sti");

            if (success == 0) {
                vga.writeString(
                    "Error: Could not spawn task\n",
                    12,
                    0,
                );
                return;
            }

            vga.writeString(
                "Spawned static task: ",
                10,
                0,
            );

            vga.writeString(task_name, 10, 0);
            vga.putChar('\n', 10, 0);

            return;
        }
    }

    // Fallback path: load a program image from the filesystem.
    var path_buf: [70]u8 = undefined;

    if (task_name.len > 64) {
        vga.writeString("Error: Name too long\n", 12, 0);
        return;
    }

    const path =
        std.fmt.bufPrint(
            &path_buf,
            "/{s}",
            .{task_name},
        ) catch return;

    const fs = g_fs;
    const allocator = cmd_fba.allocator();

    // Prevent task switches while program memory is being allocated
    // and populated.
    asm volatile ("cli");

    serial.writeString("SPAWN-B: findFile ok\n");

    // Locate the executable file.
    if (fs.findFile(
        allocator,
        fs.superblock.root_dir_extent_start,
        task_name,
    )) |entry| {
        serial.writeString("SPAWN-B: findFile ok\n");

        const real_meta =
            fs.readFileMeta(
                allocator,
                entry.meta_extent.start_block,
            ) catch |meta_err| {
                vga.writeString("readFileMeta failed: ", 12, 0);
                vga.writeString(@errorName(meta_err), 12, 0);
                vga.putChar('\n', 12, 0);

                asm volatile ("sti");
                return;
            };

        serial.writeString("SPAWN-C: readFileMeta ok\n");

        const file_size = real_meta.size_bytes;

        if (file_size < @sizeOf(binfmt.BinHeader)) {
            vga.writeString(
                "Error: file too small to be a program\n",
                12,
                0,
            );

            asm volatile ("sti");
            return;
        }

        // Allocate physically contiguous storage for the program image.
        const frames_needed =
            (file_size + bitmap.PAGE_SIZE - 1) /
            bitmap.PAGE_SIZE;

        const frame1 =
            bitmap.allocContiguous(frames_needed) orelse {
                vga.writeString(
                    "Error: Out of contiguous physical memory for task frames\n",
                    12,
                    0,
                );

                asm volatile ("sti");
                return;
            };

        serial.writeString("SPAWN-D: allocContiguous ok\n");

        const prog_ptr_phys: [*]u8 = @ptrFromInt(frame1);
        const prog_buf = prog_ptr_phys[0..file_size];

        const code_virt = memory.physToVirt(frame1);

        const code_mem_slice =
            (@as([*]u8, @ptrFromInt(code_virt)))[0 .. frames_needed * bitmap.PAGE_SIZE];

        // Load the executable image directly into the allocated memory.
        _ = fs.readFile(allocator, path, prog_buf) catch {
            vga.writeString(
                "Error: Failed to read binary from disk\n",
                12,
                0,
            );

            bitmap.freeContiguous(frame1, frames_needed);

            asm volatile ("sti");
            return;
        };

        serial.writeString("SPAWN-E: readFile ok\n");

        // Validate the executable header before execution.
        const hdr = binfmt.parse(prog_buf) catch |e| {
            vga.writeString(
                "Error: bad program header: ",
                12,
                0,
            );

            vga.writeString(@errorName(e), 12, 0);
            vga.putChar('\n', 12, 0);

            bitmap.freeContiguous(frame1, frames_needed);

            asm volatile ("sti");
            return;
        };

        if ((hdr.flags & binfmt.FLAG_USER_MODE) != 0) {
            // 1. createAddressSpace
            const pml4_phys = address_space.createAddressSpace() catch |err| {
                serial.writeString("SPAWN: createAddressSpace failed: ");
                serial.writeString(@errorName(err));
                serial.writeString("\n");
                bitmap.freeContiguous(frame1, frames_needed);
                asm volatile ("sti");
                return;
            };
            // 2. mapUserImage
            address_space.mapUserImage(pml4_phys, frame1, frames_needed) catch |err| {
                serial.writeString("SPAWN: mapUserImage failed: ");
                serial.writeString(@errorName(err));
                serial.writeString("\n");
                address_space.destroyAddressSpace(pml4_phys);
                bitmap.freeContiguous(frame1, frames_needed);
                asm volatile ("sti");
                return;
            };
            // 3. mapUserStack
            const stack_phys = address_space.mapUserStack(pml4_phys) catch |err| {
                serial.writeString("SPAWN: mapUserStack failed: ");
                serial.writeString(@errorName(err));
                serial.writeString("\n");
                address_space.destroyAddressSpace(pml4_phys);
                bitmap.freeContiguous(frame1, frames_needed);
                asm volatile ("sti");
                return;
            };
            // 4. registerUserTask
            const task_id = scheduler.manager.registerUserTask(
                code_mem_slice,
                frame1,
                0x10,
                pml4_phys,
                stack_phys,
                address_space.USER_STACK_FRAMES,
            ) catch |err| {
                serial.writeString("SPAWN: registerUserTask failed: ");
                serial.writeString(@errorName(err));
                serial.writeString("\n");
                bitmap.freeContiguous(stack_phys, address_space.USER_STACK_FRAMES);
                address_space.destroyAddressSpace(pml4_phys);
                bitmap.freeContiguous(frame1, frames_needed);
                asm volatile ("sti");
                return;
            };
            asm volatile ("sti");
            waitForForegroundTask(task_id);
            return;
        }

        // Convert entry_offset into an executable function pointer.
        const entry_fn: *const fn () callconv(.c) void =
            @ptrFromInt(
                @intFromPtr(prog_buf.ptr) +
                    hdr.entry_offset,
            );

        // Hand the program over to the scheduler.
        serial.writeString("SPAWN-F: calling registerDynamicTask\n");

        const slot = scheduler.manager.registerDynamicTask(
            entry_fn,
            code_mem_slice,
            frame1,
            args[1..],
        ) catch |e| {
            vga.writeString("Error: spawn rejected: ", 12, 0);
            vga.writeString(@errorName(e), 12, 0);
            vga.putChar('\n', 12, 0);

            bitmap.freeContiguous(frame1, frames_needed);

            asm volatile ("sti");
            return;
        };

        vga.writeString("Spawned dynamic disk task: ", 10, 0);
        vga.writeString(task_name, 10, 0);
        vga.writeString("\n", 10, 0);

        // Remember the id while interrupts are still masked.
        const task_id = scheduler.manager.tasks[slot].?.id;

        asm volatile ("sti");

        // Run the program in the foreground: the shell does not read the
        // keyboard or print a prompt until the program has exited, so the
        // program receives every keystroke through the read syscall.
        waitForForegroundTask(task_id);
        return;
    } else |find_err| {
        vga.writeString("findFile error: ", 14, 0);
        vga.writeString(@errorName(find_err), 14, 0);
        vga.putChar('\n', 14, 0);

        asm volatile ("sti");

        vga.writeString("Error: Unknown task or file '", 12, 0);
        vga.writeString(task_name, 12, 0);
        vga.writeString("'\n", 12, 0);
    }
}

// -----------------------------------------------------------------------------
//  COMPOSER / PREDICTION HELPERS
// -----------------------------------------------------------------------------

/// Translate a logical file block index into its backing disk LBA.
///
/// Walks the file's extent list and returns the physical block
/// corresponding to the requested logical block.
fn getLbaForBlock(meta: coda_file.FileMeta, block_index: u64) u64 {
    var blocks_seen: u64 = 0;

    for (meta.extents[0..meta.extent_count]) |extent| {
        if (block_index < blocks_seen + extent.block_count) {
            const offset_in_extent = block_index - blocks_seen;
            return extent.start_block + offset_in_extent;
        }

        blocks_seen += extent.block_count;
    }

    return 0;
}

/// Display simple context-sensitive command suggestions.
fn showSuggestion(tokens: [][]const u8) void {
    if (tokens.len == 0) return;

    const cmd = tokens[0];

    var buffer: [80]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buffer);

    const allocator = fba.allocator();

    const suggestion =
        if (std.mem.eql(u8, cmd, "mkdir") and tokens.len > 1)
            std.fmt.allocPrint(
                allocator,
                " [Heuristic: try 'cd {s}']\n",
                .{tokens[1]},
            ) catch " [Heuristic: try cd]\n"
        else if (std.mem.eql(u8, cmd, "ls"))
            " [Heuristic: use 'stat' for latency]\n"
        else
            " [Heuristic: system optimal]\n";

    vga.writeString(suggestion, 10, 0);
}

/// Predict the most likely next command based on the previously
/// executed command and the learned transition table.
pub fn predictNextCommand() []const u8 {
    const prev_idx = @backingInt(last_command);

    var best_weight: u16 = 0;
    var best_id_val: u8 = 0;

    for (conductor.transition_table[prev_idx], 0..) |weight, i| {
        if (weight > best_weight) {
            best_weight = weight;
            best_id_val = @intCast(i);
        }
    }

    // Fall back to a safe default when no command history exists.
    if (best_weight == 0)
        return "help";

    const best_id =
        @as(conf.CommandID, @fromBackingInt(@intCast(best_id_val)));

    for (commands) |c| {
        if (c.id == best_id and c.id != .UNKNOWN) {
            return c.name;
        }
    }

    return "help";
}

// Predictor callback registered with terminal.zig.
fn shellPredictor(input: []const u8) []const u8 {
    const table_size = conductor.transition_table.len;
    const prev_idx = @backingInt(last_command);

    if (prev_idx >= table_size)
        return "";

    // Empty-input mode.
    //
    // Suggest the most likely next command based purely on
    // previously learned command transitions.
    if (input.len == 0) {
        var top_score: u16 = 0;
        var top_idx: usize = 0;

        for (conductor.transition_table[prev_idx], 0..) |score, i| {
            if (score > top_score) {
                top_score = score;
                top_idx = i;
            }
        }

        // Only surface well-established habits.
        if (top_score > 5) {
            for (commands) |c| {
                if (@backingInt(c.id) == top_idx) {
                    return c.name;
                }
            }
        }

        return "";
    }

    // Typing mode.
    //
    // Provide ghost-text completion using a combination of
    // prefix matching and learned command habits.
    const is_admin =
        (g_fs.superblock.policy == .ADMIN);

    var best_score: i32 = -1;
    var best_match: ?[]const u8 = null;

    for (commands) |c| {

        // Fast reject for obvious non-matches.
        if (c.name.len <= input.len or
            c.name[0] != input[0])
            continue;

        if (std.mem.startsWith(u8, c.name, input)) {
            const tidx = @backingInt(c.id);

            var score: i32 = 0;

            if (tidx < table_size) {
                score = @intCast(
                    conductor.transition_table[prev_idx][tidx],
                );
            }

            // Weight behavioural history heavily so learned habits
            // outrank simple alphabetical matches.
            var effective_score = score * 10;

            // ADMIN mode favours diagnostics and policy-management
            // commands when scores are otherwise close.
            if (is_admin) {
                if (c.name[0] == 'v' or c.name[0] == 'p') {
                    if (std.mem.eql(u8, c.name, "vitals") or
                        std.mem.eql(u8, c.name, "policy"))
                    {
                        effective_score += 1000;
                    }
                }
            }

            if (effective_score > best_score) {
                best_score = effective_score;
                best_match = c.name;
            }
        }
    }

    if (best_match) |bm|
        return bm[input.len..];

    return "";
}

/// Return the strongest learned transition originating from `prev`.
///
/// A minimum threshold is applied so weak or incidental command usage
/// does not produce predictions.
fn getHighestTransition(prev: conf.CommandID) conf.CommandID {
    const prev_idx = @backingInt(prev);

    var best_id: conf.CommandID = .UNKNOWN;
    var max_val: u16 = 0;

    const threshold: u16 = 2;

    for (conductor.transition_table[prev_idx], 0..) |weight, i| {
        if (weight > max_val and weight >= threshold) {
            max_val = weight;
            best_id = @fromBackingInt(@intCast(i));
        }
    }

    return best_id;
}

/// Resolve a CommandID back to its shell command name.
fn getNameFromId(id: conf.CommandID) ?[]const u8 {
    for (commands) |cmd| {
        if (cmd.id == id)
            return cmd.name;
    }

    return null;
}

/// Persist the Conductor's transition table to /sys/composer.dat.
///
/// The file is created automatically on first use if the required
/// directory structure does not already exist.
fn saveComposer() !void {

    // Temporary allocator used for filesystem metadata operations.
    var scratch_buffer: [8192]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&scratch_buffer);

    const alloc = fba.allocator();

    const root_lba = g_fs.superblock.root_dir_extent_start;

    const sys_entry =
        g_fs.findFile(alloc, root_lba, "sys") catch |err| blk: {
            if (err == error.FileNotFound) {
                try g_fs.createEntry(
                    alloc,
                    root_lba,
                    1,
                    "sys",
                    .Directory,
                );

                break :blk try g_fs.findFile(
                    alloc,
                    root_lba,
                    "sys",
                );
            }

            return err;
        };

    const sys_meta =
        try g_fs.readFileMeta(
            alloc,
            sys_entry.meta_extent.start_block,
        );

    if (sys_meta.file_type != .Directory)
        return error.NotADirectory;

    const sys_meta_lba = sys_entry.meta_extent.start_block;

    const composer_entry =
        g_fs.findFile(
            alloc,
            sys_meta_lba,
            "composer.dat",
        ) catch |err| blk: {
            if (err == error.FileNotFound) {
                try g_fs.createFile(
                    alloc,
                    sys_meta_lba,
                    4,
                    "composer.dat",
                );

                const ce =
                    try g_fs.findFile(
                        alloc,
                        sys_meta_lba,
                        "composer.dat",
                    );

                var cm =
                    try g_fs.readFileMeta(
                        alloc,
                        ce.meta_extent.start_block,
                    );

                // Reserve space for the transition table.
                while (cm.extent_count < 4) {
                    try g_fs.addBlockToFile(alloc, &cm);
                }

                try g_fs.writeBlockStruct(
                    ce.meta_extent.start_block,
                    &cm,
                    @sizeOf(coda_file.FileMeta),
                );

                break :blk try g_fs.findFile(
                    alloc,
                    sys_meta_lba,
                    "composer.dat",
                );
            }

            return err;
        };

    var composer_meta =
        try g_fs.readFileMeta(
            alloc,
            composer_entry.meta_extent.start_block,
        );

    const data_lba =
        composer_meta.extents[0].start_block;

    const bytes =
        std.mem.sliceAsBytes(
            &conductor.transition_table,
        );

    // Write the learned transition data directly to disk.
    try g_fs.device.writeBlocks(
        g_fs.device.ctx,
        data_lba,
        bytes,
    );

    composer_meta.size_bytes = bytes.len;
    composer_meta.extents[0].block_count = 4;

    try g_fs.writeBlockStruct(
        composer_entry.meta_extent.start_block,
        &composer_meta,
        @sizeOf(@TypeOf(composer_meta)),
    );
}

/// Restore the Conductor transition table from /sys/composer.dat.
///
/// Missing files are treated as "no learned history".
fn loadComposer() void {
    const path_res =
        g_fs.resolvePath(
            g_allocator,
            g_fs.superblock.root_dir_extent_start,
            "/sys/composer.dat",
        ) catch return;

    const meta =
        g_fs.readFileMeta(
            g_allocator,
            path_res.lba,
        ) catch return;

    const data_lba =
        meta.extents[0].start_block;

    const bytes =
        std.mem.sliceAsBytes(
            &conductor.transition_table,
        );

    g_fs.device.readBlocks(
        g_fs.device.ctx,
        data_lba,
        bytes,
    ) catch return;
}

/// Reinforce an observed command transition.
///
/// Transition weights are capped to prevent unbounded growth.
fn rewardTransition(
    prev: conf.CommandID,
    curr: conf.CommandID,
) void {
    const p = @backingInt(prev);
    const c = @backingInt(curr);

    if (conductor.transition_table[p][c] < 255) {
        conductor.transition_table[p][c] += 1;
    }
}

// Prompt when unusual command sequences are detected.
fn challengeUser(cmd_name: []const u8) bool {
    vga.writeString(
        "\n[!] STABILITY WARNING: ",
        0x0E,
        0,
    );

    vga.writeString(cmd_name, 0x0F, 0);

    vga.writeString(
        " is unusual for this persona.\n",
        0x0E,
        0,
    );

    vga.writeString(
        "Allow execution? (y/n): ",
        0x07,
        0,
    );

    while (true) {
        const key = keyboard.getChar();

        if (key == 'y' or key == 'Y') {
            vga.writeString(
                "Confirmed.\n",
                0x0A,
                0,
            );
            return true;
        }

        if (key == 'n' or key == 'N') {
            vga.writeString(
                "Blocked.\n",
                0x0C,
                0,
            );
            return false;
        }
    }
}
// Monitor command timing to detect unusually rapid sequences.
//
// This allows policy-driven behaviour to adapt to operator tempo.
//
// Examples:
//   • GAMING mode tolerates rapid, repetitive command entry.
//   • ADMIN mode treats unusually high command velocity as
//     potentially suspicious behaviour.
fn checkEntropy(current_tick: u64) bool {

    // Calculate the elapsed time since the previous command.
    const delta = current_tick - last_command_tick;

    // Record the timestamp for the next invocation.
    last_command_tick = current_tick;

    // Ignore the first command after boot. In that case the previous
    // timestamp was effectively zero, making delta meaningless.
    if (delta == current_tick)
        return false;

    // Commands arriving within this threshold are considered
    // unusually rapid.
    //
    // This value is intentionally heuristic and may be tuned as the
    // shell interaction model evolves.
    if (delta < 25) {
        return true;
    }

    return false;
}

// ------------------------------------------
// DEBUG HELPER FUNCTIONS
// ------------------------------------------

/// Halt the system indefinitely.
///
/// Intended as a simple kernel breakpoint during debugging.
pub fn pause() void {

    // Disable interrupts so timer interrupts and task scheduling
    // cannot resume execution.
    while (true) {
        asm volatile (
            \\cli
            \\hlt
        );
    }
}
