// http.mt — HTTP/HTTPS client for netstack.
//
// One normalized entry point (request) plus convenience verbs, retries,
// timeouts, a cookie jar, multipart builders and upload/download helpers.
// Native transport is http_fetch; proxied requests are driven through
// curl via exec_capture with an argv list — never a shell interpreter.

import "core" as core;
import "url" as urlx;

const USER_AGENT: string = "netstack/0.1.0 (+spid3r)";
const MAX_RETRIES: int = 10;
const MAX_BACKOFF_MS: int = 8000;

/// Normalized request options. Recognized keys:
///   follow_redirects (bool, default true)
///   max_redirects    (int, default 8)
///   timeout_ms       (int, default 0 = no timeout; best-effort, see PLAN.md)
///   retries          (int, default 0, max 10)
///   retry_delay_ms   (int, default 400, doubles per retry up to 8 s)
///   retry_statuses   (list<int>, default 429/500/502/503/504)
///   proxy            (string, default "" = direct; routes through curl)
///   curl_path        (string, default "" = PATH lookup / SPID3R_NETSTACK_CURL)
public fn default_opts() -> map {
    return map(
        "follow_redirects", true,
        "max_redirects", 8,
        "timeout_ms", 0,
        "retries", 0,
        "retry_delay_ms", 400,
        "retry_statuses", list(429, 500, 502, 503, 504),
        "proxy", "",
        "curl_path", ""
    );
}

fn valid_method(m: string) -> bool {
    return m == "GET" or m == "HEAD" or m == "POST" or m == "PUT" or
        m == "DELETE" or m == "PATCH" or m == "OPTIONS";
}

/// Copy a caller-supplied header map (or start empty) for mutation.
fn header_map(headers) {
    let out = map();
    if headers == null {
        return out;
    }
    for (k, v) in headers {
        out[string(k)] = string(v);
    }
    return out;
}

/// Case-insensitive check for an existing header key.
fn has_header_key(hdrs: map, lower_name: string) -> bool {
    let want = lower_name.trim().lower();
    for (k, _v) in hdrs {
        if string(k).lower() == want {
            return true;
        }
    }
    return false;
}

/// Merge default options with caller options. Caller opts must be a map
/// or null (validated by request()).
fn effective_opts(opts) -> map {
    let base = default_opts();
    if opts == null {
        return base;
    }
    return core.merge(base, opts);
}

// ---------------------------------------------------------------------------
// Response normalization
// ---------------------------------------------------------------------------

fn normalize_response(m: string, target: string, resp: map, dur: int, engine: string) {
    let status = 0;
    if resp.has("status") and resp["status"] != null {
        status = int(resp["status"]);
    }
    let hdrs = map();
    if resp.has("headers") and resp["headers"] != null {
        for (k, v) in resp["headers"] {
            hdrs[string(k).lower()] = string(v);
        }
    }
    let text = "";
    if resp.has("body") and resp["body"] != null {
        text = string(resp["body"]);
    }
    let data = null;
    if resp.has("body_bytes") and resp["body_bytes"] != null {
        data = resp["body_bytes"];
    }
    return ok(map(
        "method", m,
        "url", target,
        "status", status,
        "headers", hdrs,
        "body", text,
        "body_bytes", data,
        "duration_ms", dur,
        "engine", engine
    ));
}

// ---------------------------------------------------------------------------
// Native transport
// ---------------------------------------------------------------------------

fn native_request(m: string, target: string, headers, body, o: map) {
    let hopts = map(
        "follow_redirects", core.bfield(o, "follow_redirects", true),
        "max_redirects", core.ifield(o, "max_redirects", 8)
    );
    let t0 = now_ms();
    let res = http_fetch(m, target, headers, body, hopts);
    let dur = now_ms() - t0;
    if res.is_err() {
        return err(string(res.unwrap_err()));
    }
    return normalize_response(m, target, res.unwrap(), dur, "native");
}

