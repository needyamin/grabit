// dl_http.mt — direct HTTP access layer for grabit.
//
// Probe (HEAD with ranged-GET fallback) and small downloads (manifests,
// thumbnails, key files) ride on netstack. netstack buffers whole bodies
// in memory, so large binary transfers NEVER go through here — they belong
// to dl_ffmpeg.download_direct, which streams to disk through ffmpeg.
//
// grabit opts keys understood by every downloader in this package:
//   headers     map     extra HTTP headers (verbatim)
//   referer     string  Referer header
//   user_agent  string  User-Agent header
//   cookies     map     name -> value, joined into one Cookie header
//   proxy       string  proxy URL (netstack routes these through curl)
//   retries     int     per-request retries (default 2)
//   timeout_ms  int     per-request timeout in ms (0 = none)
//   quiet       bool    suppress downloader-side progress printing

import "netstack/lib" as ns;

fn has_key_ci(hdrs: map, lower_name: string) -> bool {
    let want = string(lower_name).trim().lower();
    for (k, _v) in hdrs {
        if string(k).lower() == want {
            return true;
        }
    }
    return false;
}

/// index_of(needle, start) replacement — the builtin takes no start offset.
public fn find_from(text: string, needle: string, from: int) -> int {
    if from < 0 or from >= len(text) {
        return -1;
    }
    let k = text.slice(from).index_of(needle);
    if k < 0 {
        return -1;
    }
    return from + k;
}

/// Copy a caller header map (null-safe).
fn copy_headers(src) {
    let out = map();
    if src == null {
        return out;
    }
    for (k, v) in src {
        out[string(k)] = string(v);
    }
    return out;
}

/// Parse a Netscape cookies file (the format browsers export and
/// `yt-dlp --cookies` consumes) into a name -> value map.
///
/// Line shape: domain TAB includeSubdomains TAB path TAB secure TAB
/// expiry TAB name TAB value. Blank lines and "#" comments are skipped;
/// "#HttpOnly_" lines are real cookies. An unreadable file yields an
/// empty jar (no Cookie header is sent).
public fn cookies_from_file(path: string) -> map {
    let out = map();
    let txt = read_file(path);
    if txt.is_err() {
        return out;
    }
    for line in string(txt.unwrap()).split("\n") {
        let l = string(line).trim();
        if len(l) == 0 {
            continue;
        }
        if l.starts_with("#HttpOnly_") {
            l = l.slice(11, l.len());
        } else if l.starts_with("#") {
            continue;
        }
        let f = l.split("\t");
        if len(f) < 7 {
            continue;
        }
        let name = string(f[5]).trim();
        let value = string(f[6]).trim();
        if len(name) > 0 {
            out[name] = value;
        }
    }
    return out;
}

/// Build a request header map from grabit opts (see module docs for keys).
public fn opt_headers(opts) {
    let out = map();
    if opts == null {
        return out;
    }
    if opts.has("headers") and opts["headers"] != null {
        for (k, v) in opts["headers"] {
            out[string(k)] = string(v);
        }
    }
    if opts.has("referer") {
        let r = string(opts["referer"]).trim();
        if len(r) > 0 and not has_key_ci(out, "referer") {
            out["Referer"] = r;
        }
    }
    if opts.has("user_agent") {
        let ua = string(opts["user_agent"]).trim();
        if len(ua) > 0 and not has_key_ci(out, "user-agent") {
            out["User-Agent"] = ua;
        }
    }
    if opts.has("cookies") and opts["cookies"] != null {
        // "cookies" is either a jar map (library use) or a Netscape
        // cookies file path (CLI --cookies); normalize both to a jar.
        let jar = opts["cookies"];
        if type_of(jar) == "string" {
            let p = string(jar).trim();
            jar = map();
            if len(p) > 0 {
                jar = cookies_from_file(p);
            }
        }
        let ck = "";
        for (name, value) in jar {
            if len(ck) > 0 {
                ck = ck + "; ";
            }
            ck = ck + string(name) + "=" + string(value);
        }
        if len(ck) > 0 and not has_key_ci(out, "cookie") {
            out["Cookie"] = ck;
        }
    }
    return out;
}

