// transport.mt — TCP and UDP transport over the native Spid3r runtime.
//
// A thin, uniform Result-based layer over the native builtins
// (tcp_connect, tcp_listen, tcp_accept, tcp_read, tcp_write, tcp_close,
//  udp_bind, udp_send_to, udp_recv_from, udp_close).
//
// Usage (the module is the namespace, so verbs stay short and uniform):
//
//   import "transport" as tp;
//
//   let conn = tp.connect("example.com", 80, map("timeout_ms", 5000));
//   if conn.is_ok() {
//       tp.write(conn.unwrap(), "ping", map());
//       let r = tp.read(conn.unwrap(), 4096, map());
//   }
//
// Every socket is wrapped in a handle map so callers never juggle raw
// runtime ints:
//
//   TCP handle:  { kind: "tcp", role, sock, host, port, addr,
//                  local_addr, timeout_ms, open, rbuf }
//   UDP handle:  { kind: "udp", sock, host, port, addr, local_addr, open }
//
// Generic ops (close, is_open, local, info) dispatch on handle["kind"].
// All functions return ok(map)/ok(value) or err(string). Operations on
// closed handles never throw out of this module — they become err().
//
// Timeout model:
//   - the connect timeout is governed by the runtime ([net] timeout_ms /
//     SPID3R_NET_TIMEOUT_MS; read at process start) and cannot be
//     changed in-process.
//   - per-handle read/write timeouts come from opts.timeout_ms or
//     set_timeout(), and apply to reads and writes on that handle.
//   - UDP receive has no runtime timeout; recv() blocks until a datagram
//     arrives or the handle is closed.
//
// NOTE on names: this module intentionally avoids names that shadow the
// native builtins (tcp_connect, udp_bind, ...) — a user function with a
// builtin's name silently replaces the builtin inside this module, which
// would make the underlying runtime call unreachable. The two remaining
// shadow warnings (read_line, write_bytes) are deliberate: those names
// are the natural API surface (re-exported as tcp_read_line /
// tcp_write_bytes in lib.mt), and this module never uses the shadowed
// console/file builtins of the same names.
//
// Facade names via netstack/lib: tp_* (tp_connect, tp_listen, tp_read,
// tp_read_line, tp_write, tp_close, tp_bind, tp_send, tp_recv, ...);
// tp_local/tp_info/tp_is_open/tp_close are generic and work on TCP conns,
// listeners and UDP sockets — see PLAN.md Transport facade names.

import "core" as core;

public const VERSION: string = "0.1.0";

/// Default per-handle timeout in ms. Mirrors the runtime's [net]
/// timeout_ms default; SPID3R_NET_TIMEOUT_MS is only read at process
/// start, so we keep our own default for opts resolution.
public const DEFAULT_TIMEOUT_MS: int = 30000;

/// Default maximum bytes for one read/recv call.
public const DEFAULT_MAX_READ: int = 65536;

/// Safety cap for buffered reads (read_line / read_until).
public const MAX_BUFFER_BYTES: int = 1048576;

// ---------------------------------------------------------------------------
// option helpers (private, delegating to the shared core helpers)
// ---------------------------------------------------------------------------

fn _oi(opts: map, key: string, fallback: int) -> int {
    if opts == null {
        return fallback;
    }
    return core.ifield(opts, key, fallback);
}

fn _ob(opts: map, key: string, fallback: bool) -> bool {
    if opts == null {
        return fallback;
    }
    return core.bfield(opts, key, fallback);
}

// ---------------------------------------------------------------------------
// shared helpers
// ---------------------------------------------------------------------------

/// Resolve the effective timeout in ms from opts ("timeout_ms"), falling
/// back to `fallback`. Minimum 1 ms.
public fn resolve_timeout(opts: map, fallback: int) -> int {
    let ms = _oi(opts, "timeout_ms", fallback);
    if ms < 1 {
        return 1;
    }
    return ms;
}

/// Resolve the effective max-bytes from opts ("max_bytes") or a fallback.
/// Minimum 1.
public fn resolve_max(opts: map, fallback: int) -> int {
    let m = _oi(opts, "max_bytes", fallback);
    if m < 1 {
        return 1;
    }
    return m;
}

