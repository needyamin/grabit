// test_http.mt — header/cookie plumbing checks for dl_http (offline).
//
// Covers the opts -> request-header contract: verbatim headers, referer
// and user-agent fallbacks, jar-map cookies, and Netscape cookies *file*
// parsing (what `grabit --cookies FILE` passes through).

import "src/dl_http" as dhttp;

fn check(cond: bool, msg: string) {
    if not cond {
        throw "FAIL: " + msg;
    }
}

fn temp_path(name: string) -> string {
    let root = "/tmp";
    let v = env("TEMP");
    if v.is_some() {
        let p = string(v.unwrap()).trim();
        if len(p) > 0 {
            root = p;
        }
    }
    return root + "/" + name;
}

fn main() {
    // --- null opts is an empty header map, never a crash ---
    check(len(dhttp.opt_headers(null)) == 0, "null opts -> empty headers");

    // --- verbatim headers survive untouched ---
    let h = dhttp.opt_headers(map("headers", map("X-Test", "1", "Accept", "video/*")));
    check(string(h["X-Test"]) == "1", "extra header kept");
    check(string(h["Accept"]) == "video/*", "accept header kept");

    // --- referer / user_agent fallbacks ---
    let h2 = dhttp.opt_headers(map("referer", "https://ref.example/a", "user_agent", "grabit-test/1"));
    check(string(h2["Referer"]) == "https://ref.example/a", "referer set");
    check(string(h2["User-Agent"]) == "grabit-test/1", "user agent set");

    // an explicit Referer header wins over the referer option
    let h3 = dhttp.opt_headers(map("headers", map("Referer", "https://explicit.example"), "referer", "https://opt.example"));
    check(string(h3["Referer"]) == "https://explicit.example", "explicit Referer wins");

    // --- cookies as a jar map ---
    let h4 = dhttp.opt_headers(map("cookies", map("sid", "abc", "lang", "en")));
    check(string(h4["Cookie"]).contains("sid=abc"), "jar cookie sid");
    check(string(h4["Cookie"]).contains("lang=en"), "jar cookie lang");
    check(string(h4["Cookie"]).contains("; "), "jar cookies joined with '; '");

    // an explicit Cookie header wins over the jar
    let h5 = dhttp.opt_headers(map("headers", map("Cookie", "raw=1"), "cookies", map("sid", "abc")));
    check(string(h5["Cookie"]) == "raw=1", "explicit Cookie wins over jar");

    // --- cookies as a Netscape file path (CLI --cookies) ---
    let ck = temp_path("grabit-test-cookies.txt");
    write_file(ck, "# Netscape HTTP Cookie File\n"
        + "#HttpOnly_.example.com\tTRUE\t/\tFALSE\t0\tsid\tabc123\n"
        + ".example.com\tTRUE\t/\tFALSE\t0\tlang\ten\n"
        + "\n"
        + "# a plain comment line\n");
    let h6 = dhttp.opt_headers(map("cookies", ck));
    check(h6.has("Cookie"), "cookies file produces a Cookie header");
    check(string(h6["Cookie"]).contains("sid=abc123"), "cookies file #HttpOnly_ line parsed");
    check(string(h6["Cookie"]).contains("lang=en"), "cookies file plain line parsed");
    check(not string(h6["Cookie"]).contains("#"), "comment lines skipped");

    // a missing cookies file sends nothing (never a garbage header)
    let h7 = dhttp.opt_headers(map("cookies", temp_path("grabit-does-not-exist.txt")));
    check(not h7.has("Cookie"), "missing cookies file -> no Cookie header");

    // an empty cookies path sends nothing
    let h8 = dhttp.opt_headers(map("cookies", ""));
    check(not h8.has("Cookie"), "empty cookies path -> no Cookie header");

    try {
        file_delete(ck);
    } catch (_e) {
        // best effort
    }

    println("test_http: ok");
}
