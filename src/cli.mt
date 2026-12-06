// cli.mt — `grabit`, the yt-dlp-style downloader command line.
//
// Runs via `spid3r run src/cli.mt <args>` (and as the [bin] grabit
// entry once packed). The heavy lifting lives in manager.mt; this file
// owns flag parsing, the -F format table, and yt-dlp-flavored output.

import "manager" as mgr;
import "registry" as reg;
import "format_sel" as fsel;
import "ffmpeg_locator" as ff_loc;

public const VERSION: string = "0.1.0";

fn print_usage() {
    println("grabit v" + VERSION + " — yt-dlp-style media download engine for Spid3r");
    println("");
    println("USAGE:");
    println("  grabit [flags] <url>");
    println("");
    println("DOWNLOAD OPTIONS:");
    println("  -f FMT                     Format selection (b, bv, ba, bv+ba, worst, / fallbacks)");
    println("  -o TMPL                    Output filename template, e.g. \"%(title)s [%(id)s].%(ext)s\"");
    println("  --merge-output-format FMT  Container for merged/fetched output (mp4, mkv, ...)");
    println("  -x                         Extract audio after downloading");
    println("  --audio-format FMT         Audio target for -x (mp3, m4a, flac, ogg, opus, wav; default mp3)");
    println("");
    println("NETWORK OPTIONS:");
    println("  --cookies FILE             Netscape cookies file");
    println("  --referer R                Referrer URL");
    println("  --header \"K: V\"            Extra HTTP header (repeatable)");
    println("  --proxy P                  Proxy URL");
    println("  -N, --concurrency N        Parallel segment downloads (HLS)");
    println("");
    println("ENGINE OPTIONS:");
    println("  --max-buffer-mb M          Max in-memory download size (default 512; larger streams via ffmpeg)");
    println("  -q, --quiet                Suppress progress output");
    println("");
    println("INFORMATION:");
    println("  -F, --list-formats         List available formats without downloading");
    println("  -h, --help                 Show this help");
    println("  --version                  Show version");
    println("");
    println("v0.1.0 supports direct URLs, HLS (m3u8) and DASH (mpd). One URL per invocation.");
}

/// Parse `grabit` command line arguments (PUBLIC — tests use this).
///
/// Returns ok(map) with keys:
///   url, format, output, list_formats, audio_only, audio_format,
///   merge_format, cookies, referer, headers (map), proxy,
///   concurrency, max_buffer_mb, quiet, version, help
/// or err("...") for unknown flags, missing flag values, bad integers,
/// malformed --header values and missing/extra URLs.
public fn parse_args(raw: list) {
    let url = "";
    let format = "";
    let output = "";
    let list_formats = false;
    let audio_only = false;
    let audio_format = "";
    let merge_format = "";
    let cookies = "";
    let referer = "";
    let headers = map();
    let proxy = "";
    let concurrency = 0;
    let max_buffer_mb = 0;
    let quiet = false;
    let version = false;
    let help = false;

    let i = 0;
    while i < len(raw) {
        let a = string(raw[i]);
        let has_next = i + 1 < len(raw);

        if a == "-f" {
            if not has_next {
                return err("flag -f requires a format expression");
            }
            format = string(raw[i + 1]);
            i += 2;
        } else if a == "-F" or a == "--list-formats" {
            list_formats = true;
            i += 1;
        } else if a == "-o" {
            if not has_next {
                return err("flag -o requires an output template");
            }
            output = string(raw[i + 1]);
            i += 2;
        } else if a == "-x" {
            audio_only = true;
            i += 1;
        } else if a == "--audio-format" {
            if not has_next {
                return err("flag --audio-format requires a value (mp3, m4a, flac, ogg, opus, wav)");
            }
            audio_format = string(raw[i + 1]);
            i += 2;
        } else if a == "--merge-output-format" {
            if not has_next {
                return err("flag --merge-output-format requires a container (mp4, mkv, ...)");
            }
            merge_format = string(raw[i + 1]);
            i += 2;
        } else if a == "--cookies" {
            if not has_next {
                return err("flag --cookies requires a file path");
            }
            cookies = string(raw[i + 1]);
            i += 2;
        } else if a == "--referer" {
            if not has_next {
                return err("flag --referer requires a URL");
            }
            referer = string(raw[i + 1]);
            i += 2;
        } else if a == "--header" {
            if not has_next {
                return err("flag --header requires a \"Name: value\" pair");
            }
            let hv = string(raw[i + 1]);
            let colon = hv.index_of(":");
            if colon < 1 {
                return err("malformed --header value '" + hv + "' (expected \"Name: value\")");
            }
            headers.set(hv.slice(0, colon).trim(), hv.slice(colon + 1, hv.len()).trim());
            i += 2;
        } else if a == "--proxy" {
            if not has_next {
                return err("flag --proxy requires a proxy URL");
            }
            proxy = string(raw[i + 1]);
            i += 2;
        } else if a == "-N" or a == "--concurrency" {
            if not has_next {
                return err("flag " + a + " requires a number");
            }
            try {
                concurrency = int(string(raw[i + 1]));
            } catch (_e) {
                return err("flag " + a + " expects an integer, got '" + string(raw[i + 1]) + "'");
            }
            if concurrency < 1 {
                return err("flag " + a + " must be >= 1");
            }
            i += 2;
        } else if a == "--max-buffer-mb" {
            if not has_next {
                return err("flag --max-buffer-mb requires a number");
            }
            try {
                max_buffer_mb = int(string(raw[i + 1]));
            } catch (_e) {
                return err("flag --max-buffer-mb expects an integer, got '" + string(raw[i + 1]) + "'");
            }
            if max_buffer_mb < 1 {
                return err("flag --max-buffer-mb must be >= 1");
            }
            i += 2;
        } else if a == "-q" or a == "--quiet" {
            quiet = true;
            i += 1;
        } else if a == "--version" {
            version = true;
            i += 1;
        } else if a == "-h" or a == "--help" {
            help = true;
            i += 1;
        } else if a.slice(0, 1) == "-" and a != "-" {
            return err("unknown flag: " + a);
        } else {
            if len(url) > 0 {
                return err("one URL per invocation (playlists arrive later); got both '" + url + "' and '" + a + "'");
            }
            url = a;
            i += 1;
        }
    }

    if len(url) == 0 and not help and not version {
        return err("no URL given (run `grabit -h` for usage)");
    }
    return ok(map(
        "url", url,
        "format", format,
        "output", output,
        "list_formats", list_formats,
        "audio_only", audio_only,
        "audio_format", audio_format,
        "merge_format", merge_format,
        "cookies", cookies,
        "referer", referer,
        "headers", headers,
        "proxy", proxy,
        "concurrency", concurrency,
        "max_buffer_mb", max_buffer_mb,
        "quiet", quiet,
        "version", version,
        "help", help
    ));
}

