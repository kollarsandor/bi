const std = @import("std");

pub const Error = error{
    MissingRequiredEnv,
    InvalidJson,
    UnexpectedResponseFormat,
    NoChoicesReturned,
    EmptyResponse,
    HttpRequestFailed,
    HttpStatusError,
    CurlSpawnFailed,
    CurlNetworkError,
    CurlTlsError,
    CurlTimeout,
    CurlAborted,
    MissingStatusMarker,
    InvalidArgument,
};

pub const endpoint_url: []const u8 = "https://api.hpc-ai.com/inference/v1/chat/completions";
pub const model_name: []const u8 = "zai-org/glm-5.1";
pub const system_prompt: []const u8 = "You are a helpful assistant.";
pub const max_tokens: u32 = 128000;
pub const max_attempts: u32 = 4;
pub const max_response_bytes: usize = 256 * 1024 * 1024;
pub const request_timeout_seconds: u32 = 300;
pub const status_marker: []const u8 = "\n__HTTP_STATUS__";

pub fn getRequiredEnv(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const value = std.process.getEnvVarOwned(allocator, name) catch |err| switch (err) {
        error.EnvironmentVariableNotFound => return error.MissingRequiredEnv,
        else => return err,
    };
    defer allocator.free(value);

    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) return error.MissingRequiredEnv;

    return allocator.dupe(u8, trimmed);
}

pub fn complete(allocator: std.mem.Allocator, api_key: []const u8, prompt: []const u8) ![]u8 {
    if (std.mem.trim(u8, api_key, " \t\r\n").len == 0) return error.MissingRequiredEnv;
    if (prompt.len == 0) return error.InvalidArgument;
    return runWithRetries(allocator, api_key, prompt);
}

pub const StreamHandler = struct {
    ctx: *anyopaque,
    on_chunk: *const fn (ctx: *anyopaque, text: []const u8) anyerror!void,
};

pub const ChatMessage = struct {
    role: []const u8,
    content: []const u8,
};

pub fn completeStream(
    allocator: std.mem.Allocator,
    api_key: []const u8,
    prompt: []const u8,
    handler: StreamHandler,
) !void {
    if (std.mem.trim(u8, api_key, " \t\r\n").len == 0) return error.MissingRequiredEnv;
    if (prompt.len == 0) return error.InvalidArgument;
    return doStreamRequest(allocator, api_key, prompt, handler);
}

pub fn completeStreamMessages(
    allocator: std.mem.Allocator,
    api_key: []const u8,
    messages: []const ChatMessage,
    handler: StreamHandler,
) !void {
    if (std.mem.trim(u8, api_key, " \t\r\n").len == 0) return error.MissingRequiredEnv;
    if (messages.len == 0) return error.InvalidArgument;
    for (messages) |m| {
        if (m.role.len == 0 or m.content.len == 0) return error.InvalidArgument;
    }

    const RequestPayload = struct {
        model: []const u8,
        messages: []const ChatMessage,
        max_tokens: u32,
        stream: bool,
    };

    const payload = RequestPayload{
        .model = model_name,
        .messages = messages,
        .max_tokens = max_tokens,
        .stream = true,
    };

    var body_list = std.ArrayList(u8).init(allocator);
    defer body_list.deinit();
    try std.json.stringify(payload, .{}, body_list.writer());

    return streamWithBody(allocator, api_key, body_list.items, handler);
}