/// Format "host:port", bracket-wrapping bare IPv6 hosts.
public fn format_addr(host: string, port: int) -> string {
    let h = string(host).trim();
    if h.contains(":") and not h.starts_with("[") {
        return "[" + h + "]:" + string(port);
    }
    return h + ":" + string(port);
}

/// Split "host:port" (or "[v6]:port") into ok(map{host,port}) or err.
public fn split_addr(addr: string) {
    let t = string(addr).trim();
    if len(t) == 0 {
        return err("empty address");
    }
    if t.starts_with("[") {
        let i = 1;
        while i < len(t) {
            if t.slice(i, i + 1) == "]" {
                break;
            }
            i += 1;
        }
        if i >= len(t) {
            return err("unterminated [host] in address: " + t);
        }
        let host = t.slice(1, i);
        let rest = t.slice(i + 1, len(t));
        if not rest.starts_with(":") {
            return err("missing :port after bracketed host: " + t);
        }
        let ps = rest.slice(1, len(rest)).trim();
        let port = 0;
        try {
            port = int(ps);
        } catch (_e) {
            return err("invalid port in address: " + t);
        }
        return ok(map("host", host, "port", port));
    }
    let parts = t.split(":");
    if len(parts) != 2 {
        return err("address must be host:port (or [v6]:port): " + t);
    }
    let host2 = string(parts[0]).trim();
    let ps2 = string(parts[1]).trim();
    let port2 = 0;
    try {
        port2 = int(ps2);
    } catch (_e) {
        return err("invalid port in address: " + t);
    }
    return ok(map("host", host2, "port", port2));
}

/// Validate a port for connecting/sending (1..65535).
public fn is_valid_port(port: int) -> bool {
    return port >= 1 and port <= 65535;
}

/// Validate a port for binding (0..65535); 0 picks an ephemeral port.
public fn is_valid_bind_port(port: int) -> bool {
    return port >= 0 and port <= 65535;
}

/// Convert runtime bytes (from read_exact) into text (utf8 via core).
/// Prefer read() for text traffic; binary payloads can also be inspected
/// with base64_encode() / hex_encode().
public fn bytes_to_string(b) -> string {
    return core.to_text(b);
}

// ---------------------------------------------------------------------------
// TCP — connect / listen / accept
// ---------------------------------------------------------------------------

fn _tcp_handle(role: string, sock: int, host: string, port: int,
               local_addr: string, timeout_ms: int) -> map {
    let h = map();
    h.set("kind", "tcp");
    h.set("role", role);
    h.set("sock", sock);
    h.set("host", host);
    h.set("port", port);
    h.set("addr", format_addr(host, port));
    h.set("local_addr", local_addr);
    h.set("timeout_ms", timeout_ms);
    h.set("open", true);
    h.set("rbuf", "");
    return h;
}

fn _is_tcp(h: map) -> bool {
    return h != null and h.has("kind") and string(h["kind"]) == "tcp";
}

fn _is_udp(h: map) -> bool {
    return h != null and h.has("kind") and string(h["kind"]) == "udp";
}

fn _open_check(h: map, op: string) {
    if h == null {
        return err(op + ": missing handle");
    }
    if not h.has("kind") {
        return err(op + ": expected a transport handle (tcp/udp)");
    }
    if not bool(h["open"]) {
        return err(op + ": handle is closed");
    }
    return ok(true);
}

fn _peer_meta(sock: int) -> map {
    let out = map("addr", "", "host", "", "port", 0);
    try {
        let pa = tcp_peer_addr(sock);
        if pa.is_ok() {
            let addr = string(pa.unwrap());
            out.set("addr", addr);
            let sp = split_addr(addr);
            if sp.is_ok() {
                let m = sp.unwrap();
                out.set("host", string(m["host"]));
                out.set("port", int(m["port"]));
            }
        }
    } catch (_e) {}
    return out;
}

fn _local_addr_of(sock: int, builtin_kind: string, fallback: string) -> string {
    try {
        if builtin_kind == "udp" {
            let la = udp_local_addr(sock);
            if la.is_ok() {
                return string(la.unwrap());
            }
        } else {
            let la = tcp_local_addr(sock);
            if la.is_ok() {
                return string(la.unwrap());
            }
        }
    } catch (_e) {}
    return fallback;
}

