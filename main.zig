const std = @import("std");
const llm = @import("llm.zig");
const sessions = @import("sessions.zig");

const Allocator = std.mem.Allocator;

const index_html_bytes: []const u8 = @embedFile("index.html");

const ServerContext = struct {
    allocator: Allocator,
    api_key: []const u8,
    max_request_body: usize,
    max_prompt_bytes: usize,
    max_requests_per_connection: usize,
    sessions: *sessions.Store,
};

const listen_host: []const u8 = "0.0.0.0";
const listen_port: u16 = 5000;
const read_buffer_size: usize = 32 * 1024;
const max_request_body: usize = 4 * 1024 * 1024;
const default_max_prompt_bytes: usize = 128 * 1024;
const default_max_connections: usize = 256;
const default_max_requests_per_connection: usize = 100;

const Route = enum {
    index,
    info,
    health,
    chat,
    chat_stream,
    api_chat,
    api_agent,
    api_sessions,
    api_session_id,
    not_found,
};

const DecodeResult = struct {
    codepoint: u21,
    len: usize,
};

const json_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json; charset=utf-8" },
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "cache-control", .value = "no-store" },
};

const text_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "text/plain; charset=utf-8" },
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "cache-control", .value = "no-store" },
};

const info_method_not_allowed_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json; charset=utf-8" },
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "allow", .value = "GET, HEAD, OPTIONS" },
};

const health_method_not_allowed_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json; charset=utf-8" },
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "allow", .value = "GET, HEAD, OPTIONS" },
};

const chat_method_not_allowed_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json; charset=utf-8" },
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "allow", .value = "POST, OPTIONS" },
};

const chat_stream_method_not_allowed_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json; charset=utf-8" },
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "allow", .value = "POST, OPTIONS" },
};

const sse_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "text/event-stream; charset=utf-8" },
    .{ .name = "cache-control", .value = "no-cache, no-store" },
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "x-accel-buffering", .value = "no" },
    .{ .name = "connection", .value = "close" },
};

const cors_preflight_headers = [_]std.http.Header{
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "access-control-allow-methods", .value = "GET, HEAD, POST, DELETE, OPTIONS" },
    .{ .name = "access-control-allow-headers", .value = "content-type, authorization" },
    .{ .name = "access-control-max-age", .value = "86400" },
    .{ .name = "cache-control", .value = "no-store" },
};

const html_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "text/html; charset=utf-8" },
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "cache-control", .value = "no-cache" },
};

const index_method_not_allowed_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json; charset=utf-8" },
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "allow", .value = "GET, HEAD, OPTIONS" },
};

const api_chat_method_not_allowed_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json; charset=utf-8" },
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "allow", .value = "POST, OPTIONS" },
};

const api_sessions_method_not_allowed_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json; charset=utf-8" },
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "allow", .value = "GET, HEAD, OPTIONS" },
};

const api_session_id_method_not_allowed_headers = [_]std.http.Header{
    .{ .name = "content-type", .value = "application/json; charset=utf-8" },
    .{ .name = "access-control-allow-origin", .value = "*" },
    .{ .name = "cache-control", .value = "no-store" },
    .{ .name = "allow", .value = "GET, HEAD, DELETE, OPTIONS" },
};

pub fn main() !void {
    var gpa = std.heap.GeneralPurposeAllocator(.{ .thread_safe = true }){};
    defer {
        const result = gpa.deinit();
        if (result == .leak) {
            std.debug.print("memory leaks detected\n", .{});
        }
    }

    const allocator = gpa.allocator();

    const api_key = llm.getRequiredEnv(allocator, "HPC_AI_API_KEY") catch |err| {
        switch (err) {
            error.MissingRequiredEnv => std.debug.print("Missing required environment variable: HPC_AI_API_KEY\n", .{}),
            else => std.debug.print("Error retrieving environment variable HPC_AI_API_KEY: {s}\n", .{@errorName(err)}),
        }
        return err;
    };
    defer allocator.free(api_key);

    if (api_key.len == 0) {
        std.debug.print("Environment variable HPC_AI_API_KEY must not be empty\n", .{});
        return error.InvalidConfiguration;
    }

    const listen_host_value = getEnvOrDefault(allocator, "HPC_AI_LISTEN_HOST", listen_host) catch |err| {
        std.debug.print("Error reading HPC_AI_LISTEN_HOST: {s}\n", .{@errorName(err)});
        return err;
    };
    defer allocator.free(listen_host_value);

    const listen_port_value = getEnvU16(allocator, "HPC_AI_LISTEN_PORT", listen_port) catch |err| {
        std.debug.print("Error reading HPC_AI_LISTEN_PORT: {s}\n", .{@errorName(err)});
        return err;
    };

    const request_body_limit = getEnvUsize(allocator, "HPC_AI_MAX_REQUEST_BODY", max_request_body) catch |err| {
        std.debug.print("Error reading HPC_AI_MAX_REQUEST_BODY: {s}\n", .{@errorName(err)});
        return err;
    };

    const prompt_limit = getEnvUsize(allocator, "HPC_AI_MAX_PROMPT_BYTES", default_max_prompt_bytes) catch |err| {
        std.debug.print("Error reading HPC_AI_MAX_PROMPT_BYTES: {s}\n", .{@errorName(err)});
        return err;
    };

    const max_connections = getEnvUsize(allocator, "HPC_AI_MAX_CONNECTIONS", default_max_connections) catch |err| {
        std.debug.print("Error reading HPC_AI_MAX_CONNECTIONS: {s}\n", .{@errorName(err)});
        return err;
    };

    const max_requests_per_connection = getEnvUsize(allocator, "HPC_AI_MAX_REQUESTS_PER_CONNECTION", default_max_requests_per_connection) catch |err| {
        std.debug.print("Error reading HPC_AI_MAX_REQUESTS_PER_CONNECTION: {s}\n", .{@errorName(err)});
        return err;
    };

    if (request_body_limit == 0 or prompt_limit == 0 or max_connections == 0 or max_requests_per_connection == 0) {
        std.debug.print("Configuration limits must be greater than zero\n", .{});
        return error.InvalidConfiguration;
    }

    var session_store = sessions.Store.init(allocator);
    defer session_store.deinit();

    const ctx = ServerContext{
        .allocator = allocator,
        .api_key = api_key,
        .max_request_body = request_body_limit,
        .max_prompt_bytes = prompt_limit,
        .max_requests_per_connection = max_requests_per_connection,
        .sessions = &session_store,
    };

    const address = std.net.Address.parseIp(listen_host_value, listen_port_value) catch |err| {
        std.debug.print("Invalid listen address {s}:{d}: {s}\n", .{ listen_host_value, listen_port_value, @errorName(err) });
        return err;
    };

    var net_server = try address.listen(.{ .reuse_address = true });
    defer net_server.deinit();

    var connection_limiter = std.Thread.Semaphore{ .permits = max_connections };

    const display_host = if (std.mem.eql(u8, listen_host_value, "0.0.0.0")) "127.0.0.1" else listen_host_value;
    std.debug.print("zig-llm-backend listening on http://{s}:{d}\n", .{ display_host, listen_port_value });

    while (true) {
        connection_limiter.wait();

        const conn = net_server.accept() catch |err| {
            connection_limiter.post();
            std.debug.print("accept error: {s}\n", .{@errorName(err)});
            std.time.sleep(50 * std.time.ns_per_ms);
            continue;
        };

        const thread = std.Thread.spawn(.{}, handleConnection, .{ ctx, conn, &connection_limiter }) catch |err| {
            connection_limiter.post();
            std.debug.print("spawn error: {s}\n", .{@errorName(err)});
            conn.stream.close();
            std.time.sleep(50 * std.time.ns_per_ms);
            continue;
        };

        thread.detach();
    }
}