fn extractText(allocator: std.mem.Allocator, json_str: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidJson;
    };
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return error.UnexpectedResponseFormat;

    const choices_val = root.object.get("choices") orelse return error.NoChoicesReturned;
    if (choices_val != .array) return error.NoChoicesReturned;
    if (choices_val.array.items.len == 0) return error.NoChoicesReturned;

    const first = choices_val.array.items[0];
    if (first != .object) return error.UnexpectedResponseFormat;

    const message_val = first.object.get("message") orelse return error.UnexpectedResponseFormat;
    if (message_val != .object) return error.UnexpectedResponseFormat;

    const content_val = message_val.object.get("content") orelse return error.UnexpectedResponseFormat;

    switch (content_val) {
        .string => |s| {
            const trimmed = std.mem.trim(u8, s, " \t\r\n");
            if (trimmed.len == 0) return error.EmptyResponse;
            return allocator.dupe(u8, trimmed);
        },
        .array => |arr| {
            var list = std.ArrayList(u8).init(allocator);
            defer list.deinit();

            var found_text = false;

            for (arr.items) |item| {
                if (item != .object) continue;

                const item_type = item.object.get("type") orelse continue;
                if (item_type != .string) continue;
                if (!std.mem.eql(u8, item_type.string, "text")) continue;

                const item_text = item.object.get("text") orelse continue;

                switch (item_text) {
                    .string => |text_string| {
                        const text_trimmed = std.mem.trim(u8, text_string, " \t\r\n");
                        if (text_trimmed.len == 0) continue;
                        if (found_text) try list.append('\n');
                        try list.appendSlice(text_trimmed);
                        found_text = true;
                    },
                    .object => |text_object| {
                        const value = text_object.get("value") orelse continue;
                        if (value != .string) continue;
                        const text_trimmed = std.mem.trim(u8, value.string, " \t\r\n");
                        if (text_trimmed.len == 0) continue;
                        if (found_text) try list.append('\n');
                        try list.appendSlice(text_trimmed);
                        found_text = true;
                    },
                    else => continue,
                }
            }

            if (!found_text) return error.UnexpectedResponseFormat;

            const trimmed = std.mem.trim(u8, list.items, " \t\r\n");
            if (trimmed.len == 0) return error.EmptyResponse;

            return allocator.dupe(u8, trimmed);
        },
        else => return error.UnexpectedResponseFormat,
    }
}

fn isRetryable(err: anyerror) bool {
    return switch (err) {
        error.ConnectionRefused,
        error.ConnectionResetByPeer,
        error.ConnectionTimedOut,
        error.NetworkUnreachable,
        error.TemporaryNameServerFailure,
        error.NameServerFailure,
        error.UnknownHostName,
        error.HostLacksNetworkAddresses,
        error.UnexpectedConnectFailure,
        error.TlsInitializationFailed,
        error.TlsAlert,
        error.TlsFailure,
        error.EndOfStream,
        error.HttpHeadersInvalid,
        error.HttpStatusError,
        error.WouldBlock,
        error.SocketNotConnected,
        error.OperationAborted,
        error.BrokenPipe,
        error.SystemResources,
        error.Unexpected,
        error.CurlNetworkError,
        error.CurlTlsError,
        error.CurlTimeout,
        error.CurlAborted,
        error.InvalidJson,
        error.MissingStatusMarker,
        => true,
        else => false,
    };
}

fn computeBackoff(attempt: u32) u64 {
    if (attempt >= 63) return std.math.maxInt(u64) / std.time.ns_per_ms;
    const factor = @as(u64, 1) << @intCast(attempt);
    return std.math.mul(u64, 500, factor) catch std.math.maxInt(u64) / std.time.ns_per_ms;
}

fn classifyCurlExit(code: u8) anyerror {
    return switch (code) {
        28 => error.CurlTimeout,
        5, 6, 7, 8, 9, 16, 18, 26, 35, 52, 55, 56, 92, 95, 96, 97 => error.CurlNetworkError,
        51, 58, 59, 60, 66, 77, 80, 82, 83, 90, 91 => error.CurlTlsError,
        1, 2, 3, 4, 22, 27, 33, 43, 45, 47 => error.CurlAborted,
        else => error.HttpRequestFailed,
    };
}

