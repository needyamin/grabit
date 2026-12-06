// file_transfer.mt — FTP, FTPS and SFTP client for netstack.
//
// Engines:
//   - curl (preferred) handles ftp://, ftps:// and sftp:// through
//     exec_capture with an argv list — never a shell interpreter.
//   - the OpenSSH sftp client is an optional fallback for sftp:// when
//     curl is missing or engine='sftp' is requested. Password auth on
//     that path needs sshpass; key auth works out of the box.
//
// Missing tools always produce actionable errors naming the exact env
// override (SPID3R_NETSTACK_CURL / SPID3R_NETSTACK_SFTP) or install step.
//
// Every operation returns a Result: ok(map(...)) with stable payload keys
// or err("reason"). Pure validation helpers follow the same convention.

import "core" as core;

const DEFAULT_FTP_PORT: int = 21;
const DEFAULT_FTPS_PORT: int = 990;
const DEFAULT_SFTP_PORT: int = 22;

const MAX_TIMEOUT_MS: int = 86400000;

/// Normalized connection options. Recognized keys:
///   port        (int, 0 = default for scheme: 21 ftp, 990 ftps, 22 sftp)
///   user        (string, default "" = anonymous for FTP / login default for SFTP)
///   password    (string, default "")
///   private_key (string, path to a key file for SFTP auth)
///   known_hosts (string, path for the sftp fallback host key store)
///   insecure    (bool, default false; skips host key verification — dev only)
///   ssl         (bool, default false; FTP only: explicit TLS via --ssl-reqd on ftp://)
///   active_mode (bool, default false; FTP only: force active instead of passive)
///   timeout_ms  (int, 0 = no timeout; curl --connect-timeout/--max-time, min 1 s)
///   engine      (string, "auto" | "curl" | "sftp"; only consulted for SFTP)
///   curl_path   (string, explicit curl binary, else SPID3R_NETSTACK_CURL)
///   sftp_path   (string, explicit sftp binary, else SPID3R_NETSTACK_SFTP)
public fn default_opts() -> map {
    return map(
        "port", 0,
        "user", "",
        "password", "",
        "private_key", "",
        "known_hosts", "",
        "insecure", false,
        "ssl", false,
        "active_mode", false,
        "timeout_ms", 0,
        "engine", "auto",
        "curl_path", "",
        "sftp_path", ""
    );
}

// ---------------------------------------------------------------------------
// Input validation
// ---------------------------------------------------------------------------

fn has_control_char(s: string) -> bool {
    for ch in s.split("") {
        if ch == "\n" or ch == "\r" or ch == "\t" {
            return true;
        }
    }
    return false;
}

/// Validate a hostname or IP literal. Bracketed IPv6 ("[::1]") is allowed.
public fn validate_host(host: string) {
    let t = string(host).trim();
    if len(t) == 0 {
        return err("Host must not be empty");
    }
    if len(t) > 255 {
        return err("Host is too long (max 255 characters)");
    }
    if t.index_of(":") >= 0 and not t.starts_with("[") {
        return err("Host must not contain ':' (write IPv6 as [::1])");
    }
    for ch in t.split("") {
        if ch == " " or ch == ";" or ch == "|" or ch == "&" or ch == "$" or
           ch == "`" or ch == "\"" or ch == "'" or ch == "\\" or
           ch == "<" or ch == ">" or ch == "(" or ch == ")" {
            return err("Host contains an invalid character: '" + ch + "'");
        }
    }
    return ok(t);
}

/// Validate a port: 0 means "scheme default", otherwise 1..65535.
public fn validate_port(port: int) {
    let p = int(port);
    if p < 0 or p > 65535 {
        return err("Port must be 0 (default) or between 1 and 65535, got " + string(p));
    }
    return ok(p);
}

/// Validate a username. Empty is allowed (anonymous FTP / server default).
public fn validate_user(user: string) {
    let t = string(user).trim();
    if len(t) > 128 {
        return err("User is too long (max 128 characters)");
    }
    if has_control_char(t) {
        return err("User must not contain control characters");
    }
    if t.index_of(":") >= 0 {
        return err("User must not contain ':' (it would be parsed as a user:pass separator)");
    }
    return ok(t);
}

/// Validate a password. Most characters are fine; newlines and tabs are not.
public fn validate_password(password: string) {
    let t = string(password);
    if len(t) > 256 {
        return err("Password is too long (max 256 characters)");
    }
    if has_control_char(t) {
        return err("Password must not contain control characters");
    }
    return ok(t);
}

/// Validate a remote path: absolute, printable, reasonable length.
public fn validate_remote_path(path: string) {
    let t = string(path).trim();
    if len(t) == 0 {
        return err("Remote path must not be empty");
    }
    if len(t) > 1024 {
        return err("Remote path is too long (max 1024 characters)");
    }
    if not t.starts_with("/") {
        return err("Remote path must be absolute (start with '/'): " + t);
    }
    if has_control_char(t) {
        return err("Remote path must not contain control characters");
    }
    return ok(t);
}

/// Validate a local filesystem path used for upload or download.
public fn validate_local_path(path: string) {
    let t = string(path).trim();
    if len(t) == 0 {
        return err("Local path must not be empty");
    }
    if len(t) > 1024 {
        return err("Local path is too long (max 1024 characters)");
    }
    if has_control_char(t) {
        return err("Local path must not contain control characters");
    }
    return ok(t);
}