/// Build the DownloadManager opts map from parsed CLI flags.
fn build_manager_opts(opts: map) -> map {
    let dopts = map("format", string(opts["format"]));
    if len(string(opts["output"])) > 0 {
        dopts.set("output", string(opts["output"]));
    }
    if bool(opts["audio_only"]) {
        dopts.set("audio_only", true);
    }
    if len(string(opts["audio_format"])) > 0 {
        dopts.set("audio_format", string(opts["audio_format"]));
    }
    if len(string(opts["merge_format"])) > 0 {
        dopts.set("merge_format", string(opts["merge_format"]));
    }
    if len(string(opts["cookies"])) > 0 {
        dopts.set("cookies", string(opts["cookies"]));
    }
    if len(string(opts["referer"])) > 0 {
        dopts.set("referer", string(opts["referer"]));
    }
    let headers = opts["headers"];
    if headers != null and len(headers) > 0 {
        dopts.set("headers", headers);
    }
    if len(string(opts["proxy"])) > 0 {
        dopts.set("proxy", string(opts["proxy"]));
    }
    if int(opts["concurrency"]) > 0 {
        dopts.set("concurrency", int(opts["concurrency"]));
    }
    if int(opts["max_buffer_mb"]) > 0 {
        dopts.set("max_buffer_mb", int(opts["max_buffer_mb"]));
    }
    if bool(opts["quiet"]) {
        dopts.set("quiet", true);
    }
    return dopts;
}

/// The -F path: extract, print the format table, exit 0 (no download).
fn run_list_formats(url: string, dopts: map) -> int {
    let ex = reg.match_and_extract(url, dopts);
    if ex.is_err() {
        println("[error] " + string(ex.unwrap_err()));
        return 1;
    }
    let infos = ex.unwrap();
    if infos == null or len(infos) == 0 {
        println("[error] no media found for: " + url);
        return 1;
    }
    let info = infos[0];
    let extractor = "generic";
    if info.has("extractor") and info["extractor"] != null {
        let e = string(info["extractor"]).trim();
        if len(e) > 0 {
            extractor = e;
        }
    }
    println("[" + extractor + "] " + string(info["title"]) + ":");
    let formats = info["formats"];
    if formats == null {
        println("[error] extractor returned no formats");
        return 1;
    }
    println("[info] " + string(len(formats)) + " formats available");
    println(fsel.list_formats(formats));
    return 0;
}

fn main() {
    let parsed = parse_args(args());
    if parsed.is_err() {
        println("[error] " + string(parsed.unwrap_err()));
        return 1;
    }
    let opts = parsed.unwrap();
    if bool(opts["help"]) {
        print_usage();
        return 0;
    }
    if bool(opts["version"]) {
        println("grabit v" + VERSION);
        return 0;
    }
    let url = string(opts["url"]);
    let quiet = bool(opts["quiet"]);
    // Resolve ffmpeg once per run (bundled build as last resort).
    ff_loc.ensure_ffmpeg();
    // Fail early on a missing cookies file: silently sending no cookies
    // turns into a confusing "no media found" / 403 much later.
    let ck_path = string(opts["cookies"]).trim();
    if len(ck_path) > 0 and not file_exists(ck_path) {
        println("[error] cookies file not found: " + ck_path);
        return 1;
    }
    let dopts = build_manager_opts(opts);

    if bool(opts["list_formats"]) {
        return run_list_formats(url, dopts);
    }

    let res = mgr.download(url, dopts);
    if res.is_err() {
        println("[error] " + string(res.unwrap_err()));
        return 1;
    }
    let r = res.unwrap();
    if not quiet {
        for line in r["log"] {
            println(string(line));
        }
    }
    return 0;
}