fn doRequest(allocator: std.mem.Allocator, api_key: []const u8, prompt: []const u8) ![]u8 {
    const Message = struct {
        role: []const u8,
        content: []const u8,
    };

    const RequestPayload = struct {
        model: []const u8,
        messages: []const Message,
        max_tokens: u32,
        stream: bool,
    };

    const messages = [_]Message{
        .{ .role = "system", .content = system_prompt },
        .{ .role = "user", .content = prompt },
    };

    const request_payload = RequestPayload{
        .model = model_name,
        .messages = messages[0..],
        .max_tokens = max_tokens,
        .stream = false,
    };

    var body_list = std.ArrayList(u8).init(allocator);
    defer body_list.deinit();
    try std.json.stringify(request_payload, .{}, body_list.writer());

    const auth_header = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{api_key});
    defer allocator.free(auth_header);

    const timeout_str = try std.fmt.allocPrint(allocator, "{d}", .{request_timeout_seconds});
    defer allocator.free(timeout_str);

    const argv = [_][]const u8{
        "curl",
        "-sS",
        "--no-progress-meter",
        "-X",
        "POST",
        "-H",
        "Content-Type: application/json",
        "-H",
        auth_header,
        "-H",
        "Accept: application/json",
        "-H",
        "Accept-Encoding: identity",
        "-H",
        "User-Agent: zig-hpc-ai-client/1.0",
        "--data-binary",
        "@-",
        "--max-time",
        timeout_str,
        "-o",
        "-",
        "-w",
        "\n__HTTP_STATUS__%{http_code}",
        endpoint_url,
    };

    var child = std.process.Child.init(&argv, allocator);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Pipe;

    child.spawn() catch return error.CurlSpawnFailed;

    var needs_kill = true;
    defer if (needs_kill) {
        _ = child.kill() catch {};
    };

    {
        const stdin_file = child.stdin orelse return error.CurlSpawnFailed;
        defer {
            stdin_file.close();
            child.stdin = null;
        }
        stdin_file.writeAll(body_list.items) catch |err| switch (err) {
            error.BrokenPipe,
            error.ConnectionResetByPeer,
            error.OperationAborted,
            => return error.CurlAborted,
            else => return err,
        };
    }

    var stdout_buf: std.ArrayListUnmanaged(u8) = .{};
    defer stdout_buf.deinit(allocator);
    var stderr_buf: std.ArrayListUnmanaged(u8) = .{};
    defer stderr_buf.deinit(allocator);

    try child.collectOutput(allocator, &stdout_buf, &stderr_buf, max_response_bytes);
    const term = try child.wait();
    needs_kill = false;

    switch (term) {
        .Exited => |code| {
            if (code != 0) return classifyCurlExit(code);
        },
        .Signal, .Stopped, .Unknown => return error.CurlAborted,
    }

    const marker_pos = std.mem.lastIndexOf(u8, stdout_buf.items, status_marker) orelse return error.MissingStatusMarker;

    const body_slice = stdout_buf.items[0..marker_pos];
    const status_slice = stdout_buf.items[marker_pos + status_marker.len ..];
    const status_trimmed = std.mem.trim(u8, status_slice, " \t\r\n");
    if (status_trimmed.len == 0) return error.MissingStatusMarker;

    const status_code = std.fmt.parseInt(u16, status_trimmed, 10) catch return error.MissingStatusMarker;

    if (status_code >= 400) {
        if (status_code == 408 or status_code == 409 or status_code == 425 or status_code == 429 or status_code >= 500) {
            return error.HttpStatusError;
        }
        return error.HttpRequestFailed;
    }

    return allocator.dupe(u8, body_slice);
}

fn doStreamRequest(
    allocator: std.mem.Allocator,
    api_key: []const u8,
    prompt: []const u8,
    handler: StreamHandler,
) !void {
    const Message = struct {
        role: []const u8,
        content: []const u8,
    };

    const RequestPayload = struct {
        model: []const u8,
        messages: []const Message,
        max_tokens: u32,
        stream: bool,
    };

    const messages = [_]Message{
        .{ .role = "system", .content = system_prompt },
        .{ .role = "user", .content = prompt },
    };

    const payload = RequestPayload{
        .model = model_name,
        .messages = messages[0..],
        .max_tokens = max_tokens,
        .stream = true,
    };

    var body_list = std.ArrayList(u8).init(allocator);
    defer body_list.deinit();
    try std.json.stringify(payload, .{}, body_list.writer());

    return streamWithBody(allocator, api_key, body_list.items, handler);
}

