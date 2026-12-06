// url.mt — URL parsing, building, joining and percent-encoding.
//
// Only absolute http/https URLs are handled; anything else is an err().

const HTTP_DEFAULT_PORT: int = 80;
const HTTPS_DEFAULT_PORT: int = 443;

fn parse_port(text: string) -> int {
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

/// Parse an absolute http(s) URL into components.
/// Payload: raw, scheme, userinfo, host, port (0 = default), path, query,
/// fragment.
public fn parse(raw: string) {
    let s = string(raw).trim();
    if len(s) == 0 {
        return err("URL must not be empty");
    }
    let scheme_end = s.index_of("://");
    if scheme_end < 0 {
        return err("URL has no scheme: " + s);
    }
    let scheme = s.slice(0, scheme_end).lower();
    if scheme != "http" and scheme != "https" {
        return err("Unsupported URL scheme '" + scheme + "' (use http or https)");
    }
    let rest = s.slice(scheme_end + 3);
    if len(rest) == 0 {
        return err("URL has no host: " + s);
    }

    let fragment = "";
    let hpos = rest.index_of("#");
    if hpos >= 0 {
        fragment = rest.slice(hpos + 1);
        rest = rest.slice(0, hpos);
    }
    let query = "";
    let qpos = rest.index_of("?");
    if qpos >= 0 {
        query = rest.slice(qpos + 1);
        rest = rest.slice(0, qpos);
    }
    let path = "/";
    let ppos = rest.index_of("/");
    if ppos >= 0 {
        path = rest.slice(ppos);
        rest = rest.slice(0, ppos);
    }
    let userinfo = "";
    let upos = rest.index_of("@");
    if upos >= 0 {
        userinfo = rest.slice(0, upos);
        rest = rest.slice(upos + 1);
    }

    let host = "";
    let port = 0;
    if rest.starts_with("[") {
        let close = rest.index_of("]");
        if close < 0 {
            return err("Unclosed IPv6 host bracket in URL: " + raw);
        }
        host = rest.slice(0, close + 1).lower();
        let tail = rest.slice(close + 1);
        if tail.starts_with(":") {
            port = parse_port(tail.slice(1));
            if port < 0 {
                return err("Invalid port in URL: " + raw);
            }
        }
    } else {
        let cpos = rest.index_of(":");
        if cpos >= 0 {
            host = rest.slice(0, cpos).lower();
            port = parse_port(rest.slice(cpos + 1));
            if port < 0 {
                return err("Invalid port in URL: " + raw);
            }
        } else {
            host = rest.lower();
        }
    }
    if len(host) == 0 {
        return err("URL has no host: " + raw);
    }
    return ok(map(
        "raw", raw,
        "scheme", scheme,
        "userinfo", userinfo,
        "host", host,
        "port", port,
        "path", path,
        "query", query,
        "fragment", fragment
    ));
}

fn default_port(scheme: string) -> int {
    if scheme == "https" {
        return HTTPS_DEFAULT_PORT;
    }
    return HTTP_DEFAULT_PORT;
}

/// Rebuild a URL string from a parse() payload.
fn compose(m: map) -> string {
    let out = string(m["scheme"]) + "://" + string(m["host"]);
    let port = int(m["port"]);
    if port > 0 and port != default_port(string(m["scheme"])) {
        out = out + ":" + string(port);
    }
    let path = string(m["path"]);
    if len(path) == 0 {
        path = "/";
    }
    out = out + path;
    if len(string(m["query"])) > 0 {
        out = out + "?" + string(m["query"]);
    }
    if len(string(m["fragment"])) > 0 {
        out = out + "#" + string(m["fragment"]);
    }
    return out;
}

/// True when the string parses as an absolute http/https URL.
public fn is_http_url(s: string) -> bool {
    return parse(s).is_ok();
}

/// True when the string parses as an https URL.
public fn is_https_url(s: string) -> bool {
    let p = parse(s);
    if p.is_err() {
        return false;
    }
    return string(p.unwrap()["scheme"]) == "https";
}

/// Percent-encode a single URI component (also escapes "/" and ":").
public fn encode_component(s: string) -> string {
    return url_encode(string(s));
}

/// Percent-decode a URI component.
public fn decode_component(s: string) -> string {
    return url_decode(string(s));
}

/// Percent-encode each path segment while keeping "/" separators.
public fn encode_path(s: string) -> string {
    let raw = string(s);
    if len(raw) == 0 {
        return raw;
    }
    let out = "";
    for seg in raw.split("/") {
        if len(out) > 0 {
            out = out + "/";
        }
        if len(seg) > 0 {
            out = out + url_encode(seg);
        }
    }
    return out;
}

/// Encode a map into an application/x-www-form-urlencoded query string.
public fn encode_query(params: map) -> string {
    let out = "";
    for (k, v) in params {
        if len(out) > 0 {
            out = out + "&";
        }
        out = out + url_encode(string(k)) + "=" + url_encode(string(v));
    }
    return out;
}

/// Alias of encode_query for form bodies.
public fn form_encode(params: map) -> string {
    return encode_query(params);
}

/// Parse "a=1&b=2" into a decoded map. Bare keys map to "".
public fn parse_query(q: string) -> map {
    let out = map();
    let raw = string(q);
    if len(raw) == 0 {
        return out;
    }
    for pair in raw.split("&") {
        let p = string(pair).trim();
        if len(p) == 0 {
            continue;
        }
        let eq = p.index_of("=");
        if eq < 0 {
            out[url_decode(p)] = "";
            continue;
        }
        let k = url_decode(p.slice(0, eq));
        let v = url_decode(p.slice(eq + 1));
        out[k] = v;
    }
    return out;
}

/// Build a URL from a base URL, replacing the path and/or the query.
/// Empty `path` keeps the base path; `params` (map) replaces the query.
public fn build(base: string, path: string = "", params: map = null) {
    let p = parse(base);
    if p.is_err() {
        return p;
    }
    let m = p.unwrap();
    let new_path = string(path).trim();
    if len(new_path) == 0 {
        new_path = string(m["path"]);
    }
    if not new_path.starts_with("/") {
        new_path = "/" + new_path;
    }
    m["path"] = new_path;
    if params != null {
        m["query"] = encode_query(params);
    }
    return ok(compose(m));
}

/// Resolve `rel` against `base`. Absolute URLs pass through unchanged.
public fn resolve(base: string, rel: string) {
    let p = parse(base);
    if p.is_err() {
        return p;
    }
    let r = string(rel).trim();
    if len(r) == 0 {
        return err("Relative URL must not be empty");
    }
    if is_http_url(r) {
        return ok(r);
    }
    let m = p.unwrap();
    if r.starts_with("//") {
        return ok(string(m["scheme"]) + ":" + r);
    }
    if r.starts_with("/") {
        m["path"] = r;
        m["query"] = "";
        return ok(compose(m));
    }
    if r.starts_with("?") {
        m["query"] = r.slice(1);
        return ok(compose(m));
    }
    if r.starts_with("#") {
        m["fragment"] = r.slice(1);
        return ok(compose(m));
    }
    let path = string(m["path"]);
    let cut = -1;
    let i = 0;
    while i < len(path) {
        if path.slice(i, i + 1) == "/" {
            cut = i;
        }
        i += 1;
    }
    if cut < 0 {
        m["path"] = "/" + r;
    } else {
        m["path"] = path.slice(0, cut + 1) + r;
    }
    m["query"] = "";
    return ok(compose(m));
}

/// Normalize a URL: lowercase scheme/host, drop default ports, ensure "/".
public fn normalize(u: string) {
    let p = parse(u);
    if p.is_err() {
        return p;
    }
    let m = p.unwrap();
    let port = int(m["port"]);
    if port == default_port(string(m["scheme"])) {
        m["port"] = 0;
    }
    if len(string(m["path"])) == 0 {
        m["path"] = "/";
    }
    return ok(compose(m));
}

/// Scheme of a URL ("http" / "https"), "" when it does not parse.
public fn scheme_of(u: string) -> string {
    let p = parse(u);
    if p.is_err() {
        return "";
    }
    return string(p.unwrap()["scheme"]);
}

/// Host of a URL (lowercased, IPv6 keeps brackets), "" when it does not parse.
public fn host_of(u: string) -> string {
    let p = parse(u);
    if p.is_err() {
        return "";
    }
    return string(p.unwrap()["host"]);
}

/// Port of a URL; 0 when implicit/default, -1 when it does not parse.
public fn port_of(u: string) -> int {
    let p = parse(u);
    if p.is_err() {
        return -1;
    }
    return int(p.unwrap()["port"]);
}

/// Effective port of a URL (explicit or scheme default); -1 on parse failure.
public fn effective_port(u: string) -> int {
    let p = parse(u);
    if p.is_err() {
        return -1;
    }
    let m = p.unwrap();
    let port = int(m["port"]);
    if port > 0 {
        return port;
    }
    return default_port(string(m["scheme"]));
}

/// Path of a URL ("/" when absent), "" when it does not parse.
public fn path_of(u: string) -> string {
    let p = parse(u);
    if p.is_err() {
        return "";
    }
    return string(p.unwrap()["path"]);
}

/// Origin of a URL: scheme://host[:port].
public fn origin(u: string) -> string {
    let p = parse(u);
    if p.is_err() {
        return "";
    }
    let m = p.unwrap();
    let out = string(m["scheme"]) + "://" + string(m["host"]);
    let port = int(m["port"]);
    if port > 0 {
        out = out + ":" + string(port);
    }
    return out;
}

/// Value of a query parameter (percent-decoded), "" when missing.
public fn get_param(u: string, key: string) -> string {
    let p = parse(u);
    if p.is_err() {
        return "";
    }
    let params = parse_query(string(p.unwrap()["query"]));
    let k = string(key);
    if params.has(k) {
        return string(params[k]);
    }
    return "";
}

/// Set (or replace) one query parameter on a URL.
public fn set_param(u: string, key: string, value: string) {
    let p = parse(u);
    if p.is_err() {
        return p;
    }
    let m = p.unwrap();
    let params = parse_query(string(m["query"]));
    params[string(key)] = string(value);
    m["query"] = encode_query(params);
    return ok(compose(m));
}

/// Remove a query parameter from a URL.
public fn remove_param(u: string, key: string) {
    let p = parse(u);
    if p.is_err() {
        return p;
    }
    let m = p.unwrap();
    let params = parse_query(string(m["query"]));
    let k = string(key);
    if not params.has(k) {
        return ok(string(m["raw"]));
    }
    let rebuilt = map();
    for (pk, pv) in params {
        if pk != k {
            rebuilt[pk] = pv;
        }
    }
    m["query"] = encode_query(rebuilt);
    return ok(compose(m));
}
