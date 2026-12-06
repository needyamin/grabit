// ws.mt — WebSocket transport over the native Spid3r runtime.
//
// A thin, uniform Result-based layer over the native builtins ws_connect,
// ws_send, ws_send_bytes, ws_recv and ws_close.
//
// Usage (the module is the namespace, so verbs stay short and uniform):
//
//   import "ws" as ws;
//
//   let sock = ws.open("ws://echo.example/feed", map());
//   if sock.is_ok() {
//       let h = sock.unwrap();
//       ws.send(h, "hello", map());
//       let msg = ws.recv(h, map());
//       if msg.is_ok() {
//           // msg.unwrap() => { type: "text"|"binary"|"closed", data: ... }
//       }
//       ws.close(h);
//   }
//
// Handle map:
//
//   WS handle:  { kind: "ws", sock, url, host, port, path, timeout_ms,
//                 open }
//
// Frame semantics (native runtime behaviour, verified against the
// runtime):
//   - text frames  -> ok(map{type: "text",   data: string})
//   - binary frames-> ok(map{type: "binary", data: bytes})
//   - clean close  -> ok(map{type: "closed", data: null})
//   - ping/pong frames are handled transparently by the runtime and are
//     never surfaced to recv().
//
// Timeout model: the runtime exposes no per-handle timeout control for
// websockets, so send/recv use the process-wide [net] timeout_ms
// (default 30s, settable via SPID3R_NET_TIMEOUT_MS before process start).
// opts.timeout_ms is accepted for API consistency, stored on the handle,
// and documented as best-effort.
//
// Facade names via netstack/lib: ws_open, ws_write, ws_write_bytes,
// ws_read, ws_recv_raw, ws_text, ws_binary, ws_disconnect, ws_is_open,
// ws_info — note they do NOT match the module verbs (ws_write maps to
// ws.send, ws_read to ws.recv, ws_disconnect to ws.close); see PLAN.md
// Transport facade names.

import "transport" as tp;

public const VERSION: string = "0.1.0";

/// Default timeout recorded on ws handles (best-effort; see module docs).
public const WS_DEFAULT_TIMEOUT_MS: int = 30000;

// ---------------------------------------------------------------------------
// helpers (private)
// ---------------------------------------------------------------------------

fn _opt_has(opts: map, key: string) -> bool {
    if opts == null {
        return false;
    }
    if not opts.has(key) {
        return false;
    }
    return opts[key] != null;
}

fn _opt_int(opts: map, key: string, fallback: int) -> int {
    if _opt_has(opts, key) {
        try {
            return int(opts[key]);
        } catch (_e) {
            return fallback;
        }
    }
    return fallback;
}

/// Parse "ws://host[:port]/path" or "wss://..." into its parts.
/// Returns ok(map{scheme,host,port,path}) or err(string).
fn _parse_url(url: string) {
    let t = string(url).trim();
    let scheme = "";
    if t.starts_with("ws://") {
        scheme = "ws";
        t = t.slice(5, len(t));
    } else if t.starts_with("wss://") {
        scheme = "wss";
        t = t.slice(6, len(t));
    } else {
        return err("open: url must start with ws:// or wss://: " + string(url));
    }
    if len(t) == 0 {
        return err("open: url has no host: " + string(url));
    }
    // split off the path
    let hostport = t;
    let path = "/";
    let slash = -1;
    let i = 0;
    while i < len(t) {
        if t.slice(i, i + 1) == "/" {
            slash = i;
            break;
        }
        i += 1;
    }
    if slash >= 0 {
        hostport = t.slice(0, slash);
        path = t.slice(slash, len(t));
        if len(path) == 0 {
            path = "/";
        }
    }
    // split host:port (bracket-aware for IPv6)
    let host = "";
    let port = 0;
    if hostport.starts_with("[") {
        let j = 1;
        while j < len(hostport) {
            if hostport.slice(j, j + 1) == "]" {
                break;
            }
            j += 1;
        }
        if j >= len(hostport) {
            return err("open: unterminated [host] in url: " + string(url));
        }
        host = hostport.slice(1, j);
        let rest = hostport.slice(j + 1, len(hostport));
        if len(rest) == 0 {
            port = 80;
            if scheme == "wss" {
                port = 443;
            }
        } else if rest.starts_with(":") {
            try {
                port = int(rest.slice(1, len(rest)).trim());
            } catch (_e) {
                return err("open: invalid port in url: " + string(url));
            }
        } else {
            return err("open: malformed host section in url: " + string(url));
        }
    } else {
        let parts = hostport.split(":");
        if len(parts) == 1 {
            host = string(parts[0]).trim();
            port = 80;
            if scheme == "wss" {
                port = 443;
            }
        } else if len(parts) == 2 {
            host = string(parts[0]).trim();
            try {
                port = int(string(parts[1]).trim());
            } catch (_e) {
                return err("open: invalid port in url: " + string(url));
            }
        } else {
            return err("open: bare IPv6 hosts must be wrapped in []: " + string(url));
        }
    }
    if len(host) == 0 {
        return err("open: url has no host: " + string(url));
    }
    if not tp.is_valid_port(port) {
        return err("open: invalid port " + string(port) + " in url: " + string(url));
    }
    return ok(map("scheme", scheme, "host", host, "port", port, "path", path));
}