fn attempt_once(m: string, target: string, headers, body, o: map) {
    if len(core.field(o, "proxy", "")) > 0 {
        return request_curl(m, target, headers, body, o);
    }
    let tmo = core.ifield(o, "timeout_ms", 0);
    if tmo > 0 {
        let h = spawn(fn() {
            return native_request(m, target, headers, body, o);
        });
        let t0 = now_ms();
        while now_ms() - t0 < tmo {
            if h.is_done() {
                return h.join();
            }
            sleep_ms(15);
        }
        return err("Request timed out after " + string(tmo) + " ms (the connection is abandoned, not cancelled)");
    }
    return native_request(m, target, headers, body, o);
}

// ---------------------------------------------------------------------------
// Public request entry point
// ---------------------------------------------------------------------------

/// Perform an HTTP request. Returns ok(map) with keys method, url, status,
/// headers (lower-cased), body, body_bytes, duration_ms, engine — or err().
public fn request(method: string, target: string, headers = null, body = null, opts = null) {
    let m = string(method).trim().upper();
    if not valid_method(m) {
        return err("Unsupported HTTP method: " + method);
    }
    if not urlx.is_http_url(target) {
        return err("Invalid HTTP/HTTPS URL: " + target);
    }
    if opts != null and type_of(opts) != "map" {
        return err("opts must be a map or null");
    }
    let o = effective_opts(opts);
    let hdrs = header_map(headers);
    if not has_header_key(hdrs, "user-agent") {
        hdrs["User-Agent"] = USER_AGENT;
    }

    let rstats = o["retry_statuses"];
    if type_of(rstats) != "list" {
        rstats = list(429, 500, 502, 503, 504);
        o["retry_statuses"] = rstats;
    }
    let total = core.clamp_int(core.ifield(o, "retries", 0), 0, MAX_RETRIES) + 1;
    let delay = core.clamp_int(core.ifield(o, "retry_delay_ms", 400), 0, 60000);
    let result = err("Request did not run");
    let i = 0;
    while i < total {
        result = attempt_once(m, target, hdrs, body, o);
        let retry_now = false;
        if result.is_err() {
            retry_now = i < total - 1;
        } else {
            let st = int(result.unwrap()["status"]);
            retry_now = i < total - 1 and core.list_contains(rstats, st);
        }
        if not retry_now {
            return result;
        }
        if delay > 0 {
            sleep_ms(delay);
            if delay < MAX_BACKOFF_MS {
                delay = delay * 2;
            }
        }
        i += 1;
    }
    return result;
}

// ---------------------------------------------------------------------------
// Convenience verbs
// ---------------------------------------------------------------------------

public fn get(target: string, headers = null, opts = null) {
    return request("GET", target, headers, null, opts);
}

public fn head(target: string, headers = null, opts = null) {
    return request("HEAD", target, headers, null, opts);
}

public fn post(target: string, body, headers = null, opts = null) {
    return request("POST", target, headers, body, opts);
}

public fn put(target: string, body, headers = null, opts = null) {
    return request("PUT", target, headers, body, opts);
}

public fn patch(target: string, body, headers = null, opts = null) {
    return request("PATCH", target, headers, body, opts);
}

public fn delete(target: string, headers = null, opts = null) {
    return request("DELETE", target, headers, null, opts);
}

/// POST a JSON-serializable value with the right Content-Type.
public fn post_json(target: string, data, headers = null, opts = null) {
    let hdrs = header_map(headers);
    if not has_header_key(hdrs, "content-type") {
        hdrs["Content-Type"] = "application/json";
    }
    return request("POST", target, hdrs, core.json_text(data), opts);
}

/// POST form-encoded fields (map) with the right Content-Type.
public fn post_form(target: string, params: map, headers = null, opts = null) {
    let hdrs = header_map(headers);
    if not has_header_key(hdrs, "content-type") {
        hdrs["Content-Type"] = "application/x-www-form-urlencoded";
    }
    return request("POST", target, hdrs, urlx.encode_query(params), opts);
}

// ---------------------------------------------------------------------------
// Response helpers
// ---------------------------------------------------------------------------

/// Read a response header by name (case-insensitive), "" when absent.
public fn header(resp: map, name: string) -> string {
    let key = string(name).trim().lower();
    let hdrs = resp["headers"];
    if type_of(hdrs) == "map" and hdrs.has(key) {
        return string(hdrs[key]);
    }
    return "";
}