/// Connect to `host:port`. opts: timeout_ms (read/write timeout applied
/// after connect). Returns ok(tcp handle) or err(string).
public fn connect(host: string, port: int, opts: map) {
    let g = core.non_empty(host, "connect host");
    if g.is_err() {
        return err("connect: " + string(g.unwrap_err()));
    }
    let h = string(g.unwrap());
    if not is_valid_port(port) {
        return err("connect: invalid port " + string(port) + " (must be 1..65535)");
    }
    let timeout_ms = resolve_timeout(opts, DEFAULT_TIMEOUT_MS);
    let addr = format_addr(h, port);
    let sock = 0;
    try {
        let res = tcp_connect(addr);
        if res.is_err() {
            return err("connect: " + string(res.unwrap_err()));
        }
        sock = int(res.unwrap());
    } catch (e) {
        return err("connect: " + string(e));
    }
    try {
        tcp_set_timeout(sock, timeout_ms);
    } catch (_e) {}
    let local_addr = _local_addr_of(sock, "tcp", "");
    return ok(_tcp_handle("client", sock, h, port, local_addr, timeout_ms));
}

/// Connect to a preformatted "host:port" address. opts: timeout_ms.
public fn connect_addr(addr: string, opts: map) {
    let sp = split_addr(addr);
    if sp.is_err() {
        return err("connect_addr: " + string(sp.unwrap_err()));
    }
    let m = sp.unwrap();
    return connect(string(m["host"]), int(m["port"]), opts);
}

/// Listen on `host:port` (port 0 = ephemeral). opts: timeout_ms.
/// Returns ok(listener handle) or err(string).
public fn listen(host: string, port: int, opts: map) {
    let g = core.non_empty(host, "listen host");
    if g.is_err() {
        return err("listen: " + string(g.unwrap_err()));
    }
    let h = string(g.unwrap());
    if not is_valid_bind_port(port) {
        return err("listen: invalid port " + string(port) + " (must be 0..65535)");
    }
    let timeout_ms = resolve_timeout(opts, DEFAULT_TIMEOUT_MS);
    let addr = format_addr(h, port);
    let sock = 0;
    try {
        let res = tcp_listen(addr);
        if res.is_err() {
            return err("listen: " + string(res.unwrap_err()));
        }
        sock = int(res.unwrap());
    } catch (e) {
        return err("listen: " + string(e));
    }
    try {
        tcp_set_timeout(sock, timeout_ms);
    } catch (_e) {}
    let local_addr = _local_addr_of(sock, "tcp", addr);
    return ok(_tcp_handle("listener", sock, h, port, local_addr, timeout_ms));
}

/// Listen on a preformatted "host:port" address. opts: timeout_ms.
public fn listen_addr(addr: string, opts: map) {
    let sp = split_addr(addr);
    if sp.is_err() {
        return err("listen_addr: " + string(sp.unwrap_err()));
    }
    let m = sp.unwrap();
    return listen(string(m["host"]), int(m["port"]), opts);
}

/// Accept one connection from a listener handle. opts: timeout_ms.
/// Returns ok(connected handle) or err(string).
public fn accept(listener: map, opts: map) {
    let g = _open_check(listener, "accept");
    if g.is_err() {
        return g;
    }
    if not _is_tcp(listener) {
        return err("accept: expected a tcp listener handle");
    }
    if string(listener["role"]) != "listener" {
        return err("accept: handle is not a listener (role=" + string(listener["role"]) + ")");
    }
    let timeout_ms = resolve_timeout(opts, int(listener["timeout_ms"]));
    let sock = 0;
    try {
        let res = tcp_accept(int(listener["sock"]));
        if res.is_err() {
            return err("accept: " + string(res.unwrap_err()));
        }
        sock = int(res.unwrap());
    } catch (e) {
        return err("accept: " + string(e));
    }
    try {
        tcp_set_timeout(sock, timeout_ms);
    } catch (_e) {}
    let meta = _peer_meta(sock);
    let local_addr = _local_addr_of(sock, "tcp", string(listener["local_addr"]));
    return ok(_tcp_handle("accepted", sock, string(meta["host"]),
                          int(meta["port"]), local_addr, timeout_ms));
}