// ---------------------------------------------------------------------------
// Target URL parsing (ftp:// ftps:// sftp://)
// ---------------------------------------------------------------------------

fn parse_port_text(text: string) -> int {
    let t = string(text).trim();
    if len(t) == 0 {
        return 0;
    }
    try {
        return int(t);
    } catch (_e) {
        return -1;
    }
}

fn default_port_for(scheme: string) -> int {
    if scheme == "sftp" {
        return DEFAULT_SFTP_PORT;
    }
    if scheme == "ftps" {
        return DEFAULT_FTPS_PORT;
    }
    return DEFAULT_FTP_PORT;
}

/// Parse a transfer target URL into components.
/// Payload: raw, scheme, host, port, user, password, path.
/// The path defaults to "/"; embedded user:pass userinfo is supported.
public fn parse_target(raw: string) {
    let s = string(raw).trim();
    if len(s) == 0 {
        return err("Target URL must not be empty");
    }
    let se = s.index_of("://");
    if se < 0 {
        return err("Target URL has no scheme (use ftp://, ftps:// or sftp://): " + s);
    }
    let scheme = s.slice(0, se).lower();
    if scheme != "ftp" and scheme != "ftps" and scheme != "sftp" {
        return err("Unsupported scheme '" + scheme + "' (use ftp, ftps or sftp)");
    }
    let rest = s.slice(se + 3);
    if len(rest) == 0 {
        return err("Target URL has no host: " + s);
    }

    let path = "/";
    let ppos = rest.index_of("/");
    if ppos >= 0 {
        path = rest.slice(ppos);
        rest = rest.slice(0, ppos);
    }

    let user = "";
    let pass = "";
    let upos = rest.index_of("@");
    if upos >= 0 {
        let userinfo = rest.slice(0, upos);
        rest = rest.slice(upos + 1);
        let cpos = userinfo.index_of(":");
        if cpos >= 0 {
            user = userinfo.slice(0, cpos);
            pass = userinfo.slice(cpos + 1);
        } else {
            user = userinfo;
        }
    }

    let host = "";
    let port = 0;
    if rest.starts_with("[") {
        let close = rest.index_of("]");
        if close < 0 {
            return err("Unclosed IPv6 host bracket in target URL: " + raw);
        }
        host = rest.slice(0, close + 1).lower();
        let tail = rest.slice(close + 1);
        if tail.starts_with(":") {
            port = parse_port_text(tail.slice(1));
            if port < 0 {
                return err("Invalid port in target URL: " + raw);
            }
        }
    } else {
        let cpos = rest.index_of(":");
        if cpos >= 0 {
            host = rest.slice(0, cpos).lower();
            port = parse_port_text(rest.slice(cpos + 1));
            if port < 0 {
                return err("Invalid port in target URL: " + raw);
            }
        } else {
            host = rest.lower();
        }
    }
    if len(host) == 0 {
        return err("Target URL has no host: " + raw);
    }
    if port == 0 {
        port = default_port_for(scheme);
    }

    let hv = validate_host(host);
    if hv.is_err() {
        return err("Invalid host in target URL: " + string(hv.unwrap_err()));
    }
    return ok(map(
        "raw", raw,
        "scheme", scheme,
        "host", string(hv.unwrap()),
        "port", port,
        "user", user,
        "password", pass,
        "path", path
    ));
}

// ---------------------------------------------------------------------------
// Tool discovery
// ---------------------------------------------------------------------------

fn os_name() -> string {
    let win = env("OS");
    if win.is_some() {
        if string(win.unwrap()).lower().contains("windows") {
            return "windows";
        }
    }
    let u = exec_capture("uname", list("-s"), null);
    if u.is_ok() {
        let cap = u.unwrap();
        if int(cap["code"]) == 0 {
            let s = core.to_text(cap["stdout"]).trim().lower();
            if s.contains("darwin") {
                return "macos";
            }
        }
    }
    return "linux";
}

fn lookup_path(bin_name: string) -> string {
    let lookup = "which";
    if os_name() == "windows" {
        lookup = "where";
    }
    let res = exec_capture(lookup, list(bin_name), null);
    if res.is_err() {
        return "";
    }
    let cap = res.unwrap();
    if int(cap["code"]) != 0 {
        return "";
    }
    let first = core.to_text(cap["stdout"]).trim().split("\n");
    if len(first) == 0 {
        return "";
    }
    let p = string(first[0]).trim();
    if len(p) > 0 {
        return p;
    }
    return "";
}

fn curl_works(bin: string) -> bool {
    let r = exec_capture(bin, list("--version"), null);
    if r.is_err() {
        return false;
    }
    return int(r.unwrap()["code"]) == 0;
}

/// Resolve curl: explicit option, then SPID3R_NETSTACK_CURL, then PATH.
public fn resolve_curl(o: map = null) {
    let explicit = "";
    if o != null {
        explicit = core.field(o, "curl_path", "").trim();
    }
    if len(explicit) > 0 {
        if curl_works(explicit) {
            return ok(explicit);
        }
        return err("curl at '" + explicit + "' is not usable (run '" + explicit + " --version' to inspect the failure)");
    }
    let env_path = core.env_text("SPID3R_NETSTACK_CURL", "");
    if len(env_path) > 0 {
        return ok(env_path);
    }
    if curl_works("curl") {
        return ok("curl");
    }
    return err("curl not found on PATH; it is required for FTP/FTPS transfers (and SFTP via curl). Install curl or set SPID3R_NETSTACK_CURL to the full curl path.");
}