fn handleConnection(ctx: ServerContext, conn: std.net.Server.Connection, limiter: *std.Thread.Semaphore) void {
    defer limiter.post();
    defer conn.stream.close();

    var read_buffer: [read_buffer_size]u8 = undefined;
    var server = std.http.Server.init(conn, &read_buffer);
    var request_count: usize = 0;

    while (server.state == .ready and request_count < ctx.max_requests_per_connection) {
        var request = server.receiveHead() catch |err| {
            switch (err) {
                error.HttpConnectionClosing => {},
                else => std.debug.print("receiveHead error: {s}\n", .{@errorName(err)}),
            }
            return;
        };

        request_count += 1;
        const keep_alive = request_count < ctx.max_requests_per_connection;

        handleRequest(ctx, &request, keep_alive) catch |err| {
            std.debug.print("handleRequest error: {s}\n", .{@errorName(err)});
            return;
        };
    }
}

fn handleRequest(ctx: ServerContext, request: *std.http.Server.Request, keep_alive: bool) !void {
    const target = request.head.target;
    const method = request.head.method;
    const raw_path = if (std.mem.indexOfScalar(u8, target, '?')) |i| target[0..i] else target;

    const route = routeForPath(ctx.allocator, raw_path) catch |err| {
        switch (err) {
            error.InvalidRequestTarget => {
                const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                try sendErrorJson(request, .bad_request, "invalid request target", keep_alive and drained, &json_headers);
                return;
            },
            else => return err,
        }
    };

    if (method == .OPTIONS) {
        if (route == .not_found) {
            const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
            try sendErrorJson(request, .not_found, "not found", keep_alive and drained, &json_headers);
            return;
        }

        const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
        if (!drained) {
            try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
            return;
        }

        try request.respond("", .{
            .status = .no_content,
            .keep_alive = keep_alive,
            .extra_headers = &cors_preflight_headers,
        });
        return;
    }

    switch (route) {
        .index => {
            switch (method) {
                .GET => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try respondIndex(request, false, keep_alive);
                    return;
                },
                .HEAD => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try respondIndex(request, true, keep_alive);
                    return;
                },
                else => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try sendErrorJson(request, .method_not_allowed, "method not allowed", keep_alive, &index_method_not_allowed_headers);
                    return;
                },
            }
        },
        .info => {
            switch (method) {
                .GET => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try respondInfo(ctx, request, false, keep_alive);
                    return;
                },
                .HEAD => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try respondInfo(ctx, request, true, keep_alive);
                    return;
                },
                else => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try sendErrorJson(request, .method_not_allowed, "method not allowed", keep_alive, &info_method_not_allowed_headers);
                    return;
                },
            }
        },
        .health => {
            switch (method) {
                .GET => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try respondHealth(request, false, keep_alive);
                    return;
                },
                .HEAD => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try respondHealth(request, true, keep_alive);
                    return;
                },
                else => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try sendErrorJson(request, .method_not_allowed, "method not allowed", keep_alive, &health_method_not_allowed_headers);
                    return;
                },
            }
        },
        .chat => {
            switch (method) {
                .POST => {
                    try handleChat(ctx, request, keep_alive);
                    return;
                },
                else => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try sendErrorJson(request, .method_not_allowed, "method not allowed", keep_alive, &chat_method_not_allowed_headers);
                    return;
                },
            }
        },
        .chat_stream => {
            switch (method) {
                .POST => {
                    try handleChatStream(ctx, request);
                    return;
                },
                else => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try sendErrorJson(request, .method_not_allowed, "method not allowed", keep_alive, &chat_stream_method_not_allowed_headers);
                    return;
                },
            }
        },
        .api_chat, .api_agent => {
            switch (method) {
                .POST => {
                    try handleApiChat(ctx, request);
                    return;
                },
                else => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try sendErrorJson(request, .method_not_allowed, "method not allowed", keep_alive, &api_chat_method_not_allowed_headers);
                    return;
                },
            }
        },
        .api_sessions => {
            switch (method) {
                .GET => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try handleApiSessions(ctx, request, false, keep_alive);
                    return;
                },
                .HEAD => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try handleApiSessions(ctx, request, true, keep_alive);
                    return;
                },
                else => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try sendErrorJson(request, .method_not_allowed, "method not allowed", keep_alive, &api_sessions_method_not_allowed_headers);
                    return;
                },
            }
        },
        .api_session_id => {
            const session_prefix = "/api/session/";
            const id = raw_path[session_prefix.len..];
            switch (method) {
                .GET => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try handleApiSessionGet(ctx, request, id, false, keep_alive);
                    return;
                },
                .HEAD => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try handleApiSessionGet(ctx, request, id, true, keep_alive);
                    return;
                },
                .DELETE => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try handleApiSessionDelete(ctx, request, id, keep_alive);
                    return;
                },
                else => {
                    const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
                    if (!drained) {
                        try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                        return;
                    }
                    try sendErrorJson(request, .method_not_allowed, "method not allowed", keep_alive, &api_session_id_method_not_allowed_headers);
                    return;
                },
            }
        },
        .not_found => {
            const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
            if (!drained) {
                try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                return;
            }
            try sendErrorJson(request, .not_found, "not found", keep_alive, &json_headers);
            return;
        },
    }
}