/// Accept with an explicit wait budget in ms (maps to the runtime's
/// tcp_accept_timeout). opts: timeout_ms applied to the accepted socket.
/// Returns ok(handle) or err("...: no connection within Nms").
public fn accept_timeout(listener: map, wait_ms: int, opts: map) {
    let g = _open_check(listener, "accept_timeout");
    if g.is_err() {
        return g;
    }
    if not _is_tcp(listener) {
        return err("accept_timeout: expected a tcp listener handle");
    }
    if string(listener["role"]) != "listener" {
        return err("accept_timeout: handle is not a listener");
    }
    let w = core.clamp_int(int(wait_ms), 1, 2147483647);
    let sock = 0;
    try {
        let res = tcp_accept_timeout(int(listener["sock"]), w);
        if res.is_err() {
            return err("accept_timeout: no connection within " + string(w)
                       + "ms: " + string(res.unwrap_err()));
        }
        sock = int(res.unwrap());
    } catch (e) {
        return err("accept_timeout: " + string(e));
    }
    let timeout_ms = resolve_timeout(opts, int(listener["timeout_ms"]));
    try {
        tcp_set_timeout(sock, timeout_ms);
    } catch (_e) {}
    let meta = _peer_meta(sock);
    let local_addr = _local_addr_of(sock, "tcp", string(listener["local_addr"]));
    return ok(_tcp_handle("accepted", sock, string(meta["host"]),
                          int(meta["port"]), local_addr, timeout_ms));
}

// ---------------------------------------------------------------------------
// TCP — read / write
// ---------------------------------------------------------------------------

/// Read up to `max` bytes of text from a connection.
/// opts: timeout_ms (per-read).
/// Returns ok(map{data,n,elapsed_ms}) or err(string).
/// A peer-closed connection yields err("...: connection closed by peer").
public fn read(conn: map, max: int, opts: map) {
    let g = _open_check(conn, "read");
    if g.is_err() {
        return g;
    }
    if not _is_tcp(conn) {
        return err("read: expected a tcp handle");
    }
    let m = int(max);
    if m < 1 {
        m = DEFAULT_MAX_READ;
    }
    let timeout_ms = resolve_timeout(opts, int(conn["timeout_ms"]));
    let t0 = now_ms();
    let data = "";
    try {
        tcp_set_timeout(int(conn["sock"]), timeout_ms);
    } catch (_e) {}
    try {
        let res = tcp_read(int(conn["sock"]), m);
        if res.is_err() {
            return err("read: " + string(res.unwrap_err()));
        }
        data = string(res.unwrap());
    } catch (e) {
        return err("read: " + string(e));
    }
    let ms = core.ms_since(t0);
    if len(data) == 0 {
        return err("read: connection closed by peer");
    }
    return ok(map(
        "data", data,
        "n", len(data),
        "elapsed_ms", ms
    ));
}

/// Read exactly `n` bytes. opts: timeout_ms.
/// Returns ok(map{data,n,elapsed_ms}) where data is runtime bytes
/// (binary-safe; use bytes_to_string() / base64_encode() / hex_encode()
/// to inspect).
public fn read_exact(conn: map, n: int, opts: map) {
    let g = _open_check(conn, "read_exact");
    if g.is_err() {
        return g;
    }
    if not _is_tcp(conn) {
        return err("read_exact: expected a tcp handle");
    }
    let count = int(n);
    if count < 0 {
        return err("read_exact: byte count must be >= 0");
    }
    let timeout_ms = resolve_timeout(opts, int(conn["timeout_ms"]));
    let t0 = now_ms();
    try {
        tcp_set_timeout(int(conn["sock"]), timeout_ms);
    } catch (_e) {}
    let data = null;
    try {
        let res = tcp_read_exact(int(conn["sock"]), count);
        if res.is_err() {
            return err("read_exact: " + string(res.unwrap_err()));
        }
        data = res.unwrap();
    } catch (e) {
        return err("read_exact: " + string(e));
    }
    return ok(map(
        "data", data,
        "n", len(data),
        "elapsed_ms", core.ms_since(t0)
    ));
}