/// Resolve the OpenSSH sftp client: explicit option, then
/// SPID3R_NETSTACK_SFTP, then a PATH lookup.
public fn resolve_sftp(o: map = null) {
    let explicit = "";
    if o != null {
        explicit = core.field(o, "sftp_path", "").trim();
    }
    if len(explicit) > 0 {
        return ok(explicit);
    }
    let env_path = core.env_text("SPID3R_NETSTACK_SFTP", "");
    if len(env_path) > 0 {
        return ok(env_path);
    }
    let p = lookup_path("sftp");
    if len(p) > 0 {
        return ok(p);
    }
    return err("sftp not found on PATH; it is the fallback engine for SFTP transfers. Install the OpenSSH client or set SPID3R_NETSTACK_SFTP to the full sftp path.");
}

fn effective_user(t: map, o: map) -> string {
    let u = core.field(o, "user", "").trim();
    if len(u) > 0 {
        return u;
    }
    return string(t["user"]);
}

fn effective_password(t: map, o: map) -> string {
    let p = core.field(o, "password", "");
    if len(p) > 0 {
        return p;
    }
    return string(t["password"]);
}

fn check_creds(t: map, o: map) {
    let uv = validate_user(effective_user(t, o));
    if uv.is_err() {
        return err("Invalid user: " + string(uv.unwrap_err()));
    }
    let pv = validate_password(effective_password(t, o));
    if pv.is_err() {
        return err("Invalid password: " + string(pv.unwrap_err()));
    }
    return ok(map("user", string(uv.unwrap()), "password", string(pv.unwrap())));
}

/// Pick the engine for SFTP. Returns ok(map("engine", "curl"|"sftp", "bin", path)).
/// For FTP/FTPS the engine is always curl (see resolve_curl).
fn pick_sftp_engine(o: map) {
    let engine = core.field(o, "engine", "auto").trim().lower();
    if engine == "curl" {
        let c = resolve_curl(o);
        if c.is_err() {
            return err("SFTP engine 'curl' requested: " + string(c.unwrap_err()));
        }
        return ok(map("engine", "curl", "bin", c.unwrap()));
    }
    if engine == "sftp" {
        let s = resolve_sftp(o);
        if s.is_err() {
            return err("SFTP engine 'sftp' requested: " + string(s.unwrap_err()));
        }
        return ok(map("engine", "sftp", "bin", s.unwrap()));
    }
    // auto: prefer curl, fall back to the OpenSSH client.
    let c = resolve_curl(o);
    if c.is_ok() {
        return ok(map("engine", "curl", "bin", c.unwrap()));
    }
    let s = resolve_sftp(o);
    if s.is_ok() {
        return ok(map("engine", "sftp", "bin", s.unwrap()));
    }
    return err("No usable SFTP engine. " + string(c.unwrap_err()) + " " + string(s.unwrap_err()));
}

/// Report which engines are usable on this machine.
public fn capabilities() {
    let c = resolve_curl(null);
    let curl_ok = c.is_ok();
    let curl_path = "";
    if curl_ok {
        curl_path = string(c.unwrap());
    }
    let s = resolve_sftp(null);
    let sftp_ok = s.is_ok();
    let sftp_path = "";
    if sftp_ok {
        sftp_path = string(s.unwrap());
    }
    return ok(map(
        "ftp", curl_ok,
        "ftps", curl_ok,
        "sftp_curl", curl_ok,
        "sftp_client", sftp_ok,
        "sftp", curl_ok or sftp_ok,
        "curl_path", curl_path,
        "sftp_path", sftp_path
    ));
}

fn first_line(text: string) -> string {
    let lines = string(text).trim().split("\n");
    if len(lines) == 0 {
        return "";
    }
    return string(lines[0]).trim();
}

/// Capabilities plus resolved tool details and version strings.
public fn probe() {
    let caps = capabilities().unwrap();
    let curl_ver = "";
    if caps["ftp"] {
        let r = exec_capture(caps["curl_path"], list("--version"), null);
        if r.is_ok() and int(r.unwrap()["code"]) == 0 {
            curl_ver = first_line(core.to_text(r.unwrap()["stdout"]));
        }
    }
    return ok(map(
        "capabilities", caps,
        "curl_version", curl_ver,
        "sshpass", len(lookup_path("sshpass")) > 0,
        "engine_note", "SFTP prefers curl; set engine='sftp' to force the OpenSSH client"
    ));
}

// ---------------------------------------------------------------------------
// curl plumbing
// ---------------------------------------------------------------------------

fn norm_opts(opts) -> map {
    let base = default_opts();
    if opts == null {
        return base;
    }
    return core.merge(base, opts);
}

fn common_curl_args(o: map) -> list {
    let argv = list("-sS");
    if core.bfield(o, "insecure", false) {
        argv.push("-k");
    }
    if core.bfield(o, "ssl", false) {
        argv.push("--ssl-reqd");
    }
    if core.bfield(o, "active_mode", false) {
        argv.push("--ftp-port");
        argv.push("-");
    }
    let ms = core.ifield(o, "timeout_ms", 0);
    if ms < 0 or ms > MAX_TIMEOUT_MS {
        ms = 0;
    }
    if ms > 0 {
        let secs = int(ms / 1000);
        if secs < 1 {
            secs = 1;
        }
        argv.push("--connect-timeout");
        argv.push(string(secs));
        argv.push("--max-time");
        argv.push(string(secs));
    }
    return argv;
}