fn respondIndex(request: *std.http.Server.Request, head_only: bool, keep_alive: bool) !void {
    try request.respond(if (head_only) "" else index_html_bytes, .{
        .status = .ok,
        .keep_alive = keep_alive,
        .extra_headers = &html_headers,
    });
}

fn respondInfo(ctx: ServerContext, request: *std.http.Server.Request, head_only: bool, keep_alive: bool) !void {
    var out = std.ArrayList(u8).init(ctx.allocator);
    defer out.deinit();

    const writer = out.writer();
    const model_name: []const u8 = llm.model_name;

    try writer.writeAll("{\"name\":");
    try std.json.stringify("zig-llm-backend", .{}, writer);
    try writer.writeAll(",\"model\":");
    try std.json.stringify(model_name, .{}, writer);
    try writer.writeAll(",\"endpoints\":{");
    try std.json.stringify("GET /health", .{}, writer);
    try writer.writeAll(":");
    try std.json.stringify("liveness probe", .{}, writer);
    try writer.writeAll(",");
    try std.json.stringify("POST /chat", .{}, writer);
    try writer.writeAll(":");
    try std.json.stringify("body {\"prompt\":\"...\"} returns {\"text\":\"...\",\"model\":\"...\"}", .{}, writer);
    try writer.writeAll(",");
    try std.json.stringify("POST /chat/stream", .{}, writer);
    try writer.writeAll(":");
    try std.json.stringify("body {\"prompt\":\"...\"} returns SSE events: data: {\"text\":\"...\"} per token, terminated by data: [DONE]", .{}, writer);
    try writer.writeAll("}}");

    try request.respond(if (head_only) "" else out.items, .{
        .status = .ok,
        .keep_alive = keep_alive,
        .extra_headers = &json_headers,
    });
}

fn respondHealth(request: *std.http.Server.Request, head_only: bool, keep_alive: bool) !void {
    try request.respond(if (head_only) "" else "ok", .{
        .status = .ok,
        .keep_alive = keep_alive,
        .extra_headers = &text_headers,
    });
}

fn handleChat(ctx: ServerContext, request: *std.http.Server.Request, keep_alive: bool) !void {
    if (!requestHasJsonContentType(request)) {
        const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
        if (!drained) {
            try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
            return;
        }
        try sendErrorJson(request, .unsupported_media_type, "content-type must be application/json", keep_alive, &json_headers);
        return;
    }

    const body_reader = try request.reader();
    const body = body_reader.readAllAlloc(ctx.allocator, ctx.max_request_body) catch |err| {
        switch (err) {
            error.StreamTooLong => {
                try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                return;
            },
            error.OutOfMemory => {
                try sendErrorJson(request, .internal_server_error, "out of memory", false, &json_headers);
                return;
            },
            else => return err,
        }
    };
    defer ctx.allocator.free(body);

    if (body.len == 0) {
        try sendErrorJson(request, .bad_request, "empty request body", keep_alive, &json_headers);
        return;
    }

    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, body, .{}) catch |err| {
        if (err == error.OutOfMemory) {
            try sendErrorJson(request, .internal_server_error, "out of memory", false, &json_headers);
            return;
        }
        try sendErrorJson(request, .bad_request, "invalid json", keep_alive, &json_headers);
        return;
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        try sendErrorJson(request, .bad_request, "expected json object", keep_alive, &json_headers);
        return;
    }

    const prompt_field_count = countTopLevelPromptFields(body) catch {
        try sendErrorJson(request, .bad_request, "invalid json", keep_alive, &json_headers);
        return;
    };

    if (prompt_field_count > 1) {
        try sendErrorJson(request, .bad_request, "duplicate prompt field", keep_alive, &json_headers);
        return;
    }

    const prompt_val = parsed.value.object.get("prompt") orelse {
        try sendErrorJson(request, .bad_request, "missing prompt field", keep_alive, &json_headers);
        return;
    };

    if (prompt_val != .string) {
        try sendErrorJson(request, .bad_request, "prompt must be a string", keep_alive, &json_headers);
        return;
    }

    const prompt = prompt_val.string;

    if (prompt.len == 0 or isBlankUtf8(prompt)) {
        try sendErrorJson(request, .bad_request, "prompt must not be empty", keep_alive, &json_headers);
        return;
    }

    if (prompt.len > ctx.max_prompt_bytes) {
        try sendErrorJson(request, .payload_too_large, "prompt too large", keep_alive, &json_headers);
        return;
    }

    const text = llm.complete(ctx.allocator, ctx.api_key, prompt) catch |err| {
        const name = @errorName(err);
        std.debug.print("llm.complete error: {s}\n", .{name});
        switch (err) {
            error.OutOfMemory => try sendErrorJson(request, .internal_server_error, "out of memory", false, &json_headers),
            else => try sendErrorJson(request, .bad_gateway, name, keep_alive, &json_headers),
        }
        return;
    };
    defer ctx.allocator.free(text);

    var out = std.ArrayList(u8).init(ctx.allocator);
    defer out.deinit();

    const writer = out.writer();
    const model_name: []const u8 = llm.model_name;

    try writer.writeAll("{\"text\":");
    try std.json.stringify(text, .{}, writer);
    try writer.writeAll(",\"model\":");
    try std.json.stringify(model_name, .{}, writer);
    try writer.writeAll("}");

    try request.respond(out.items, .{
        .status = .ok,
        .keep_alive = keep_alive,
        .extra_headers = &json_headers,
    });
}