/// Read a newline-terminated line (the \n is stripped). Leftover bytes
/// are buffered inside the handle, so successive calls are safe.
/// opts: timeout_ms (overall), max_bytes (buffer cap).
/// Returns ok(string). On EOF with buffered data the remainder is
/// returned as the final unterminated line.
public fn read_line(conn: map, opts: map) {
    return read_until(conn, "\n", opts);
}

/// Read until `delim` appears (delim stripped). Buffered per handle via
/// the handle's "rbuf", so interleaving with read() is not supported.
/// opts: timeout_ms, max_bytes.
/// Returns ok(string) or err(string).
public fn read_until(conn: map, delim: string, opts: map) {
    let g = _open_check(conn, "read_until");
    if g.is_err() {
        return g;
    }
    if not _is_tcp(conn) {
        return err("read_until: expected a tcp handle");
    }
    let d = string(delim);
    if len(d) == 0 {
        return err("read_until: delimiter must not be empty");
    }
    let timeout_ms = resolve_timeout(opts, int(conn["timeout_ms"]));
    let max_buf = resolve_max(opts, MAX_BUFFER_BYTES);
    let deadline = now_ms() + timeout_ms;
    let buf = string(conn["rbuf"]);
    conn.set("rbuf", "");
    let spinning = true;
    while spinning {
        if buf.contains(d) {
            let parts = buf.split(d);
            let line = string(parts[0]);
            conn.set("rbuf", join(parts.slice(1, len(parts)), d));
            return ok(line);
        }
        if len(buf) > max_buf {
            conn.set("rbuf", buf);
            return err("read_until: buffer exceeded " + string(max_buf)
                       + " bytes without delimiter");
        }
        if now_ms() >= deadline {
            conn.set("rbuf", buf);
            return err("read_until: timeout after " + string(timeout_ms) + "ms");
        }
        let remaining = deadline - now_ms();
        if remaining < 1 {
            remaining = 1;
        }
        try {
            tcp_set_timeout(int(conn["sock"]), remaining);
        } catch (_e) {}
        let chunk = "";
        try {
            let res = tcp_read(int(conn["sock"]), DEFAULT_MAX_READ);
            if res.is_err() {
                let e = string(res.unwrap_err());
                conn.set("rbuf", buf);
                if e.contains("timed out") {
                    return err("read_until: timeout after " + string(timeout_ms) + "ms");
                }
                return err("read_until: " + e);
            }
            chunk = string(res.unwrap());
        } catch (e2) {
            conn.set("rbuf", buf);
            return err("read_until: " + string(e2));
        }
        if len(chunk) == 0 {
            // EOF: return buffered remainder as the final unterminated line
            if len(buf) > 0 {
                return ok(buf);
            }
            return err("read_until: connection closed by peer");
        }
        buf = buf + chunk;
    }
    return err("read_until: unreachable");
}

/// Write text data. opts: timeout_ms.
/// Returns ok(map{n,elapsed_ms}) where n is bytes written.
public fn write(conn: map, data: string, opts: map) {
    let g = _open_check(conn, "write");
    if g.is_err() {
        return g;
    }
    if not _is_tcp(conn) {
        return err("write: expected a tcp handle");
    }
    let timeout_ms = resolve_timeout(opts, int(conn["timeout_ms"]));
    let t0 = now_ms();
    let n = 0;
    try {
        tcp_set_timeout(int(conn["sock"]), timeout_ms);
    } catch (_e) {}
    try {
        let res = tcp_write(int(conn["sock"]), string(data));
        if res.is_err() {
            return err("write: " + string(res.unwrap_err()));
        }
        n = int(res.unwrap());
    } catch (e) {
        return err("write: " + string(e));
    }
    return ok(map("n", n, "elapsed_ms", core.ms_since(t0)));
}