/// True when the response status is 2xx.
public fn ok_status(resp: map) -> bool {
    let st = int(resp["status"]);
    return st >= 200 and st <= 299;
}

/// "1xx" .. "5xx" label for a status code.
public fn status_family(code: int) -> string {
    if code >= 100 and code < 200 {
        return "1xx";
    }
    if code >= 200 and code < 300 {
        return "2xx";
    }
    if code >= 300 and code < 400 {
        return "3xx";
    }
    if code >= 400 and code < 500 {
        return "4xx";
    }
    if code >= 500 and code < 600 {
        return "5xx";
    }
    return "???";
}

/// GET + parse the body as JSON. Non-2xx statuses are errors. Payload:
/// status, data, headers, duration_ms.
public fn get_json(target: string, headers = null, opts = null) {
    let r = request("GET", target, headers, null, opts);
    if r.is_err() {
        return r;
    }
    return json_payload(r.unwrap());
}

fn json_payload(resp: map) {
    let st = int(resp["status"]);
    if not ok_status(resp) {
        return err("HTTP " + string(st) + ": " + core.preview(core.to_text(resp["body"]), 200));
    }
    let parsed = core.parse_json(string(resp["body"]), "response body");
    if parsed.is_err() {
        return parsed;
    }
    return ok(map(
        "status", st,
        "data", parsed.unwrap(),
        "headers", resp["headers"],
        "duration_ms", int(resp["duration_ms"])
    ));
}

// ---------------------------------------------------------------------------
// Multipart
// ---------------------------------------------------------------------------

fn random_boundary() -> string {
    let rb = random_bytes(12);
    if rb.is_err() {
        return "netstack-" + string(now_ms());
    }
    return "netstack-" + core.to_hex(rb.unwrap().to_list());
}

fn base_name(path: string) -> string {
    let p = string(path);
    let cut = -1;
    let i = 0;
    while i < len(p) {
        let ch = p.slice(i, i + 1);
        if ch == "/" or ch == "\\" {
            cut = i;
        }
        i += 1;
    }
    if cut < 0 {
        return p;
    }
    return p.slice(cut + 1);
}

/// Build a multipart/form-data body. `fields` is a map of text values;
/// `files` is a list of maps with keys name (required), path (file on disk)
/// or data (string/bytes), and optional filename, content_type.
/// Payload: boundary, content_type, body (bytes).
public fn build_multipart(fields: map = null, files: list = null) {
    let parts = list();
    if fields != null {
        for (k, v) in fields {
            parts.push(map("name", string(k), "value", string(v)));
        }
    }
    if files != null {
        for f in files {
            if type_of(f) != "map" or not f.has("name") {
                return err("Each multipart file part needs a 'name' key");
            }
            let part = map("name", string(f["name"]));
            let filename = "";
            if f.has("filename") {
                filename = string(f["filename"]);
            }
            if f.has("path") {
                let rb = read_bytes(string(f["path"]));
                if rb.is_err() {
                    return err("Cannot read upload file: " + string(rb.unwrap_err()));
                }
                part["data"] = rb.unwrap();
                if len(filename) == 0 {
                    filename = base_name(string(f["path"]));
                }
            } elif f.has("data") {
                part["data"] = f["data"];
            } else {
                return err("File part '" + string(f["name"]) + "' needs 'path' or 'data'");
            }
            if len(filename) == 0 {
                filename = "upload.bin";
            }
            part["filename"] = filename;
            if f.has("content_type") {
                part["content_type"] = string(f["content_type"]);
            } else {
                part["content_type"] = "application/octet-stream";
            }
            parts.push(part);
        }
    }
    let boundary = random_boundary();
    let built = multipart_build(boundary, parts);
    if built.is_err() {
        return built;
    }
    return ok(map(
        "boundary", boundary,
        "content_type", "multipart/form-data; boundary=" + boundary,
        "body", built.unwrap()
    ));
}

/// Parse a multipart body given its Content-Type header. Returns the parts
/// list: name, filename, content_type, headers, data (bytes), text, size.
public fn parse_multipart(body, content_type: string) {
    let text = core.to_text(body);
    let res = multipart_parse(text, string(content_type));
    if res.is_err() {
        return res;
    }
    return ok(res.unwrap()["parts"]);
}