fn auth_args(user: string, password: string) -> list {
    if len(user) > 0 {
        return list("--user", user + ":" + password);
    }
    return list();
}

fn sftp_key_args(o: map) -> list {
    let key = core.field(o, "private_key", "").trim();
    if len(key) > 0 {
        return list("--key", key);
    }
    return list();
}

/// Build "scheme://host[:port]/path". Port <= 0 is omitted (scheme default).
fn remote_url(scheme: string, host: string, port: int, path: string) {
    let pv = validate_port(port);
    if pv.is_err() {
        return pv;
    }
    let url = scheme + "://" + host;
    if int(port) > 0 {
        url = url + ":" + string(int(port));
    }
    url = url + path;
    return ok(url);
}

fn run_curl(bin: string, argv: list, what: string) {
    let t0 = now_ms();
    let r = exec_capture(bin, argv, null);
    if r.is_err() {
        return err("Failed to execute curl for " + what + ": " + string(r.unwrap_err()));
    }
    let cap = r.unwrap();
    let code = int(cap["code"]);
    let stderr = core.to_text(cap["stderr"]).trim();
    let stdout = core.to_text(cap["stdout"]);
    if code != 0 {
        let msg = stderr;
        if len(msg) == 0 {
            msg = stdout.trim();
        }
        if len(msg) == 0 {
            msg = what + " exited with code " + string(code);
        }
        return err(msg);
    }
    return ok(map("stdout", stdout, "stderr", stderr, "duration_ms", now_ms() - t0));
}

// ---------------------------------------------------------------------------
// sftp client plumbing (OpenSSH fallback)
// ---------------------------------------------------------------------------

fn sftp_session(t: map, o: map) {
    let sres = resolve_sftp(o);
    if sres.is_err() {
        return sres;
    }
    let sbin = sres.unwrap();
    let creds = check_creds(t, o);
    if creds.is_err() {
        return creds;
    }
    let user = creds.unwrap()["user"];
    let password = creds.unwrap()["password"];
    let host = string(t["host"]);
    let host_arg = host;
    if len(user) > 0 {
        host_arg = user + "@" + host;
    }

    let sftp_args = list("-b", "-");
    let port = int(t["port"]);
    if port > 0 and port != DEFAULT_SFTP_PORT {
        sftp_args.push("-P");
        sftp_args.push(string(port));
    }
    let key = core.field(o, "private_key", "").trim();
    if len(key) > 0 {
        sftp_args.push("-i");
        sftp_args.push(key);
    }
    let known_hosts = core.field(o, "known_hosts", "").trim();
    if len(known_hosts) > 0 {
        sftp_args.push("-o");
        sftp_args.push("UserKnownHostsFile=" + known_hosts);
    }
    if core.bfield(o, "insecure", false) {
        sftp_args.push("-o");
        sftp_args.push("StrictHostKeyChecking=no");
    }

    let argv = list();
    let bin = sbin;
    if len(password) > 0 {
        let sp = lookup_path("sshpass");
        if len(sp) == 0 {
            return err("The sftp fallback needs sshpass for password authentication, and it was not found on PATH. Options: (1) install sshpass, (2) use key-based auth via the private_key option, or (3) set engine='curl' so curl performs the transfer.");
        }
        bin = sp;
        argv.push("-p");
        argv.push(password);
    } else {
        sftp_args.push("-o");
        sftp_args.push("BatchMode=yes");
    }
    argv.push(sbin);
    for a in sftp_args {
        argv.push(a);
    }
    argv.push(host_arg);
    return ok(map("bin", bin, "argv", argv));
}

fn run_sftp_client(sess: map, batch_text: string, what: string) {
    let t0 = now_ms();
    let r = exec_capture(sess["bin"], sess["argv"], batch_text);
    if r.is_err() {
        return err("Failed to execute sftp for " + what + ": " + string(r.unwrap_err()));
    }
    let cap = r.unwrap();
    let code = int(cap["code"]);
    let stderr = core.to_text(cap["stderr"]).trim();
    let stdout = core.to_text(cap["stdout"]);
    if code != 0 {
        let msg = stderr;
        if len(msg) == 0 {
            msg = stdout.trim();
        }
        if len(msg) == 0 {
            msg = what + " exited with code " + string(code);
        }
        return err(msg);
    }
    return ok(map("stdout", stdout, "stderr", stderr, "duration_ms", now_ms() - t0));
}

// ---------------------------------------------------------------------------
// LIST output parsing
// ---------------------------------------------------------------------------

fn int_token(s: string) -> int {
    try {
        return int(s);
    } catch (_e) {
        return 0;
    }
}

fn join_from(parts: list, start: int) -> string {
    let out = "";
    let i = 0;
    for p in parts {
        if i >= start {
            if len(out) > 0 {
                out = out + " ";
            }
            out = out + string(p);
        }
        i = i + 1;
    }
    return out;
}

fn last_token(parts: list) -> string {
    if len(parts) == 0 {
        return "";
    }
    return string(parts[len(parts) - 1]);
}