const StreamCtx = struct {
    response: *std.http.Server.Response,
    allocator: Allocator,
    write_failed: bool,
    chunk_count: usize,

    fn writeChunk(self_ptr: *anyopaque, text: []const u8) anyerror!void {
        const self: *StreamCtx = @ptrCast(@alignCast(self_ptr));
        if (self.write_failed) return;

        var buf = std.ArrayList(u8).init(self.allocator);
        defer buf.deinit();

        buf.appendSlice("data: {\"text\":") catch {
            self.write_failed = true;
            return;
        };
        std.json.stringify(text, .{}, buf.writer()) catch {
            self.write_failed = true;
            return;
        };
        buf.appendSlice("}\n\n") catch {
            self.write_failed = true;
            return;
        };

        const w = self.response.writer();
        w.writeAll(buf.items) catch {
            self.write_failed = true;
            return;
        };
        self.response.flush() catch {
            self.write_failed = true;
            return;
        };
        self.chunk_count += 1;
    }
};

fn handleChatStream(ctx: ServerContext, request: *std.http.Server.Request) !void {
    if (!requestHasJsonContentType(request)) {
        const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
        if (!drained) {
            try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
            return;
        }
        try sendErrorJson(request, .unsupported_media_type, "content-type must be application/json", false, &json_headers);
        return;
    }

    const body_reader = try request.reader();
    const body = body_reader.readAllAlloc(ctx.allocator, ctx.max_request_body) catch |err| {
        switch (err) {
            error.StreamTooLong => {
                try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                return;
            },
            error.OutOfMemory => {
                try sendErrorJson(request, .internal_server_error, "out of memory", false, &json_headers);
                return;
            },
            else => return err,
        }
    };
    defer ctx.allocator.free(body);

    if (body.len == 0) {
        try sendErrorJson(request, .bad_request, "empty request body", false, &json_headers);
        return;
    }

    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, body, .{}) catch |err| {
        if (err == error.OutOfMemory) {
            try sendErrorJson(request, .internal_server_error, "out of memory", false, &json_headers);
            return;
        }
        try sendErrorJson(request, .bad_request, "invalid json", false, &json_headers);
        return;
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        try sendErrorJson(request, .bad_request, "expected json object", false, &json_headers);
        return;
    }

    const prompt_field_count = countTopLevelPromptFields(body) catch {
        try sendErrorJson(request, .bad_request, "invalid json", false, &json_headers);
        return;
    };

    if (prompt_field_count > 1) {
        try sendErrorJson(request, .bad_request, "duplicate prompt field", false, &json_headers);
        return;
    }

    const prompt_val = parsed.value.object.get("prompt") orelse {
        try sendErrorJson(request, .bad_request, "missing prompt field", false, &json_headers);
        return;
    };

    if (prompt_val != .string) {
        try sendErrorJson(request, .bad_request, "prompt must be a string", false, &json_headers);
        return;
    }

    const prompt = prompt_val.string;

    if (prompt.len == 0 or isBlankUtf8(prompt)) {
        try sendErrorJson(request, .bad_request, "prompt must not be empty", false, &json_headers);
        return;
    }

    if (prompt.len > ctx.max_prompt_bytes) {
        try sendErrorJson(request, .payload_too_large, "prompt too large", false, &json_headers);
        return;
    }

    var send_buffer: [16 * 1024]u8 = undefined;
    var response = request.respondStreaming(.{
        .send_buffer = &send_buffer,
        .respond_options = .{
            .status = .ok,
            .keep_alive = false,
            .extra_headers = &sse_headers,
        },
    });

    var stream_ctx = StreamCtx{
        .response = &response,
        .allocator = ctx.allocator,
        .write_failed = false,
        .chunk_count = 0,
    };

    {
        const w = response.writer();
        const open_event = "event: open\ndata: {\"model\":\"" ++ llm.model_name ++ "\"}\n\n";
        w.writeAll(open_event) catch {
            stream_ctx.write_failed = true;
        };
        if (!stream_ctx.write_failed) {
            response.flush() catch {
                stream_ctx.write_failed = true;
            };
        }
    }

    const handler = llm.StreamHandler{
        .ctx = @ptrCast(&stream_ctx),
        .on_chunk = StreamCtx.writeChunk,
    };

    if (!stream_ctx.write_failed) {
        llm.completeStream(ctx.allocator, ctx.api_key, prompt, handler) catch |err| {
            const name = @errorName(err);
            std.debug.print("llm.completeStream error: {s}\n", .{name});

            if (!stream_ctx.write_failed) {
                const w = response.writer();
                w.writeAll("event: error\ndata: {\"error\":") catch {};
                std.json.stringify(name, .{}, w) catch {};
                w.writeAll("}\n\n") catch {};
                response.flush() catch {};
            }

            response.end() catch {};
            return;
        };
    }

    if (!stream_ctx.write_failed) {
        const w = response.writer();
        try w.writeAll("data: [DONE]\n\n");
        try response.flush();
    }

    try response.end();
}

const StreamCtxApi = struct {
    response: *std.http.Server.Response,
    allocator: Allocator,
    write_failed: bool,
    chunk_count: usize,
    text_buffer: *std.ArrayList(u8),

    fn writeChunk(self_ptr: *anyopaque, text: []const u8) anyerror!void {
        const self: *StreamCtxApi = @ptrCast(@alignCast(self_ptr));
        if (self.write_failed) return;

        self.text_buffer.appendSlice(text) catch {
            self.write_failed = true;
            return;
        };

        var buf = std.ArrayList(u8).init(self.allocator);
        defer buf.deinit();

        buf.appendSlice("data: {\"type\":\"content\",\"text\":") catch {
            self.write_failed = true;
            return;
        };
        std.json.stringify(text, .{}, buf.writer()) catch {
            self.write_failed = true;
            return;
        };
        buf.appendSlice("}\n\n") catch {
            self.write_failed = true;
            return;
        };

        const w = self.response.writer();
        w.writeAll(buf.items) catch {
            self.write_failed = true;
            return;
        };
        self.response.flush() catch {
            self.write_failed = true;
            return;
        };
        self.chunk_count += 1;
    }
};