fn streamWithBody(
    allocator: std.mem.Allocator,
    api_key: []const u8,
    body: []const u8,
    handler: StreamHandler,
) !void {
    const auth_header = try std.fmt.allocPrint(allocator, "Authorization: Bearer {s}", .{api_key});
    defer allocator.free(auth_header);

    const timeout_str = try std.fmt.allocPrint(allocator, "{d}", .{request_timeout_seconds});
    defer allocator.free(timeout_str);

    const argv = [_][]const u8{
        "curl",
        "-sS",
        "-N",
        "--no-progress-meter",
        "--fail-with-body",
        "-X",
        "POST",
        "-H",
        "Content-Type: application/json",
        "-H",
        auth_header,
        "-H",
        "Accept: text/event-stream",
        "-H",
        "Accept-Encoding: identity",
        "-H",
        "User-Agent: zig-hpc-ai-client/1.0",
        "--data-binary",
        "@-",
        "--max-time",
        timeout_str,
        "-o",
        "-",
        endpoint_url,
    };

    var child = std.process.Child.init(&argv, allocator);
    child.stdin_behavior = .Pipe;
    child.stdout_behavior = .Pipe;
    child.stderr_behavior = .Ignore;

    child.spawn() catch return error.CurlSpawnFailed;

    var needs_kill = true;
    defer if (needs_kill) {
        _ = child.kill() catch {};
    };

    {
        const stdin_file = child.stdin orelse return error.CurlSpawnFailed;
        defer {
            stdin_file.close();
            child.stdin = null;
        }
        stdin_file.writeAll(body) catch |err| switch (err) {
            error.BrokenPipe,
            error.ConnectionResetByPeer,
            error.OperationAborted,
            => return error.CurlAborted,
            else => return err,
        };
    }

    const stdout_file = child.stdout orelse return error.CurlSpawnFailed;

    var line_buf = std.ArrayList(u8).init(allocator);
    defer line_buf.deinit();

    var read_buf: [8192]u8 = undefined;
    var error_tail = std.ArrayList(u8).init(allocator);
    defer error_tail.deinit();

    while (true) {
        const n = stdout_file.read(&read_buf) catch |err| switch (err) {
            error.BrokenPipe, error.ConnectionResetByPeer => break,
            else => return err,
        };
        if (n == 0) break;

        if (line_buf.items.len + n > 4 * 1024 * 1024) {
            return error.UnexpectedResponseFormat;
        }

        try line_buf.appendSlice(read_buf[0..n]);

        if (error_tail.items.len < 8 * 1024) {
            const room = 8 * 1024 - error_tail.items.len;
            const take = @min(room, n);
            try error_tail.appendSlice(read_buf[0..take]);
        }

        while (std.mem.indexOfScalar(u8, line_buf.items, '\n')) |nl| {
            var line = line_buf.items[0..nl];
            if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];

            try processSseLine(line, allocator, handler);

            const rest_len = line_buf.items.len - nl - 1;
            std.mem.copyForwards(u8, line_buf.items[0..rest_len], line_buf.items[nl + 1 ..]);
            line_buf.shrinkRetainingCapacity(rest_len);
        }
    }

    if (line_buf.items.len > 0) {
        try processSseLine(line_buf.items, allocator, handler);
    }

    const term = try child.wait();
    needs_kill = false;

    switch (term) {
        .Exited => |code| {
            if (code == 0) return;
            if (code == 22) return error.HttpRequestFailed;
            return classifyCurlExit(code);
        },
        .Signal, .Stopped, .Unknown => return error.CurlAborted,
    }
}

fn processSseLine(line: []const u8, allocator: std.mem.Allocator, handler: StreamHandler) !void {
    if (line.len == 0) return;
    if (!std.mem.startsWith(u8, line, "data:")) return;

    var payload = line["data:".len..];
    payload = std.mem.trim(u8, payload, " \t");

    if (payload.len == 0) return;
    if (std.mem.eql(u8, payload, "[DONE]")) return;

    var parsed = std.json.parseFromSlice(std.json.Value, allocator, payload, .{}) catch return;
    defer parsed.deinit();

    if (parsed.value != .object) return;

    const choices = parsed.value.object.get("choices") orelse return;
    if (choices != .array or choices.array.items.len == 0) return;

    const first = choices.array.items[0];
    if (first != .object) return;

    const delta = first.object.get("delta") orelse return;
    if (delta != .object) return;

    const content = delta.object.get("content") orelse return;
    if (content != .string) return;
    if (content.string.len == 0) return;

    try handler.on_chunk(handler.ctx, content.string);
}

fn runWithRetries(allocator: std.mem.Allocator, api_key: []const u8, prompt: []const u8) ![]u8 {
    var request_attempts: u32 = 0;

    while (request_attempts < max_attempts) {
        const response_body = doRequest(allocator, api_key, prompt) catch |err| {
            request_attempts += 1;
            if (!isRetryable(err) or request_attempts >= max_attempts) return err;
            const backoff_ms = computeBackoff(request_attempts - 1);
            const sleep_ns = std.math.mul(u64, backoff_ms, std.time.ns_per_ms) catch std.math.maxInt(u64);
            std.time.sleep(sleep_ns);
            continue;
        };
        defer allocator.free(response_body);

        return extractText(allocator, response_body) catch |err| {
            request_attempts += 1;
            if (!isRetryable(err) or request_attempts >= max_attempts) return err;
            const backoff_ms = computeBackoff(request_attempts - 1);
            const sleep_ns = std.math.mul(u64, backoff_ms, std.time.ns_per_ms) catch std.math.maxInt(u64);
            std.time.sleep(sleep_ns);
            continue;
        };
    }

    return error.HttpRequestFailed;
}