/// Best-effort parse of one LIST line (Unix ls, Windows DOS, ISO date or
/// MLSD fact format). Unknown shapes degrade to name-only entries.
fn parse_list_line(line: string) -> map {
    let t = string(line).trim();
    let parts = t.replace("\t", " ").split(" ");
    let toks = list();
    for p in parts {
        let s = string(p).trim();
        if len(s) > 0 {
            toks.push(s);
        }
    }
    let low = t.lower();

    // MLSD fact lines: "type=dir;size=512; name"
    if low.contains("type=") {
        let chunks = t.split(";");
        let name = string(chunks[len(chunks) - 1]).trim();
        let is_dir = low.contains("type=dir") or low.contains("type=cdir");
        let size = 0;
        let size_pos = low.index_of("size=");
        if size_pos >= 0 {
            let after = t.slice(size_pos + 5);
            let end = after.index_of(";");
            if end >= 0 {
                after = after.slice(0, end);
            }
            size = int_token(after.trim());
        }
        return map("name", name, "is_dir", is_dir, "size", size, "raw", t);
    }

    // Unix "ls -l": drwxr-xr-x  2 user group 4096 Dec  5 02:00 name
    if len(toks) >= 9 {
        let perms = string(toks[0]);
        if len(perms) >= 10 and (perms.contains("r") or perms.contains("w") or perms.contains("-")) {
            let is_dir = string(perms.slice(0, 1)) == "d";
            return map(
                "name", join_from(toks, 8),
                "is_dir", is_dir,
                "size", int_token(string(toks[4])),
                "raw", t
            );
        }
    }

    // Windows DOS: "12-05-26  02:00AM <DIR> name" / "... 12345 name"
    if len(toks) >= 4 and toks[0].index_of("/") >= 0 and toks[1].index_of(":") >= 0 {
        let sz = string(toks[2]);
        return map(
            "name", join_from(toks, 3),
            "is_dir", sz == "<DIR>",
            "size", int_token(sz),
            "raw", t
        );
    }

    // ISO date: "2026-12-05 02:00 4096 name"
    if len(toks) >= 4 and len(string(toks[0])) == 10 and toks[0].index_of("-") == 4 and toks[1].index_of(":") >= 0 {
        return map(
            "name", join_from(toks, 3),
            "is_dir", false,
            "size", int_token(string(toks[2])),
            "raw", t
        );
    }

    return map("name", last_token(toks), "is_dir", false, "size", 0, "raw", t);
}

fn parse_listing(text: string) -> list {
    let out = list();
    let raw = string(text).replace("\r", "").split("\n");
    for line in raw {
        let t = string(line).trim();
        if len(t) > 0 {
            let low = t.lower();
            if not low.starts_with("total ") and not t.starts_with("sftp>") and not t.starts_with("remote:") and not t.starts_with("local:") {
                out.push(parse_list_line(t));
            }
        }
    }
    return out;
}

// ---------------------------------------------------------------------------
// Public operations
// ---------------------------------------------------------------------------

fn op_base(t: map, o: map, op: string) {
    let scheme = string(t["scheme"]);
    let creds = check_creds(t, o);
    if creds.is_err() {
        return err(op + " failed: " + string(creds.unwrap_err()));
    }
    let port = int(t["port"]);
    if scheme == "sftp" {
        let pv = validate_port(port);
        if pv.is_err() {
            return err(op + " failed: " + string(pv.unwrap_err()));
        }
    }
    return ok(map("scheme", scheme, "host", string(t["host"]), "port", port));
}

fn guard_remote_file(t: map) {
    let path = string(t["path"]);
    let v = validate_remote_path(path);
    if v.is_err() {
        return v;
    }
    if path == "/" or path.ends_with("/") {
        return err("Remote path must name a file, not a directory: " + path);
    }
    return ok(path);
}

fn guard_remote_dir(t: map) {
    let path = string(t["path"]);
    let v = validate_remote_path(path);
    if v.is_err() {
        return v;
    }
    return ok(path);
}