fn handleApiChat(ctx: ServerContext, request: *std.http.Server.Request) !void {
    if (!requestHasJsonContentType(request)) {
        const drained = try discardRequestBodyLimited(request, ctx.max_request_body);
        if (!drained) {
            try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
            return;
        }
        try sendErrorJson(request, .unsupported_media_type, "content-type must be application/json", false, &json_headers);
        return;
    }

    const body_reader = try request.reader();
    const body = body_reader.readAllAlloc(ctx.allocator, ctx.max_request_body) catch |err| {
        switch (err) {
            error.StreamTooLong => {
                try sendErrorJson(request, .payload_too_large, "request body too large", false, &json_headers);
                return;
            },
            error.OutOfMemory => {
                try sendErrorJson(request, .internal_server_error, "out of memory", false, &json_headers);
                return;
            },
            else => return err,
        }
    };
    defer ctx.allocator.free(body);

    if (body.len == 0) {
        try sendErrorJson(request, .bad_request, "empty request body", false, &json_headers);
        return;
    }

    var parsed = std.json.parseFromSlice(std.json.Value, ctx.allocator, body, .{}) catch |err| {
        if (err == error.OutOfMemory) {
            try sendErrorJson(request, .internal_server_error, "out of memory", false, &json_headers);
            return;
        }
        try sendErrorJson(request, .bad_request, "invalid json", false, &json_headers);
        return;
    };
    defer parsed.deinit();

    if (parsed.value != .object) {
        try sendErrorJson(request, .bad_request, "expected json object", false, &json_headers);
        return;
    }

    const message_val = parsed.value.object.get("message") orelse {
        try sendErrorJson(request, .bad_request, "missing message field", false, &json_headers);
        return;
    };

    if (message_val != .string) {
        try sendErrorJson(request, .bad_request, "message must be a string", false, &json_headers);
        return;
    }

    const message_text = message_val.string;

    if (message_text.len == 0 or isBlankUtf8(message_text)) {
        try sendErrorJson(request, .bad_request, "message must not be empty", false, &json_headers);
        return;
    }

    if (message_text.len > ctx.max_prompt_bytes) {
        try sendErrorJson(request, .payload_too_large, "message too large", false, &json_headers);
        return;
    }

    const requested_sid: ?[]const u8 = blk: {
        const v = parsed.value.object.get("session_id") orelse break :blk null;
        switch (v) {
            .string => |s| break :blk s,
            else => break :blk null,
        }
    };

    const session_id = ctx.sessions.getOrCreate(requested_sid) catch |err| {
        std.debug.print("sessions.getOrCreate error: {s}\n", .{@errorName(err)});
        try sendErrorJson(request, .internal_server_error, "session store error", false, &json_headers);
        return;
    };
    defer ctx.allocator.free(session_id);

    const appended_user = ctx.sessions.append(session_id, .user, message_text) catch |err| {
        std.debug.print("sessions.append user error: {s}\n", .{@errorName(err)});
        try sendErrorJson(request, .internal_server_error, "session store error", false, &json_headers);
        return;
    };
    if (!appended_user) {
        try sendErrorJson(request, .internal_server_error, "session vanished", false, &json_headers);
        return;
    }

    const history = ctx.sessions.snapshot(ctx.allocator, session_id) catch |err| {
        std.debug.print("sessions.snapshot error: {s}\n", .{@errorName(err)});
        try sendErrorJson(request, .internal_server_error, "session store error", false, &json_headers);
        return;
    };
    defer sessions.Store.freeMessageCopies(ctx.allocator, history);

    var msgs = std.ArrayList(llm.ChatMessage).init(ctx.allocator);
    defer msgs.deinit();

    try msgs.append(.{ .role = "system", .content = llm.system_prompt });
    for (history) |m| {
        const role_str: []const u8 = switch (m.role) {
            .user => "user",
            .assistant => "assistant",
        };
        try msgs.append(.{ .role = role_str, .content = m.content });
    }

    var send_buffer: [16 * 1024]u8 = undefined;
    var response = request.respondStreaming(.{
        .send_buffer = &send_buffer,
        .respond_options = .{
            .status = .ok,
            .keep_alive = false,
            .extra_headers = &sse_headers,
        },
    });

    var assistant_text = std.ArrayList(u8).init(ctx.allocator);
    defer assistant_text.deinit();

    var stream_ctx = StreamCtxApi{
        .response = &response,
        .allocator = ctx.allocator,
        .write_failed = false,
        .chunk_count = 0,
        .text_buffer = &assistant_text,
    };

    {
        const w = response.writer();
        var session_event = std.ArrayList(u8).init(ctx.allocator);
        defer session_event.deinit();
        session_event.appendSlice("data: {\"type\":\"session\",\"session_id\":") catch {
            stream_ctx.write_failed = true;
        };
        if (!stream_ctx.write_failed) {
            std.json.stringify(session_id, .{}, session_event.writer()) catch {
                stream_ctx.write_failed = true;
            };
        }
        if (!stream_ctx.write_failed) {
            session_event.appendSlice("}\n\n") catch {
                stream_ctx.write_failed = true;
            };
        }
        if (!stream_ctx.write_failed) {
            w.writeAll(session_event.items) catch {
                stream_ctx.write_failed = true;
            };
        }
        if (!stream_ctx.write_failed) {
            response.flush() catch {
                stream_ctx.write_failed = true;
            };
        }
    }

    const handler = llm.StreamHandler{
        .ctx = @ptrCast(&stream_ctx),
        .on_chunk = StreamCtxApi.writeChunk,
    };

    if (!stream_ctx.write_failed) {
        llm.completeStreamMessages(ctx.allocator, ctx.api_key, msgs.items, handler) catch |err| {
            const name = @errorName(err);
            std.debug.print("llm.completeStreamMessages error: {s}\n", .{name});

            if (!stream_ctx.write_failed) {
                const w = response.writer();
                var err_buf = std.ArrayList(u8).init(ctx.allocator);
                defer err_buf.deinit();
                err_buf.appendSlice("data: {\"type\":\"error\",\"message\":") catch {};
                std.json.stringify(name, .{}, err_buf.writer()) catch {};
                err_buf.appendSlice("}\n\n") catch {};
                w.writeAll(err_buf.items) catch {};
                response.flush() catch {};
            }

            response.end() catch {};
            return;
        };
    }

    response.end() catch {};

    if (assistant_text.items.len > 0) {
        const appended = ctx.sessions.append(session_id, .assistant, assistant_text.items) catch |err| {
            std.debug.print("sessions.append assistant error: {s}\n", .{@errorName(err)});
            return;
        };
        _ = appended;
    }
}