/// POST one file from disk as a multipart form field.
public fn upload_file(target: string, field_name: string, path: string, headers = null, opts = null) {
    let files = list(map("name", field_name, "path", path));
    let mp = build_multipart(null, files);
    if mp.is_err() {
        return mp;
    }
    let m = mp.unwrap();
    let hdrs = header_map(headers);
    if not has_header_key(hdrs, "content-type") {
        hdrs["Content-Type"] = string(m["content_type"]);
    }
    return request("POST", target, hdrs, m["body"], opts);
}

// ---------------------------------------------------------------------------
// Download
// ---------------------------------------------------------------------------

/// Download a URL to a binary file. Payload: url, path, size, status,
/// content_type, duration_ms.
public fn download(target: string, path: string, headers = null, opts = null) {
    let r = request("GET", target, headers, null, opts);
    if r.is_err() {
        return r;
    }
    let resp = r.unwrap();
    let st = int(resp["status"]);
    if not ok_status(resp) {
        return err("HTTP " + string(st) + " while downloading " + target);
    }
    let data = resp["body_bytes"];
    if data == null {
        let wf = write_text_file(path, string(resp["body"]));
        if wf.is_err() {
            return wf;
        }
    } else {
        let wb = write_bytes(string(path), data);
        if wb.is_err() {
            return err("Cannot write " + path + ": " + string(wb.unwrap_err()));
        }
    }
    let size = 0;
    let fs = file_size(string(path));
    if fs.is_ok() {
        size = int(fs.unwrap());
    }
    return ok(map(
        "url", target,
        "path", path,
        "size", size,
        "status", st,
        "content_type", header(resp, "content-type"),
        "duration_ms", int(resp["duration_ms"])
    ));
}

fn write_text_file(path: string, text: string) {
    let fo = file_open(string(path), "w");
    if fo.is_err() {
        return err("Cannot open " + path + " for writing: " + string(fo.unwrap_err()));
    }
    let fd = fo.unwrap();
    let w = file_write(fd, text);
    file_close(fd);
    if w.is_err() {
        return err("Cannot write " + path + ": " + string(w.unwrap_err()));
    }
    return ok(true);
}

/// Download a URL to a text file (the decoded body string).
public fn download_text(target: string, path: string, headers = null, opts = null) {
    let r = request("GET", target, headers, null, opts);
    if r.is_err() {
        return r;
    }
    let resp = r.unwrap();
    let st = int(resp["status"]);
    if not ok_status(resp) {
        return err("HTTP " + string(st) + " while downloading " + target);
    }
    let wf = write_text_file(path, string(resp["body"]));
    if wf.is_err() {
        return wf;
    }
    return ok(map(
        "url", target,
        "path", path,
        "status", st,
        "content_type", header(resp, "content-type"),
        "duration_ms", int(resp["duration_ms"])
    ));
}

// ---------------------------------------------------------------------------
// Cookie jar (in-memory, keyed by host)
// ---------------------------------------------------------------------------

/// Create an empty cookie jar.
public fn new_cookie_jar() -> map {
    return map();
}

/// True when a comma-split segment starts a new cookie (name=value) rather
/// than a continuation of Expires=Wed, 21 Oct … or an attribute.
fn starts_new_cookie(segment: string) -> bool {
    let p = string(segment).trim();
    let eq = p.index_of("=");
    if eq <= 0 {
        return false;
    }
    let head = p.slice(0, eq).trim();
    if head.index_of(" ") >= 0 {
        return false;
    }
    let hl = head.lower();
    if hl == "path" or hl == "domain" or hl == "expires" or hl == "max-age" or
        hl == "samesite" or hl == "secure" or hl == "httponly" or hl == "version" {
        return false;
    }
    return true;
}

/// Split a comma-joined set-cookie header into individual cookie strings.
fn split_cookie_header(setc: string) -> list {
    let out = list();
    let current = "";
    for part in string(setc).split(",") {
        let p = string(part).trim();
        if len(p) == 0 {
            continue;
        }
        if len(current) == 0 {
            current = p;
        } elif starts_new_cookie(p) {
            out.push(current);
            current = p;
        } else {
            current = current + "," + p;
        }
    }
    if len(current) > 0 {
        out.push(current);
    }
    return out;
}