/// Upload a local file to a remote path.
///   upload("ftp://host.example.com/dir/file.zip", "C:/tmp/file.zip")
///   upload("sftp://user@host.example.com/dir/file.zip", "file.zip",
///          map("private_key", "C:/keys/id_rsa"))
/// Payload: op, engine, scheme, host, port, remote, local, size, duration_ms.
public fn upload(target: string, local_path: string, opts = null) {
    let t = parse_target(target);
    if t.is_err() {
        return t;
    }
    let tm = t.unwrap();
    let o = norm_opts(opts);
    let lv = validate_local_path(local_path);
    if lv.is_err() {
        return lv;
    }
    let rp = guard_remote_file(tm);
    if rp.is_err() {
        return rp;
    }
    let base = op_base(tm, o, "upload");
    if base.is_err() {
        return base;
    }
    let sz = file_size(local_path);
    if sz.is_err() {
        return err("Cannot read local file '" + local_path + "': " + string(sz.unwrap_err()));
    }
    let size = int(sz.unwrap());
    let t0 = now_ms();
    let scheme = base.unwrap()["scheme"];
    let host = base.unwrap()["host"];
    let port = base.unwrap()["port"];
    let creds = check_creds(tm, o).unwrap();
    let user = creds["user"];
    let password = creds["password"];

    if scheme == "sftp" {
        let pick = pick_sftp_engine(o);
        if pick.is_err() {
            return pick;
        }
        let engine = pick.unwrap()["engine"];
        let bin = pick.unwrap()["bin"];
        if engine == "curl" {
            let uv = remote_url("sftp", host, port, rp.unwrap());
            if uv.is_err() {
                return uv;
            }
            let argv = common_curl_args(o);
            let aa = auth_args(user, password);
            for a in aa {
                argv.push(a);
            }
            let ka = sftp_key_args(o);
            for a in ka {
                argv.push(a);
            }
            argv.push("-T");
            argv.push(local_path);
            argv.push(uv.unwrap());
            let r = run_curl(bin, argv, "sftp upload");
            if r.is_err() {
                return err("SFTP upload of '" + local_path + "' failed: " + string(r.unwrap_err()));
            }
            return ok(map(
                "op", "upload", "engine", "curl", "scheme", scheme,
                "host", host, "port", port,
                "remote", rp.unwrap(), "local", local_path,
                "size", size, "duration_ms", now_ms() - t0
            ));
        }
        let sess = sftp_session(tm, o);
        if sess.is_err() {
            return sess;
        }
        let batch = "put \"" + local_path + "\" \"" + rp.unwrap() + "\"\n";
        let r = run_sftp_client(sess.unwrap(), batch, "sftp upload");
        if r.is_err() {
            return err("SFTP upload of '" + local_path + "' failed: " + string(r.unwrap_err()));
        }
        return ok(map(
            "op", "upload", "engine", "sftp", "scheme", scheme,
            "host", host, "port", port,
            "remote", rp.unwrap(), "local", local_path,
            "size", size, "duration_ms", now_ms() - t0
        ));
    }

    // FTP / FTPS via curl
    let cres = resolve_curl(o);
    if cres.is_err() {
        return err("FTP upload failed: " + string(cres.unwrap_err()));
    }
    let uv = remote_url(scheme, host, port, rp.unwrap());
    if uv.is_err() {
        return uv;
    }
    let argv = common_curl_args(o);
    let aa = auth_args(user, password);
    for a in aa {
        argv.push(a);
    }
    argv.push("-T");
    argv.push(local_path);
    argv.push(uv.unwrap());
    let r = run_curl(cres.unwrap(), argv, "FTP upload");
    if r.is_err() {
        return err("FTP upload of '" + local_path + "' failed: " + string(r.unwrap_err()));
    }
    return ok(map(
        "op", "upload", "engine", "curl", "scheme", scheme,
        "host", host, "port", port,
        "remote", rp.unwrap(), "local", local_path,
        "size", size, "duration_ms", now_ms() - t0
    ));
}

/// Download a remote file to a local path.
///   download("sftp://user@host/dir/report.pdf", "report.pdf")
/// Payload: op, engine, scheme, host, port, remote, local, size, duration_ms.
public fn download(target: string, local_path: string, opts = null) {
    let t = parse_target(target);
    if t.is_err() {
        return t;
    }
    let tm = t.unwrap();
    let o = norm_opts(opts);
    let lv = validate_local_path(local_path);
    if lv.is_err() {
        return lv;
    }
    let rp = guard_remote_file(tm);
    if rp.is_err() {
        return rp;
    }
    let base = op_base(tm, o, "download");
    if base.is_err() {
        return base;
    }
    let t0 = now_ms();
    let scheme = base.unwrap()["scheme"];
    let host = base.unwrap()["host"];
    let port = base.unwrap()["port"];
    let creds = check_creds(tm, o).unwrap();
    let user = creds["user"];
    let password = creds["password"];
    let engine_name = "curl";

    if scheme == "sftp" {
        let pick = pick_sftp_engine(o);
        if pick.is_err() {
            return pick;
        }
        engine_name = string(pick.unwrap()["engine"]);
        let bin = pick.unwrap()["bin"];
        if engine_name == "curl" {
            let uv = remote_url("sftp", host, port, rp.unwrap());
            if uv.is_err() {
                return uv;
            }
            let argv = common_curl_args(o);
            let aa = auth_args(user, password);
            for a in aa {
                argv.push(a);
            }
            let ka = sftp_key_args(o);
            for a in ka {
                argv.push(a);
            }
            argv.push(uv.unwrap());
            argv.push("-o");
            argv.push(local_path);
            let r = run_curl(bin, argv, "sftp download");
            if r.is_err() {
                return err("SFTP download of '" + rp.unwrap() + "' failed: " + string(r.unwrap_err()));
            }
        } else {
            let sess = sftp_session(tm, o);
            if sess.is_err() {
                return sess;
            }
            let batch = "get \"" + rp.unwrap() + "\" \"" + local_path + "\"\n";
            let r = run_sftp_client(sess.unwrap(), batch, "sftp download");
            if r.is_err() {
                return err("SFTP download of '" + rp.unwrap() + "' failed: " + string(r.unwrap_err()));
            }
        }
    } else {
        // FTP / FTPS via curl
        let cres = resolve_curl(o);
        if cres.is_err() {
            return err("FTP download failed: " + string(cres.unwrap_err()));
        }
        let uv = remote_url(scheme, host, port, rp.unwrap());
        if uv.is_err() {
            return uv;
        }
        let argv = common_curl_args(o);
        let aa = auth_args(user, password);
        for a in aa {
            argv.push(a);
        }
        argv.push(uv.unwrap());
        argv.push("-o");
        argv.push(local_path);
        let r = run_curl(cres.unwrap(), argv, "FTP download");
        if r.is_err() {
            return err("FTP download of '" + rp.unwrap() + "' failed: " + string(r.unwrap_err()));
        }
    }

    let fs = file_size(local_path);
    let size = 0;
    if fs.is_ok() {
        size = int(fs.unwrap());
    }
    return ok(map(
        "op", "download", "engine", engine_name,
        "scheme", scheme, "host", host, "port", port,
        "remote", rp.unwrap(), "local", local_path,
        "size", size, "duration_ms", now_ms() - t0
    ));
}