/// Write binary data (runtime bytes or text). opts: timeout_ms.
/// Returns ok(map{n,elapsed_ms}).
public fn write_bytes(conn: map, data, opts: map) {
    let g = _open_check(conn, "write_bytes");
    if g.is_err() {
        return g;
    }
    if not _is_tcp(conn) {
        return err("write_bytes: expected a tcp handle");
    }
    let timeout_ms = resolve_timeout(opts, int(conn["timeout_ms"]));
    let t0 = now_ms();
    let n = 0;
    try {
        tcp_set_timeout(int(conn["sock"]), timeout_ms);
    } catch (_e) {}
    try {
        let res = tcp_write_bytes(int(conn["sock"]), data);
        if res.is_err() {
            return err("write_bytes: " + string(res.unwrap_err()));
        }
        n = int(res.unwrap());
    } catch (e) {
        return err("write_bytes: " + string(e));
    }
    return ok(map("n", n, "elapsed_ms", core.ms_since(t0)));
}

// ---------------------------------------------------------------------------
// TCP — timeouts, addresses, polling
// ---------------------------------------------------------------------------

/// Change the read/write timeout (ms) of a tcp handle. Returns ok(handle).
public fn set_timeout(conn: map, timeout_ms: int) {
    let g = _open_check(conn, "set_timeout");
    if g.is_err() {
        return g;
    }
    if _is_udp(conn) {
        return err("set_timeout: udp handles have no runtime timeout support");
    }
    if not _is_tcp(conn) {
        return err("set_timeout: expected a tcp handle");
    }
    let ms = core.clamp_int(int(timeout_ms), 1, 2147483647);
    try {
        let res = tcp_set_timeout(int(conn["sock"]), ms);
        if res.is_err() {
            return err("set_timeout: " + string(res.unwrap_err()));
        }
    } catch (e) {
        return err("set_timeout: " + string(e));
    }
    conn.set("timeout_ms", ms);
    return ok(conn);
}

/// Local address of a tcp or udp handle: ok(map{addr,host,port,kind}).
public fn local(handle: map) {
    let g = _open_check(handle, "local");
    if g.is_err() {
        return g;
    }
    let kind = string(handle["kind"]);
    let builtin_kind = "tcp";
    if kind == "udp" {
        builtin_kind = "udp";
    } else if kind != "tcp" {
        return err("local: unsupported handle kind: " + kind);
    }
    let addr = "";
    try {
        if builtin_kind == "udp" {
            let res = udp_local_addr(int(handle["sock"]));
            if res.is_ok() {
                addr = string(res.unwrap());
            }
        } else {
            let res = tcp_local_addr(int(handle["sock"]));
            if res.is_ok() {
                addr = string(res.unwrap());
            }
        }
    } catch (e) {
        return err("local: " + string(e));
    }
    if len(addr) == 0 {
        addr = string(handle["local_addr"]);
    }
    let host = string(handle["host"]);
    let port = int(handle["port"]);
    let sp = split_addr(addr);
    if sp.is_ok() {
        let m = sp.unwrap();
        host = string(m["host"]);
        port = int(m["port"]);
    }
    return ok(map("addr", addr, "host", host, "port", port, "kind", kind));
}

/// Remote peer address of a connected tcp handle:
/// ok(map{addr,host,port,kind}). Listeners have no peer, so this errs.
public fn peer(conn: map) {
    let g = _open_check(conn, "peer");
    if g.is_err() {
        return g;
    }
    if not _is_tcp(conn) {
        return err("peer: only tcp handles have peers");
    }
    if string(conn["role"]) == "listener" {
        return err("peer: listeners have no peer; use local()");
    }
    let meta = _peer_meta(int(conn["sock"]));
    let addr = string(meta["addr"]);
    if len(addr) == 0 {
        addr = string(conn["addr"]);
        return ok(map("addr", addr, "host", string(conn["host"]),
                      "port", int(conn["port"]), "kind", "tcp"));
    }
    return ok(map("addr", addr, "host", string(meta["host"]),
                  "port", int(meta["port"]), "kind", "tcp"));
}