/// Store one cookie string ("name=value; Path=/; …") under its host.
fn store_cookie(jar: map, host: string, cookie_text: string) -> bool {
    let text = string(cookie_text).trim();
    let semi = text.index_of(";");
    let pair = text;
    if semi >= 0 {
        pair = text.slice(0, semi);
    }
    let eq = pair.index_of("=");
    if eq <= 0 {
        return false;
    }
    let name = pair.slice(0, eq).trim();
    let value = pair.slice(eq + 1).trim();
    if len(name) == 0 {
        return false;
    }
    // Attribute check: a Domain pointing elsewhere is only honored when the
    // current host is a suffix of it.
    if semi >= 0 {
        let attrs = text.slice(semi + 1).lower();
        if attrs.contains("domain=") {
            let dpos = attrs.index_of("domain=");
            let dtail = attrs.slice(dpos + 7);
            let dend = dtail.index_of(";");
            let dom = dtail;
            if dend >= 0 {
                dom = dtail.slice(0, dend);
            }
            dom = dom.trim();
            if len(dom) > 0 and not host.ends_with(dom) {
                return false;
            }
        }
    }
    if not jar.has(host) {
        jar[host] = map();
    }
    jar[host][name] = value;
    return true;
}

/// Store cookies from a response into the jar. Payload: stored (count).
public fn store_cookies(jar: map, target: string, resp: map) {
    let setc = header(resp, "set-cookie");
    if len(setc) == 0 {
        return ok(0);
    }
    let host = urlx.host_of(target);
    if len(host) == 0 {
        return err("Cannot derive a host from URL: " + target);
    }
    let stored = 0;
    for cookie_text in split_cookie_header(setc) {
        if store_cookie(jar, host, cookie_text) {
            stored += 1;
        }
    }
    return ok(stored);
}

/// Build the Cookie header value for a URL from the jar, "" when empty.
public fn cookie_header(jar: map, target: string) -> string {
    let host = urlx.host_of(target);
    if len(host) == 0 or not jar.has(host) {
        return "";
    }
    let cookies = jar[host];
    let out = "";
    for (name, value) in cookies {
        if len(out) > 0 {
            out = out + "; ";
        }
        out = out + string(name) + "=" + string(value);
    }
    return out;
}

/// Request that sends and stores cookies automatically.
public fn request_cookies(jar: map, method: string, target: string, headers = null, body = null, opts = null) {
    let hdrs = header_map(headers);
    let ck = cookie_header(jar, target);
    if len(ck) > 0 and not has_header_key(hdrs, "cookie") {
        hdrs["Cookie"] = ck;
    }
    let r = request(method, target, hdrs, body, opts);
    if r.is_ok() {
        store_cookies(jar, target, r.unwrap());
    }
    return r;
}

// ---------------------------------------------------------------------------
// Proxy transport (curl, no shell)
// ---------------------------------------------------------------------------

fn cleanup_curl(hdr_file: string, body_file: string) {
    try {
        file_delete(hdr_file);
    } catch (_e) {}
    try {
        file_delete(body_file);
    } catch (_e) {}
}

fn curl_works(bin: string) -> bool {
    let r = exec_capture(bin, list("--version"), null);
    if r.is_err() {
        return false;
    }
    return int(r.unwrap()["code"]) == 0;
}

fn resolve_curl(o: map) {
    let explicit = core.field(o, "curl_path", "");
    if len(explicit) > 0 {
        if curl_works(explicit) {
            return ok(explicit);
        }
        return err("curl at '" + explicit + "' is not usable");
    }
    let env_path = core.env_text("SPID3R_NETSTACK_CURL", "");
    if len(env_path) > 0 {
        return ok(env_path);
    }
    if curl_works("curl") {
        return ok("curl");
    }
    return err("curl not found on PATH; it is required for proxy support (or set SPID3R_NETSTACK_CURL)");
}