fn handleApiSessions(ctx: ServerContext, request: *std.http.Server.Request, head_only: bool, keep_alive: bool) !void {
    const items = ctx.sessions.list(ctx.allocator) catch |err| {
        std.debug.print("sessions.list error: {s}\n", .{@errorName(err)});
        try sendErrorJson(request, .internal_server_error, "session store error", false, &json_headers);
        return;
    };
    defer sessions.Store.freeList(ctx.allocator, items);

    var out = std.ArrayList(u8).init(ctx.allocator);
    defer out.deinit();

    const writer = out.writer();
    try writer.writeAll("{\"sessions\":[");
    for (items, 0..) |m, i| {
        if (i > 0) try writer.writeAll(",");
        try writer.writeAll("{\"session_id\":");
        try std.json.stringify(m.session_id, .{}, writer);
        try writer.writeAll(",\"preview\":");
        try std.json.stringify(m.preview, .{}, writer);
        try writer.writeAll(",\"count\":");
        try std.fmt.format(writer, "{d}", .{m.count});
        try writer.writeAll(",\"updated_at\":");
        try std.fmt.format(writer, "{d}", .{m.updated_at});
        try writer.writeAll("}");
    }
    try writer.writeAll("]}");

    try request.respond(if (head_only) "" else out.items, .{
        .status = .ok,
        .keep_alive = keep_alive,
        .extra_headers = &json_headers,
    });
}

fn handleApiSessionGet(ctx: ServerContext, request: *std.http.Server.Request, id: []const u8, head_only: bool, keep_alive: bool) !void {
    if (!sessions.isValidId(id)) {
        try sendErrorJson(request, .not_found, "session not found", keep_alive, &json_headers);
        return;
    }

    const history = ctx.sessions.snapshot(ctx.allocator, id) catch |err| {
        switch (err) {
            error.SessionNotFound => {
                try sendErrorJson(request, .not_found, "session not found", keep_alive, &json_headers);
                return;
            },
            else => {
                std.debug.print("sessions.snapshot error: {s}\n", .{@errorName(err)});
                try sendErrorJson(request, .internal_server_error, "session store error", false, &json_headers);
                return;
            },
        }
    };
    defer sessions.Store.freeMessageCopies(ctx.allocator, history);

    var out = std.ArrayList(u8).init(ctx.allocator);
    defer out.deinit();

    const writer = out.writer();
    try writer.writeAll("{\"messages\":[");
    for (history, 0..) |m, i| {
        if (i > 0) try writer.writeAll(",");
        const role_str: []const u8 = switch (m.role) {
            .user => "user",
            .assistant => "assistant",
        };
        try writer.writeAll("{\"role\":");
        try std.json.stringify(role_str, .{}, writer);
        try writer.writeAll(",\"content\":");
        try std.json.stringify(m.content, .{}, writer);
        try writer.writeAll("}");
    }
    try writer.writeAll("]}");

    try request.respond(if (head_only) "" else out.items, .{
        .status = .ok,
        .keep_alive = keep_alive,
        .extra_headers = &json_headers,
    });
}

fn handleApiSessionDelete(ctx: ServerContext, request: *std.http.Server.Request, id: []const u8, keep_alive: bool) !void {
    if (!sessions.isValidId(id)) {
        try sendErrorJson(request, .not_found, "session not found", keep_alive, &json_headers);
        return;
    }

    const removed = ctx.sessions.delete(id);
    if (!removed) {
        try sendErrorJson(request, .not_found, "session not found", keep_alive, &json_headers);
        return;
    }

    try request.respond("", .{
        .status = .no_content,
        .keep_alive = keep_alive,
        .extra_headers = &json_headers,
    });
}

fn sendErrorJson(request: *std.http.Server.Request, status: std.http.Status, message: []const u8, keep_alive: bool, headers: []const std.http.Header) !void {
    var out = std.ArrayList(u8).init(std.heap.page_allocator);
    defer out.deinit();

    const writer = out.writer();
    try writer.writeAll("{\"error\":");
    try std.json.stringify(message, .{}, writer);
    try writer.writeAll("}");

    try request.respond(out.items, .{
        .status = status,
        .keep_alive = keep_alive,
        .extra_headers = headers,
    });
}

fn discardRequestBodyLimited(request: *std.http.Server.Request, limit: usize) !bool {
    const reader = try request.reader();
    var buffer: [4096]u8 = undefined;
    var total: usize = 0;

    while (true) {
        const n = try reader.read(&buffer);
        if (n == 0) {
            return true;
        }

        if (total > limit -| n) {
            return false;
        }

        total += n;

        if (total > limit) {
            return false;
        }
    }
}

fn routeForPath(allocator: Allocator, path: []const u8) !Route {
    const raw_route = routeForRawPath(path);
    if (raw_route != .not_found) {
        return raw_route;
    }

    if (std.mem.indexOfScalar(u8, path, '%') == null) {
        return .not_found;
    }

    const decoded = try percentDecodePath(allocator, path);
    defer allocator.free(decoded);

    return routeForRawPath(decoded);
}

fn routeForRawPath(path: []const u8) Route {
    if (std.mem.eql(u8, path, "/") or std.mem.eql(u8, path, "/index.html")) {
        return .index;
    }

    if (std.mem.eql(u8, path, "/info")) {
        return .info;
    }

    if (std.mem.eql(u8, path, "/health")) {
        return .health;
    }

    if (std.mem.eql(u8, path, "/chat")) {
        return .chat;
    }

    if (std.mem.eql(u8, path, "/chat/stream")) {
        return .chat_stream;
    }

    if (std.mem.eql(u8, path, "/api/chat")) {
        return .api_chat;
    }

    if (std.mem.eql(u8, path, "/api/agent")) {
        return .api_agent;
    }

    if (std.mem.eql(u8, path, "/api/sessions")) {
        return .api_sessions;
    }

    const session_prefix = "/api/session/";
    if (std.mem.startsWith(u8, path, session_prefix)) {
        const id = path[session_prefix.len..];
        if (id.len > 0 and std.mem.indexOfScalar(u8, id, '/') == null) {
            return .api_session_id;
        }
    }

    return .not_found;
}

