const std = @import("std");

pub const Error = error{
    MissingRequiredEnv,
    InvalidJson,
    UnexpectedResponseFormat,
    NoChoicesReturned,
    EmptyResponse,
    HttpRequestFailed,
    HttpStatusError,
};

pub const endpoint_url: []const u8 = "https://api.hpc-ai.com/inference/v1/chat/completions";
pub const model_name: []const u8 = "zai-org/glm-5.1";
pub const system_prompt: []const u8 = "You are a helpful assistant.";
pub const max_tokens: u32 = 128000;
pub const max_attempts: u32 = 4;
pub const max_response_bytes: usize = 256 * 1024 * 1024;

pub fn getRequiredEnv(allocator: std.mem.Allocator, name: []const u8) ![]u8 {
    const value = std.process.getEnvVarOwned(allocator, name) catch |err| switch (err) {
        error.EnvironmentVariableNotFound => return error.MissingRequiredEnv,
        else => return err,
    };
    defer allocator.free(value);
    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) {
        return error.MissingRequiredEnv;
    }
    return try allocator.dupe(u8, trimmed);
}

pub fn complete(allocator: std.mem.Allocator, api_key: []const u8, prompt: []const u8) ![]u8 {
    return runWithRetries(allocator, api_key, prompt);
}

fn extractText(allocator: std.mem.Allocator, json_str: []const u8) ![]u8 {
    var parsed = std.json.parseFromSlice(std.json.Value, allocator, json_str, .{}) catch {
        return error.InvalidJson;
    };
    defer parsed.deinit();

    const root = parsed.value;
    if (root != .object) return error.UnexpectedResponseFormat;

    const choices_val = root.object.get("choices") orelse {
        return error.NoChoicesReturned;
    };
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
            return try allocator.dupe(u8, trimmed);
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
                        if (found_text) {
                            try list.appendSlice("\n");
                        }
                        try list.appendSlice(text_string);
                        found_text = true;
                    },
                    .object => |text_object| {
                        const value = text_object.get("value") orelse continue;
                        if (value != .string) continue;

                        if (found_text) {
                            try list.appendSlice("\n");
                        }
                        try list.appendSlice(value.string);
                        found_text = true;
                    },
                    else => continue,
                }
            }

            if (!found_text) return error.UnexpectedResponseFormat;

            const trimmed = std.mem.trim(u8, list.items, " \t\r\n");
            if (trimmed.len == 0) return error.EmptyResponse;

            return try allocator.dupe(u8, trimmed);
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
        => true,
        else => false,
    };
}

fn computeBackoff(attempt: u32) u64 {
    return @as(u64, 500) * (@as(u64, 1) << @intCast(attempt));
}

fn doRequest(allocator: std.mem.Allocator, api_key: []const u8, prompt: []const u8) ![]u8 {
    var client = std.http.Client{ .allocator = allocator };
    defer client.deinit();

    const auth_header = try std.fmt.allocPrint(allocator, "Bearer {s}", .{api_key});
    defer allocator.free(auth_header);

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
        .messages = &messages,
        .max_tokens = max_tokens,
        .stream = false,
    };

    var body_list = std.ArrayList(u8).init(allocator);
    defer body_list.deinit();

    try std.json.stringify(request_payload, .{}, body_list.writer());

    var response_body = std.ArrayList(u8).init(allocator);
    defer response_body.deinit();

    const result = try client.fetch(.{
        .method = .POST,
        .location = .{ .url = endpoint_url },
        .headers = .{
            .content_type = .{ .override = "application/json" },
            .authorization = .{ .override = auth_header },
            .accept_encoding = .{ .override = "identity" },
        },
        .extra_headers = &.{
            .{ .name = "Accept", .value = "application/json" },
            .{ .name = "User-Agent", .value = "zig-hpc-ai-client/1.0" },
        },
        .payload = body_list.items,
        .response_storage = .{ .dynamic = &response_body },
        .max_append_size = max_response_bytes,
    });

    const status_code = @intFromEnum(result.status);

    if (status_code >= 400) {
        std.debug.print("HTTP error {d}: {s}\n", .{ status_code, response_body.items });

        if (status_code == 408 or status_code == 409 or status_code == 425 or status_code == 429 or status_code >= 500) {
            return error.HttpStatusError;
        }

        return error.HttpRequestFailed;
    }

    return try response_body.toOwnedSlice();
}

fn runWithRetries(allocator: std.mem.Allocator, api_key: []const u8, prompt: []const u8) ![]u8 {
    var attempt: u32 = 0;

    while (true) {
        const response_body = doRequest(allocator, api_key, prompt) catch |err| {
            attempt += 1;

            if (!isRetryable(err) or attempt >= max_attempts) {
                return err;
            }

            const backoff_ms = computeBackoff(attempt - 1);
            std.time.sleep(backoff_ms * std.time.ns_per_ms);
            continue;
        };

        defer allocator.free(response_body);

        return try extractText(allocator, response_body);
    }
}