/// Parse the (possibly concatenated) curl header dump; returns the headers
/// of the final response block, keys lower-cased.
fn parse_head_block(text: string) -> map {
    let blocks = list();
    let current = list();
    for line in string(text).split("\n") {
        let t = string(line).trim();
        if len(t) == 0 {
            if len(current) > 0 {
                blocks.push(current);
                current = list();
            }
        } else {
            current.push(t);
        }
    }
    if len(current) > 0 {
        blocks.push(current);
    }
    let hdrs = map();
    if len(blocks) == 0 {
        return hdrs;
    }
    let last = blocks[len(blocks) - 1];
    for line in last {
        let s = string(line);
        if s.starts_with("HTTP/") {
            continue;
        }
        let c = s.index_of(":");
        if c <= 0 {
            continue;
        }
        let k = s.slice(0, c).trim().lower();
        let v = s.slice(c + 1).trim();
        if hdrs.has(k) {
            hdrs[k] = string(hdrs[k]) + ", " + v;
        } else {
            hdrs[k] = v;
        }
    }
    return hdrs;
}

fn curl_temp_base() -> string {
    let dir = core.env_text("TEMP", core.env_text("TMP", "."));
    let tag = "";
    let rb = random_bytes(6);
    if rb.is_err() {
        tag = string(now_ms());
    } else {
        tag = core.to_hex(rb.unwrap().to_list());
    }
    return dir + "/netstack-curl-" + tag;
}

fn request_curl(m: string, target: string, headers, body, o: map) {
    let cres = resolve_curl(o);
    if cres.is_err() {
        return cres;
    }
    let bin = cres.unwrap();
    let base = curl_temp_base();
    let hdr_file = base + ".hdr";
    let body_file = base + ".body";

    let argv = list("-sS", "-X", m);
    if core.bfield(o, "follow_redirects", true) {
        argv.push("-L");
    }
    let tmo = core.ifield(o, "timeout_ms", 0);
    if tmo > 0 {
        argv.push("--max-time");
        argv.push(string(int(tmo / 1000) + 1));
    }
    argv.push("--connect-timeout");
    argv.push("10");
    argv.push("--proxy");
    argv.push(core.field(o, "proxy", ""));
    argv.push("-D");
    argv.push(hdr_file);
    argv.push("-o");
    argv.push(body_file);
    argv.push("-w");
    argv.push(chr(37) + chr(123) + "http_code" + chr(125));
    if headers != null {
        for (k, v) in headers {
            argv.push("-H");
            argv.push(string(k) + ": " + string(v));
        }
    }
    let has_body = body != null and m != "GET" and m != "HEAD";
    if has_body {
        argv.push("--data-binary");
        argv.push("@-");
    }
    argv.push(target);

    let stdin_text = "";
    if has_body {
        stdin_text = core.to_text(body);
    }
    let t0 = now_ms();
    let r = exec_capture(bin, argv, stdin_text);
    let dur = now_ms() - t0;
    if r.is_err() {
        cleanup_curl(hdr_file, body_file);
        return err("curl failed: " + string(r.unwrap_err()));
    }
    let cap = r.unwrap();
    let code = int(cap["code"]);
    let stderr = core.to_text(cap["stderr"]).trim();
    let note = "";
    if len(stderr) > 0 {
        note = " " + stderr;
    }
    if code != 0 {
        cleanup_curl(hdr_file, body_file);
        return err("curl exited with code " + string(code) + note);
    }
    let st_text = core.to_text(cap["stdout"]).trim();
    if len(st_text) == 0 {
        cleanup_curl(hdr_file, body_file);
        return err("curl did not report a status code" + note);
    }
    let status = 0;
    try {
        status = int(st_text);
    } catch (_e) {
        cleanup_curl(hdr_file, body_file);
        return err("curl reported a non-numeric status: " + st_text);
    }
    let hdrs = map();
    let hb = read_bytes(hdr_file);
    if hb.is_ok() {
        hdrs = parse_head_block(hb.unwrap().utf8());
    }
    let data = null;
    let text = "";
    let bb = read_bytes(body_file);
    if bb.is_ok() {
        data = bb.unwrap();
        text = data.utf8();
    }
    cleanup_curl(hdr_file, body_file);
    if status == 0 {
        return err("curl could not reach " + target + note);
    }
    return normalize_response(m, target, map(
        "status", status,
        "headers", hdrs,
        "body", text,
        "body_bytes", data
    ), dur, "curl");
}