fn _is_ws(h: map) -> bool {
    return h != null and h.has("kind") and string(h["kind"]) == "ws";
}

fn _open_check(h: map, op: string) {
    if h == null {
        return err(op + ": missing handle");
    }
    if not _is_ws(h) {
        return err(op + ": expected a ws handle");
    }
    if not bool(h["open"]) {
        return err(op + ": handle is closed");
    }
    return ok(true);
}

// ---------------------------------------------------------------------------
// open / close
// ---------------------------------------------------------------------------

/// Open a websocket connection to ws:// or wss:// url.
/// opts: timeout_ms (best-effort; recorded on the handle).
/// Returns ok(ws handle) or err(string).
public fn open(url: string, opts: map) {
    let u = _parse_url(url);
    if u.is_err() {
        return u;
    }
    let parts = u.unwrap();
    let timeout_ms = tp.resolve_timeout(opts, WS_DEFAULT_TIMEOUT_MS);
    let sock = 0;
    try {
        let res = ws_connect(string(url).trim());
        if res.is_err() {
            return err("open: " + string(res.unwrap_err()));
        }
        sock = int(res.unwrap());
    } catch (e) {
        return err("open: " + string(e));
    }
    let h = map();
    h.set("kind", "ws");
    h.set("sock", sock);
    h.set("url", string(url).trim());
    h.set("scheme", string(parts["scheme"]));
    h.set("host", string(parts["host"]));
    h.set("port", int(parts["port"]));
    h.set("path", string(parts["path"]));
    h.set("timeout_ms", timeout_ms);
    h.set("open", true);
    return ok(h);
}

/// True when the handle is a ws handle marked open.
public fn is_open(h: map) -> bool {
    if not _is_ws(h) {
        return false;
    }
    return bool(h["open"]);
}

/// Metadata snapshot of a ws handle (excludes nothing; handles are small).
public fn info(h: map) {
    if not _is_ws(h) {
        return err("info: expected a ws handle");
    }
    return ok(map(
        "kind", "ws",
        "url", string(h["url"]),
        "scheme", string(h["scheme"]),
        "host", string(h["host"]),
        "port", int(h["port"]),
        "path", string(h["path"]),
        "timeout_ms", int(h["timeout_ms"]),
        "open", bool(h["open"])
    ));
}

/// Close a websocket handle. Idempotent: closing twice is ok(true).
public fn close(h: map) {
    if not _is_ws(h) {
        return err("close: expected a ws handle");
    }
    if not bool(h["open"]) {
        return ok(true);
    }
    try {
        let res = ws_close(int(h["sock"]));
        if res.is_err() {
            // still mark closed; the socket is gone either way
            h.set("open", false);
            return err("close: " + string(res.unwrap_err()));
        }
    } catch (e) {
        h.set("open", false);
        return err("close: " + string(e));
    }
    h.set("open", false);
    return ok(true);
}