/// List a remote directory (or a single file's entry).
///   list_remote("ftp://host.example.com/pub/", map("user", "anonymous"))
/// Payload: op, engine, scheme, host, port, remote_dir, entries (list of
/// maps with name / is_dir / size / raw), count, duration_ms.
/// (Named list_remote because `list` would shadow the builtin list()
/// constructor inside this module.)
public fn list_remote(target: string, opts = null) {
    let t = parse_target(target);
    if t.is_err() {
        return t;
    }
    let tm = t.unwrap();
    let o = norm_opts(opts);
    let rd = guard_remote_dir(tm);
    if rd.is_err() {
        return rd;
    }
    let base = op_base(tm, o, "list");
    if base.is_err() {
        return base;
    }
    let t0 = now_ms();
    let scheme = base.unwrap()["scheme"];
    let host = base.unwrap()["host"];
    let port = base.unwrap()["port"];
    let creds = check_creds(tm, o).unwrap();
    let user = creds["user"];
    let password = creds["password"];
    let dir_path = rd.unwrap();

    if scheme == "sftp" {
        let pick = pick_sftp_engine(o);
        if pick.is_err() {
            return pick;
        }
        let engine = pick.unwrap()["engine"];
        let bin = pick.unwrap()["bin"];
        if engine == "curl" {
            let uv = remote_url("sftp", host, port, dir_path);
            if uv.is_err() {
                return uv;
            }
            let argv = common_curl_args(o);
            let aa = auth_args(user, password);
            for a in aa {
                argv.push(a);
            }
            let ka = sftp_key_args(o);
            for a in ka {
                argv.push(a);
            }
            argv.push(uv.unwrap());
            let r = run_curl(bin, argv, "sftp list");
            if r.is_err() {
                return err("SFTP listing of '" + dir_path + "' failed: " + string(r.unwrap_err()));
            }
            let entries = parse_listing(r.unwrap()["stdout"]);
            return ok(map(
                "op", "list", "engine", "curl", "scheme", scheme,
                "host", host, "port", port, "remote_dir", dir_path,
                "entries", entries, "count", len(entries),
                "duration_ms", now_ms() - t0
            ));
        }
        let sess = sftp_session(tm, o);
        if sess.is_err() {
            return sess;
        }
        let batch = "ls -l \"" + dir_path + "\"\n";
        let r = run_sftp_client(sess.unwrap(), batch, "sftp list");
        if r.is_err() {
            return err("SFTP listing of '" + dir_path + "' failed: " + string(r.unwrap_err()));
        }
        let entries = parse_listing(r.unwrap()["stdout"]);
        return ok(map(
            "op", "list", "engine", "sftp", "scheme", scheme,
            "host", host, "port", port, "remote_dir", dir_path,
            "entries", entries, "count", len(entries),
            "duration_ms", now_ms() - t0
        ));
    }

    // FTP / FTPS via curl. Directories need a trailing "/" for LIST.
    let cres = resolve_curl(o);
    if cres.is_err() {
        return err("FTP listing failed: " + string(cres.unwrap_err()));
    }
    let list_path = dir_path;
    if not list_path.ends_with("/") {
        list_path = list_path + "/";
    }
    let uv = remote_url(scheme, host, port, list_path);
    if uv.is_err() {
        return uv;
    }
    let argv = common_curl_args(o);
    let aa = auth_args(user, password);
    for a in aa {
        argv.push(a);
    }
    argv.push(uv.unwrap());
    let r = run_curl(cres.unwrap(), argv, "FTP list");
    if r.is_err() {
        return err("FTP listing of '" + list_path + "' failed: " + string(r.unwrap_err()));
    }
    let entries = parse_listing(r.unwrap()["stdout"]);
    return ok(map(
        "op", "list", "engine", "curl", "scheme", scheme,
        "host", host, "port", port, "remote_dir", list_path,
        "entries", entries, "count", len(entries),
        "duration_ms", now_ms() - t0
    ));
}