/// Snapshot of a tcp or udp handle's metadata (excludes internal state).
public fn info(handle: map) {
    if handle == null or not handle.has("kind") {
        return err("info: expected a transport handle (tcp/udp)");
    }
    let kind = string(handle["kind"]);
    if kind == "tcp" {
        return ok(map(
            "kind", "tcp",
            "role", string(handle["role"]),
            "addr", string(handle["addr"]),
            "local_addr", string(handle["local_addr"]),
            "host", string(handle["host"]),
            "port", int(handle["port"]),
            "timeout_ms", int(handle["timeout_ms"]),
            "open", bool(handle["open"])
        ));
    }
    if kind == "udp" {
        return ok(map(
            "kind", "udp",
            "addr", string(handle["addr"]),
            "local_addr", string(handle["local_addr"]),
            "host", string(handle["host"]),
            "port", int(handle["port"]),
            "open", bool(handle["open"])
        ));
    }
    return err("info: unsupported handle kind: " + kind);
}

/// True when the handle is a tcp or udp handle marked open.
public fn is_open(handle: map) -> bool {
    let g = _open_check(handle, "is_open");
    if g.is_err() {
        return false;
    }
    return true;
}

/// Poll a list of tcp handles for readability (and optionally writability).
/// opts: want_writable (bool, default false), timeout_ms (wait budget).
/// Returns ok(map{readable: [handle...], writable: [handle...]}).
public fn poll(conns: list, opts: map) {
    let want_writable = _ob(opts, "want_writable", false);
    let timeout_ms = resolve_timeout(opts, DEFAULT_TIMEOUT_MS);
    let handles = list();
    let by_sock = map();
    let i = 0;
    while i < len(conns) {
        let c = conns[i];
        if _is_tcp(c) and bool(c["open"]) {
            let s = int(c["sock"]);
            handles.push(s);
            by_sock.set(string(s), c);
        }
        i += 1;
    }
    if len(handles) == 0 {
        return ok(map("readable", list(), "writable", list()));
    }
    let res = null;
    try {
        if want_writable {
            res = tcp_poll(handles, timeout_ms, true);
        } else {
            res = tcp_poll(handles, timeout_ms);
        }
    } catch (e) {
        return err("poll: " + string(e));
    }
    if res.is_err() {
        return err("poll: " + string(res.unwrap_err()));
    }
    let m = res.unwrap();
    let readable = list();
    let writable = list();
    let rids = m["readable"];
    let j = 0;
    while j < len(rids) {
        let key = string(int(rids[j]));
        if by_sock.has(key) {
            readable.push(by_sock[key]);
        }
        j += 1;
    }
    if m.has("writable") {
        let wids = m["writable"];
        let k = 0;
        while k < len(wids) {
            let key2 = string(int(wids[k]));
            if by_sock.has(key2) {
                writable.push(by_sock[key2]);
            }
            k += 1;
        }
    }
    return ok(map("readable", readable, "writable", writable));
}

// ---------------------------------------------------------------------------
// generic close
// ---------------------------------------------------------------------------

/// Close a tcp or udp handle. Idempotent: closing twice is ok(true).
/// Any buffered read data is discarded.
public fn close(handle: map) {
    if handle == null or not handle.has("kind") {
        return err("close: expected a transport handle (tcp/udp)");
    }
    let kind = string(handle["kind"]);
    if kind != "tcp" and kind != "udp" {
        return err("close: unsupported handle kind: " + kind);
    }
    if not bool(handle["open"]) {
        return ok(true);
    }
    try {
        if kind == "tcp" {
            tcp_close(int(handle["sock"]));
        } else {
            udp_close(int(handle["sock"]));
        }
    } catch (_e) {}
    handle.set("open", false);
    if handle.has("rbuf") {
        handle.set("rbuf", "");
    }
    return ok(true);
}

// ---------------------------------------------------------------------------
// UDP
// ---------------------------------------------------------------------------