// ---------------------------------------------------------------------------
// send / recv
// ---------------------------------------------------------------------------

/// Send a text frame. opts: timeout_ms (best-effort; see module docs).
/// Returns ok(map{n}) where n is bytes sent, or err(string).
public fn send(h: map, text: string, opts: map) {
    let g = _open_check(h, "send");
    if g.is_err() {
        return g;
    }
    let n = 0;
    try {
        let res = ws_send(int(h["sock"]), string(text));
        if res.is_err() {
            return err("send: " + string(res.unwrap_err()));
        }
        n = int(res.unwrap());
    } catch (e) {
        return err("send: " + string(e));
    }
    return ok(map("n", n));
}

/// Send a binary frame (runtime bytes or text). opts: timeout_ms.
/// Returns ok(map{n}) or err(string).
public fn send_bytes(h: map, data, opts: map) {
    let g = _open_check(h, "send_bytes");
    if g.is_err() {
        return g;
    }
    let n = 0;
    try {
        let res = ws_send_bytes(int(h["sock"]), data);
        if res.is_err() {
            return err("send_bytes: " + string(res.unwrap_err()));
        }
        n = int(res.unwrap());
    } catch (e) {
        return err("send_bytes: " + string(e));
    }
    return ok(map("n", n));
}

/// Raw recv passthrough: returns whatever the runtime yields
/// (ok(string) | ok(bytes) | ok(null) | err(string)). Prefer recv().
public fn recv_raw(h: map) {
    let g = _open_check(h, "recv_raw");
    if g.is_err() {
        return g;
    }
    try {
        return ws_recv(int(h["sock"]));
    } catch (e) {
        return err("recv_raw: " + string(e));
    }
}

/// Receive the next message.
/// opts: timeout_ms (best-effort; see module docs).
/// Returns ok(map) with one of:
///   { type: "text",   data: string }
///   { type: "binary", data: bytes }
///   { type: "closed", data: null }   // peer performed a clean close
/// or err(string) on protocol/transport failure.
public fn recv(h: map, opts: map) {
    let g = _open_check(h, "recv");
    if g.is_err() {
        return g;
    }
    let res = recv_raw(h);
    if res.is_err() {
        return err("recv: " + string(res.unwrap_err()));
    }
    let v = res.unwrap();
    if v == null {
        h.set("open", false);
        return ok(map("type", "closed", "data", null));
    }
    let t = type_of(v);
    if t == "bytes" {
        return ok(map("type", "binary", "data", v));
    }
    return ok(map("type", "text", "data", string(v)));
}

/// Receive the next text message. opts: timeout_ms (best-effort).
/// Returns ok(string) or err(string); a clean close errs with
/// "websocket closed by peer".
public fn text(h: map, opts: map) {
    let g = _open_check(h, "text");
    if g.is_err() {
        return g;
    }
    let res = recv_raw(h);
    if res.is_err() {
        return err("text: " + string(res.unwrap_err()));
    }
    let v = res.unwrap();
    if v == null {
        h.set("open", false);
        return err("text: websocket closed by peer");
    }
    if type_of(v) == "bytes" {
        return err("text: received a binary frame, expected text (use binary())");
    }
    return ok(string(v));
}

/// Receive the next binary message. opts: timeout_ms (best-effort).
/// Returns ok(bytes) or err(string); a clean close errs with
/// "websocket closed by peer".
public fn binary(h: map, opts: map) {
    let g = _open_check(h, "binary");
    if g.is_err() {
        return g;
    }
    let res = recv_raw(h);
    if res.is_err() {
        return err("binary: " + string(res.unwrap_err()));
    }
    let v = res.unwrap();
    if v == null {
        h.set("open", false);
        return err("binary: websocket closed by peer");
    }
    if type_of(v) != "bytes" {
        return err("binary: received a text frame, expected binary (use text())");
    }
    return ok(v);
}