/// Delete a remote file.
///   delete("ftp://host.example.com/pub/old.zip")
/// Payload: op, engine, scheme, host, port, remote, duration_ms.
public fn delete(target: string, opts = null) {
    let t = parse_target(target);
    if t.is_err() {
        return t;
    }
    let tm = t.unwrap();
    let o = norm_opts(opts);
    let rp = guard_remote_file(tm);
    if rp.is_err() {
        return rp;
    }
    let base = op_base(tm, o, "delete");
    if base.is_err() {
        return base;
    }
    let t0 = now_ms();
    let scheme = base.unwrap()["scheme"];
    let host = base.unwrap()["host"];
    let port = base.unwrap()["port"];
    let creds = check_creds(tm, o).unwrap();
    let user = creds["user"];
    let password = creds["password"];

    if scheme == "sftp" {
        let pick = pick_sftp_engine(o);
        if pick.is_err() {
            return pick;
        }
        let engine = pick.unwrap()["engine"];
        let bin = pick.unwrap()["bin"];
        if engine == "curl" {
            let uv = remote_url("sftp", host, port, "/");
            if uv.is_err() {
                return uv;
            }
            let argv = common_curl_args(o);
            let aa = auth_args(user, password);
            for a in aa {
                argv.push(a);
            }
            let ka = sftp_key_args(o);
            for a in ka {
                argv.push(a);
            }
            argv.push("-Q");
            argv.push("rm " + rp.unwrap());
            argv.push(uv.unwrap());
            let r = run_curl(bin, argv, "sftp delete");
            if r.is_err() {
                return err("SFTP delete of '" + rp.unwrap() + "' failed: " + string(r.unwrap_err()));
            }
            return ok(map(
                "op", "delete", "engine", "curl", "scheme", scheme,
                "host", host, "port", port, "remote", rp.unwrap(),
                "duration_ms", now_ms() - t0
            ));
        }
        let sess = sftp_session(tm, o);
        if sess.is_err() {
            return sess;
        }
        let batch = "rm \"" + rp.unwrap() + "\"\n";
        let r = run_sftp_client(sess.unwrap(), batch, "sftp delete");
        if r.is_err() {
            return err("SFTP delete of '" + rp.unwrap() + "' failed: " + string(r.unwrap_err()));
        }
        return ok(map(
            "op", "delete", "engine", "sftp", "scheme", scheme,
            "host", host, "port", port, "remote", rp.unwrap(),
            "duration_ms", now_ms() - t0
        ));
    }

    // FTP / FTPS via curl QUOTE: DELE against the server root.
    let cres = resolve_curl(o);
    if cres.is_err() {
        return err("FTP delete failed: " + string(cres.unwrap_err()));
    }
    let uv = remote_url(scheme, host, port, "/");
    if uv.is_err() {
        return uv;
    }
    let argv = common_curl_args(o);
    let aa = auth_args(user, password);
    for a in aa {
        argv.push(a);
    }
    argv.push("-Q");
    argv.push("DELE " + rp.unwrap());
    argv.push(uv.unwrap());
    let r = run_curl(cres.unwrap(), argv, "FTP delete");
    if r.is_err() {
        return err("FTP delete of '" + rp.unwrap() + "' failed: " + string(r.unwrap_err()));
    }
    return ok(map(
        "op", "delete", "engine", "curl", "scheme", scheme,
        "host", host, "port", port, "remote", rp.unwrap(),
        "duration_ms", now_ms() - t0
    ));
}

/// Create a remote directory (parent directories are not auto-created).
///   mkdir("sftp://user@host/uploads/new")
/// Payload: op, engine, scheme, host, port, remote_dir, duration_ms.
public fn mkdir(target: string, opts = null) {
    let t = parse_target(target);
    if t.is_err() {
        return t;
    }
    let tm = t.unwrap();
    let o = norm_opts(opts);
    let rd = guard_remote_dir(tm);
    if rd.is_err() {
        return rd;
    }
    let base = op_base(tm, o, "mkdir");
    if base.is_err() {
        return base;
    }
    let t0 = now_ms();
    let scheme = base.unwrap()["scheme"];
    let host = base.unwrap()["host"];
    let port = base.unwrap()["port"];
    let creds = check_creds(tm, o).unwrap();
    let user = creds["user"];
    let password = creds["password"];
    let dir_path = rd.unwrap();

    if scheme == "sftp" {
        let pick = pick_sftp_engine(o);
        if pick.is_err() {
            return pick;
        }
        let engine = pick.unwrap()["engine"];
        let bin = pick.unwrap()["bin"];
        if engine == "curl" {
            let uv = remote_url("sftp", host, port, "/");
            if uv.is_err() {
                return uv;
            }
            let argv = common_curl_args(o);
            let aa = auth_args(user, password);
            for a in aa {
                argv.push(a);
            }
            let ka = sftp_key_args(o);
            for a in ka {
                argv.push(a);
            }
            argv.push("-Q");
            argv.push("mkdir " + dir_path);
            argv.push(uv.unwrap());
            let r = run_curl(bin, argv, "sftp mkdir");
            if r.is_err() {
                return err("SFTP mkdir of '" + dir_path + "' failed: " + string(r.unwrap_err()));
            }
            return ok(map(
                "op", "mkdir", "engine", "curl", "scheme", scheme,
                "host", host, "port", port, "remote_dir", dir_path,
                "duration_ms", now_ms() - t0
            ));
        }
        let sess = sftp_session(tm, o);
        if sess.is_err() {
            return sess;
        }
        let batch = "mkdir \"" + dir_path + "\"\n";
        let r = run_sftp_client(sess.unwrap(), batch, "sftp mkdir");
        if r.is_err() {
            return err("SFTP mkdir of '" + dir_path + "' failed: " + string(r.unwrap_err()));
        }
        return ok(map(
            "op", "mkdir", "engine", "sftp", "scheme", scheme,
            "host", host, "port", port, "remote_dir", dir_path,
            "duration_ms", now_ms() - t0
        ));
    }

    // FTP / FTPS via curl QUOTE: MKD against the server root.
    let cres = resolve_curl(o);
    if cres.is_err() {
        return err("FTP mkdir failed: " + string(cres.unwrap_err()));
    }
    let uv = remote_url(scheme, host, port, "/");
    if uv.is_err() {
        return uv;
    }
    let argv = common_curl_args(o);
    let aa = auth_args(user, password);
    for a in aa {
        argv.push(a);
    }
    argv.push("-Q");
    argv.push("MKD " + dir_path);
    argv.push(uv.unwrap());
    let r = run_curl(cres.unwrap(), argv, "FTP mkdir");
    if r.is_err() {
        return err("FTP mkdir of '" + dir_path + "' failed: " + string(r.unwrap_err()));
    }
    return ok(map(
        "op", "mkdir", "engine", "curl", "scheme", scheme,
        "host", host, "port", port, "remote_dir", dir_path,
        "duration_ms", now_ms() - t0
    ));
}