/// Bind a UDP socket on `host:port` (port 0 = ephemeral).
/// _opts: reserved for future options; currently ignored.
/// Returns ok(udp handle) or err(string).
public fn bind(host: string, port: int, _opts: map) {
    let g = core.non_empty(host, "bind host");
    if g.is_err() {
        return err("bind: " + string(g.unwrap_err()));
    }
    let h = string(g.unwrap());
    if not is_valid_bind_port(port) {
        return err("bind: invalid port " + string(port) + " (must be 0..65535)");
    }
    let addr = format_addr(h, port);
    let sock = 0;
    try {
        let res = udp_bind(addr);
        if res.is_err() {
            return err("bind: " + string(res.unwrap_err()));
        }
        sock = int(res.unwrap());
    } catch (e) {
        return err("bind: " + string(e));
    }
    let local_addr = _local_addr_of(sock, "udp", addr);
    let m = map();
    m.set("kind", "udp");
    m.set("sock", sock);
    m.set("host", h);
    m.set("port", port);
    m.set("addr", addr);
    m.set("local_addr", local_addr);
    m.set("open", true);
    return ok(m);
}

/// Bind on a preformatted "host:port" address.
public fn bind_addr(addr: string, opts: map) {
    let sp = split_addr(addr);
    if sp.is_err() {
        return err("bind_addr: " + string(sp.unwrap_err()));
    }
    let m = sp.unwrap();
    return bind(string(m["host"]), int(m["port"]), opts);
}

/// Send `data` (text or bytes) to a "host:port" address.
/// _opts: reserved for future options; currently ignored.
/// Returns ok(map{n}) where n is bytes sent, or err(string).
public fn send(sock: map, addr: string, data, _opts: map) {
    let g = _open_check(sock, "send");
    if g.is_err() {
        return g;
    }
    if not _is_udp(sock) {
        return err("send: expected a udp handle");
    }
    let sp = split_addr(addr);
    if sp.is_err() {
        return err("send: " + string(sp.unwrap_err()));
    }
    let m = sp.unwrap();
    if not is_valid_port(int(m["port"])) {
        return err("send: invalid port " + string(m["port"]));
    }
    let n = 0;
    try {
        let res = udp_send_to(int(sock["sock"]), string(addr).trim(), data);
        if res.is_err() {
            return err("send: " + string(res.unwrap_err()));
        }
        n = int(res.unwrap());
    } catch (e) {
        return err("send: " + string(e));
    }
    return ok(map("n", n));
}

/// Send `data` to host:port parts (convenience wrapper over send()).
public fn send_parts(sock: map, host: string, port: int, data, opts: map) {
    if not is_valid_port(port) {
        return err("send_parts: invalid port " + string(port) + " (must be 1..65535)");
    }
    return send(sock, format_addr(host, port), data, opts);
}

/// Receive one datagram (up to `max` bytes, default 65536).
/// _opts: reserved for future options; currently ignored (the runtime
/// has no UDP receive timeout — see the module header).
/// Returns ok(map{data,n,from,from_host,from_port}) or err(string).
public fn recv(sock: map, max: int, _opts: map) {
    let g = _open_check(sock, "recv");
    if g.is_err() {
        return g;
    }
    if not _is_udp(sock) {
        return err("recv: expected a udp handle");
    }
    let m = int(max);
    if m < 1 {
        m = DEFAULT_MAX_READ;
    }
    let data = "";
    let from = "";
    try {
        let res = udp_recv_from(int(sock["sock"]), m);
        if res.is_err() {
            return err("recv: " + string(res.unwrap_err()));
        }
        let pair = res.unwrap();
        data = string(pair[0]);
        from = string(pair[1]);
    } catch (e) {
        return err("recv: " + string(e));
    }
    let from_host = "";
    let from_port = 0;
    let sp = split_addr(from);
    if sp.is_ok() {
        let pm = sp.unwrap();
        from_host = string(pm["host"]);
        from_port = int(pm["port"]);
    }
    return ok(map(
        "data", data,
        "n", len(data),
        "from", from,
        "from_host", from_host,
        "from_port", from_port
    ));
}

/// Enable or disable broadcast sends on a UDP handle.
/// Returns ok(handle) or err(string).
public fn broadcast(sock: map, enable: bool) {
    let g = _open_check(sock, "broadcast");
    if g.is_err() {
        return g;
    }
    if not _is_udp(sock) {
        return err("broadcast: expected a udp handle");
    }
    try {
        let res = udp_set_broadcast(int(sock["sock"]), bool(enable));
        if res.is_err() {
            return err("broadcast: " + string(res.unwrap_err()));
        }
    } catch (e) {
        return err("broadcast: " + string(e));
    }
    return ok(sock);
}