fn percentDecodePath(allocator: Allocator, path: []const u8) ![]u8 {
    var out = try std.ArrayList(u8).initCapacity(allocator, path.len);
    errdefer out.deinit();

    var i: usize = 0;
    while (i < path.len) {
        if (path[i] != '%') {
            try out.append(path[i]);
            i += 1;
            continue;
        }

        if (i + 2 >= path.len) {
            return error.InvalidRequestTarget;
        }

        const hi = hexValue(path[i + 1]) orelse return error.InvalidRequestTarget;
        const lo = hexValue(path[i + 2]) orelse return error.InvalidRequestTarget;
        try out.append((hi << 4) | lo);
        i += 3;
    }

    return out.toOwnedSlice();
}

fn hexValue(c: u8) ?u8 {
    if (c >= '0' and c <= '9') {
        return c - '0';
    }

    if (c >= 'a' and c <= 'f') {
        return c - 'a' + 10;
    }

    if (c >= 'A' and c <= 'F') {
        return c - 'A' + 10;
    }

    return null;
}

fn requestHasJsonContentType(request: *std.http.Server.Request) bool {
    const value = headerValue(request, "content-type") orelse return false;
    const media = if (std.mem.indexOfScalar(u8, value, ';')) |i| value[0..i] else value;
    const trimmed = std.mem.trim(u8, media, " \t\r\n");
    return asciiEqlIgnoreCase(trimmed, "application/json");
}

fn headerValue(request: *std.http.Server.Request, name: []const u8) ?[]const u8 {
    var iterator = request.iterateHeaders();

    while (iterator.next()) |header| {
        if (asciiEqlIgnoreCase(header.name, name)) {
            return header.value;
        }
    }

    return null;
}

fn asciiEqlIgnoreCase(a: []const u8, b: []const u8) bool {
    if (a.len != b.len) {
        return false;
    }

    for (a, b) |ca, cb| {
        if (asciiLower(ca) != asciiLower(cb)) {
            return false;
        }
    }

    return true;
}

fn asciiLower(c: u8) u8 {
    if (c >= 'A' and c <= 'Z') {
        return c + 32;
    }

    return c;
}

fn isBlankUtf8(bytes: []const u8) bool {
    var i: usize = 0;

    while (i < bytes.len) {
        const decoded = decodeUtf8(bytes, i) orelse return false;
        if (!isWhitespaceCodepoint(decoded.codepoint)) {
            return false;
        }
        i += decoded.len;
    }

    return true;
}

fn decodeUtf8(bytes: []const u8, index: usize) ?DecodeResult {
    if (index >= bytes.len) {
        return null;
    }

    const b0 = bytes[index];

    if (b0 < 0x80) {
        return .{ .codepoint = @as(u21, b0), .len = 1 };
    }

    if ((b0 & 0xE0) == 0xC0) {
        if (index + 1 >= bytes.len) {
            return null;
        }

        const b1 = bytes[index + 1];
        if ((b1 & 0xC0) != 0x80) {
            return null;
        }

        const cp = (@as(u21, b0 & 0x1F) << 6) | @as(u21, b1 & 0x3F);
        if (cp < 0x80) {
            return null;
        }

        return .{ .codepoint = cp, .len = 2 };
    }

    if ((b0 & 0xF0) == 0xE0) {
        if (index + 2 >= bytes.len) {
            return null;
        }

        const b1 = bytes[index + 1];
        const b2 = bytes[index + 2];
        if ((b1 & 0xC0) != 0x80 or (b2 & 0xC0) != 0x80) {
            return null;
        }

        const cp = (@as(u21, b0 & 0x0F) << 12) | (@as(u21, b1 & 0x3F) << 6) | @as(u21, b2 & 0x3F);
        if (cp < 0x800 or (cp >= 0xD800 and cp <= 0xDFFF)) {
            return null;
        }

        return .{ .codepoint = cp, .len = 3 };
    }

    if ((b0 & 0xF8) == 0xF0) {
        if (index + 3 >= bytes.len) {
            return null;
        }

        const b1 = bytes[index + 1];
        const b2 = bytes[index + 2];
        const b3 = bytes[index + 3];
        if ((b1 & 0xC0) != 0x80 or (b2 & 0xC0) != 0x80 or (b3 & 0xC0) != 0x80) {
            return null;
        }

        const cp = (@as(u21, b0 & 0x07) << 18) | (@as(u21, b1 & 0x3F) << 12) | (@as(u21, b2 & 0x3F) << 6) | @as(u21, b3 & 0x3F);
        if (cp < 0x10000 or cp > 0x10FFFF) {
            return null;
        }

        return .{ .codepoint = cp, .len = 4 };
    }

    return null;
}

fn isWhitespaceCodepoint(cp: u21) bool {
    return switch (cp) {
        0x0009...0x000D => true,
        0x0020 => true,
        0x0085 => true,
        0x00A0 => true,
        0x1680 => true,
        0x2000...0x200A => true,
        0x2028 => true,
        0x2029 => true,
        0x202F => true,
        0x205F => true,
        0x3000 => true,
        0xFEFF => true,
        else => false,
    };
}

fn countTopLevelPromptFields(json: []const u8) !usize {
    var i: usize = 0;
    var count: usize = 0;

    skipJsonWhitespace(json, &i);

    if (i >= json.len or json[i] != '{') {
        return error.InvalidJson;
    }

    i += 1;
    skipJsonWhitespace(json, &i);

    if (i < json.len and json[i] == '}') {
        i += 1;
        skipJsonWhitespace(json, &i);
        if (i != json.len) {
            return error.InvalidJson;
        }
        return count;
    }

    while (true) {
        skipJsonWhitespace(json, &i);

        const is_prompt = try parseJsonStringEquals(json, &i, "prompt");
        if (is_prompt) {
            count += 1;
        }

        skipJsonWhitespace(json, &i);

        if (i >= json.len or json[i] != ':') {
            return error.InvalidJson;
        }

        i += 1;
        skipJsonWhitespace(json, &i);
        try skipJsonValue(json, &i);
        skipJsonWhitespace(json, &i);

        if (i >= json.len) {
            return error.InvalidJson;
        }

        if (json[i] == ',') {
            i += 1;
            continue;
        }

        if (json[i] == '}') {
            i += 1;
            break;
        }

        return error.InvalidJson;
    }

    skipJsonWhitespace(json, &i);

    if (i != json.len) {
        return error.InvalidJson;
    }

    return count;
}