/// Build netstack request opts from grabit opts.
public fn net_opts(opts) {
    let out = map("retries", 2);
    if opts == null {
        return out;
    }
    if opts.has("proxy") {
        let p = string(opts["proxy"]).trim();
        if len(p) > 0 {
            out["proxy"] = p;
        }
    }
    if opts.has("retries") {
        let n = 0;
        try {
            n = int(opts["retries"]);
        } catch (_e) {
            n = 2;
        }
        if n < 0 {
            n = 0;
        }
        out["retries"] = n;
    }
    if opts.has("timeout_ms") {
        let t = 0;
        try {
            t = int(opts["timeout_ms"]);
        } catch (_e) {
            t = 0;
        }
        out["timeout_ms"] = t;
    }
    return out;
}

fn parse_int_safe(s: string) -> int {
    let t = string(s).trim();
    if len(t) == 0 {
        return 0;
    }
    try {
        return int(t);
    } catch (_e) {
        return 0;
    }
}

fn header_value(resp: map, name: string) -> string {
    return ns.response_header(resp, name);
}

/// Probe a direct media URL without downloading the body.
///
/// Tries HEAD first; when HEAD is rejected (405/501/…) or uninformative,
/// falls back to a ranged GET ("Range: bytes=0-0") and parses the total
/// size out of Content-Range.
///
/// Payload: content_type (string, "" unknown), length (int bytes, 0
/// unknown), final_url (string). Known gap: netstack's response map does
/// not expose the post-redirect target, so final_url is the requested URL.
public fn probe(url: string, opts: map) {
    let hdrs = opt_headers(opts);
    let nopts = net_opts(opts);
    let head = ns.request("HEAD", url, hdrs, null, nopts);
    if head.is_ok() {
        let resp = head.unwrap();
        if ns.ok_status(resp) {
            let ct = header_value(resp, "content-type");
            let clen = parse_int_safe(header_value(resp, "content-length"));
            if len(ct) > 0 or clen > 0 {
                return ok(map(
                    "content_type", ct,
                    "length", clen,
                    "final_url", url
                ));
            }
        }
    }
    // HEAD rejected or useless — ranged GET.
    let gh = copy_headers(hdrs);
    gh["Range"] = "bytes=0-0";
    let g = ns.request("GET", url, gh, null, nopts);
    if g.is_err() {
        return err("probe failed for " + url + ": " + string(g.unwrap_err()));
    }
    let resp = g.unwrap();
    if not ns.ok_status(resp) {
        return err("HTTP " + string(int(resp["status"])) + " while probing " + url);
    }
    let ct = header_value(resp, "content-type");
    let total = 0;
    let crange = header_value(resp, "content-range");
    let slash = find_from(crange, "/", 0);
    if slash >= 0 {
        total = parse_int_safe(crange.slice(slash + 1));
    }
    if total == 0 and int(resp["status"]) == 200 {
        total = parse_int_safe(header_value(resp, "content-length"));
    }
    return ok(map(
        "content_type", ct,
        "length", total,
        "final_url", url
    ));
}

/// Download a small file (manifests, thumbnails, small media) to `path`.
///
/// WARNING: buffers the whole body in memory (netstack constraint) — only
/// use for payloads you accept in RAM. Payload: path, size, content_type.
public fn download_small(url: string, path: string, opts: map) {
    let r = ns.download(url, path, opt_headers(opts), net_opts(opts));
    if r.is_err() {
        return r;
    }
    let d = r.unwrap();
    return ok(map(
        "path", string(d["path"]),
        "size", int(d["size"]),
        "content_type", string(d["content_type"])
    ));
}