fn skipJsonWhitespace(json: []const u8, index: *usize) void {
    while (index.* < json.len) {
        switch (json[index.*]) {
            ' ', '\t', '\r', '\n' => index.* += 1,
            else => return,
        }
    }
}

fn parseJsonStringEquals(json: []const u8, index: *usize, expected: []const u8) !bool {
    if (index.* >= json.len or json[index.*] != '"') {
        return error.InvalidJson;
    }

    index.* += 1;

    var expected_index: usize = 0;
    var equal = true;

    while (index.* < json.len) {
        const c = json[index.*];

        if (c == '"') {
            index.* += 1;
            return equal and expected_index == expected.len;
        }

        if (c == '\\') {
            index.* += 1;
            if (index.* >= json.len) {
                return error.InvalidJson;
            }

            const escaped = json[index.*];
            index.* += 1;

            const cp: u21 = switch (escaped) {
                '"', '\\', '/' => @as(u21, escaped),
                'b' => 0x08,
                'f' => 0x0C,
                'n' => '\n',
                'r' => '\r',
                't' => '\t',
                'u' => blk: {
                    const high = try parseJsonUnicodeEscape(json, index);
                    if (high >= 0xD800 and high <= 0xDBFF) {
                        if (index.* + 1 >= json.len or json[index.*] != '\\' or json[index.* + 1] != 'u') {
                            return error.InvalidJson;
                        }
                        index.* += 2;
                        const low = try parseJsonUnicodeEscape(json, index);
                        if (low < 0xDC00 or low > 0xDFFF) {
                            return error.InvalidJson;
                        }
                        break :blk 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00);
                    }
                    if (high >= 0xDC00 and high <= 0xDFFF) {
                        return error.InvalidJson;
                    }
                    break :blk high;
                },
                else => return error.InvalidJson,
            };

            if (expected_index >= expected.len or cp > 0x7F or @as(u8, @intCast(cp)) != expected[expected_index]) {
                equal = false;
            } else {
                expected_index += 1;
            }

            continue;
        }

        if (c < 0x20) {
            return error.InvalidJson;
        }

        index.* += 1;

        if (expected_index >= expected.len or c != expected[expected_index]) {
            equal = false;
        } else {
            expected_index += 1;
        }
    }

    return error.InvalidJson;
}

fn parseJsonUnicodeEscape(json: []const u8, index: *usize) !u21 {
    if (index.* + 4 > json.len) {
        return error.InvalidJson;
    }

    var value: u21 = 0;
    var n: usize = 0;

    while (n < 4) : (n += 1) {
        const digit = hexValue(json[index.* + n]) orelse return error.InvalidJson;
        value = (value << 4) | @as(u21, digit);
    }

    index.* += 4;
    return value;
}

fn skipJsonValue(json: []const u8, index: *usize) !void {
    skipJsonWhitespace(json, index);

    if (index.* >= json.len) {
        return error.InvalidJson;
    }

    switch (json[index.*]) {
        '"' => try skipJsonString(json, index),
        '{', '[' => try skipJsonComposite(json, index),
        else => try skipJsonPrimitive(json, index),
    }
}

fn skipJsonString(json: []const u8, index: *usize) !void {
    if (index.* >= json.len or json[index.*] != '"') {
        return error.InvalidJson;
    }

    index.* += 1;

    while (index.* < json.len) {
        const c = json[index.*];

        if (c == '"') {
            index.* += 1;
            return;
        }

        if (c == '\\') {
            index.* += 1;
            if (index.* >= json.len) {
                return error.InvalidJson;
            }

            if (json[index.*] == 'u') {
                index.* += 1;
                _ = try parseJsonUnicodeEscape(json, index);
            } else {
                index.* += 1;
            }

            continue;
        }

        if (c < 0x20) {
            return error.InvalidJson;
        }

        index.* += 1;
    }

    return error.InvalidJson;
}

fn skipJsonComposite(json: []const u8, index: *usize) !void {
    var depth: usize = 0;

    while (index.* < json.len) {
        const c = json[index.*];

        switch (c) {
            '"' => try skipJsonString(json, index),
            '{', '[' => {
                depth += 1;
                index.* += 1;
            },
            '}', ']' => {
                if (depth == 0) {
                    return error.InvalidJson;
                }

                depth -= 1;
                index.* += 1;

                if (depth == 0) {
                    return;
                }
            },
            else => index.* += 1,
        }
    }

    return error.InvalidJson;
}

fn skipJsonPrimitive(json: []const u8, index: *usize) !void {
    const start = index.*;

    while (index.* < json.len) {
        switch (json[index.*]) {
            ',', '}', ']', ' ', '\t', '\r', '\n' => break,
            else => index.* += 1,
        }
    }

    if (index.* == start) {
        return error.InvalidJson;
    }
}

fn getEnvOrDefault(allocator: Allocator, name: []const u8, default_value: []const u8) ![]u8 {
    return std.process.getEnvVarOwned(allocator, name) catch |err| switch (err) {
        error.EnvironmentVariableNotFound => try allocator.dupe(u8, default_value),
        else => err,
    };
}

fn getEnvU16(allocator: Allocator, name: []const u8, default_value: u16) !u16 {
    const value = std.process.getEnvVarOwned(allocator, name) catch |err| switch (err) {
        error.EnvironmentVariableNotFound => return default_value,
        else => return err,
    };
    defer allocator.free(value);

    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) {
        return error.InvalidConfiguration;
    }

    const parsed = std.fmt.parseUnsigned(u16, trimmed, 10) catch return error.InvalidConfiguration;
    if (parsed == 0) {
        return error.InvalidConfiguration;
    }

    return parsed;
}

fn getEnvUsize(allocator: Allocator, name: []const u8, default_value: usize) !usize {
    const value = std.process.getEnvVarOwned(allocator, name) catch |err| switch (err) {
        error.EnvironmentVariableNotFound => return default_value,
        else => return err,
    };
    defer allocator.free(value);

    const trimmed = std.mem.trim(u8, value, " \t\r\n");
    if (trimmed.len == 0) {
        return error.InvalidConfiguration;
    }

    const parsed = std.fmt.parseUnsigned(usize, trimmed, 10) catch return error.InvalidConfiguration;
    if (parsed == 0) {
        return error.InvalidConfiguration;
    }

    return parsed;
}