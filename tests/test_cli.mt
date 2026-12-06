// test_cli.mt — flag-parsing unit tests for the grabit CLI (no network).
import "src/cli" as cli;

fn check(cond: bool, msg: string) {
    if not cond {
        throw "FAIL: " + msg;
    }
}

fn main() {
    // -f bv+ba parses into the format expression
    let r = cli.parse_args(["-f", "bv+ba", "https://example.com/video.mp4"]);
    check(r.is_ok(), "parse -f bv+ba ok");
    let o = r.unwrap();
    check(string(o["format"]) == "bv+ba", "format expression captured");
    check(string(o["url"]) == "https://example.com/video.mp4", "url captured");
    check(not bool(o["list_formats"]), "list_formats default false");
    check(not bool(o["quiet"]), "quiet default false");
    check(int(o["max_buffer_mb"]) == 0, "max_buffer_mb unset");

    // repeated --header accumulates into the headers map
    let r2 = cli.parse_args([
        "--header", "User-Agent: grabit-test",
        "--header", "Cookie: a=1",
        "https://example.com/v.m3u8"
    ]);
    check(r2.is_ok(), "parse --header ok");
    let o2 = r2.unwrap();
    let h = o2["headers"];
    check(len(h) == 2, "two headers accumulated");
    check(string(h["User-Agent"]) == "grabit-test", "first header value");
    check(string(h["Cookie"]) == "a=1", "second header value");

    // missing URL -> err
    let r3 = cli.parse_args(["-f", "b"]);
    check(r3.is_err(), "missing URL errs");
    check(string(r3.unwrap_err()).contains("no URL"), "missing URL message actionable");

    // -F flag detected
    let r4 = cli.parse_args(["-F", "https://example.com/v.mp4"]);
    check(r4.is_ok(), "parse -F ok");
    check(bool(r4.unwrap()["list_formats"]), "-F detected");
    let r4b = cli.parse_args(["--list-formats", "https://example.com/v.mp4"]);
    check(r4b.is_ok() and bool(r4b.unwrap()["list_formats"]), "--list-formats detected");

    // unknown flag errs
    let r5 = cli.parse_args(["--nope", "https://example.com/v.mp4"]);
    check(r5.is_err(), "unknown flag errs");
    check(string(r5.unwrap_err()).contains("--nope"), "unknown flag named in error");

    // two positional URLs err
    let r6 = cli.parse_args(["https://a.example/v.mp4", "https://b.example/v.mp4"]);
    check(r6.is_err(), "two URLs err");
    check(string(r6.unwrap_err()).contains("one URL per invocation"), "multi-URL message");

    // -x + --audio-format + --merge-output-format + -o
    let r7 = cli.parse_args([
        "-x", "--audio-format", "flac",
        "--merge-output-format", "mkv",
        "-o", "%(title)s.%(ext)s",
        "https://example.com/v.mp4"
    ]);
    check(r7.is_ok(), "parse combined flags ok");
    let o7 = r7.unwrap();
    check(bool(o7["audio_only"]), "-x detected");
    check(string(o7["audio_format"]) == "flac", "audio format captured");
    check(string(o7["merge_format"]) == "mkv", "merge format captured");
    check(string(o7["output"]) == "%(title)s.%(ext)s", "output template captured");

    // network passthrough flags
    let r8 = cli.parse_args([
        "--cookies", "c.txt", "--referer", "https://ref.example",
        "--proxy", "http://127.0.0.1:8080",
        "-N", "6", "--max-buffer-mb", "64", "-q",
        "https://example.com/v.mp4"
    ]);
    check(r8.is_ok(), "parse network flags ok");
    let o8 = r8.unwrap();
    check(string(o8["cookies"]) == "c.txt", "cookies captured");
    check(string(o8["referer"]) == "https://ref.example", "referer captured");
    check(string(o8["proxy"]) == "http://127.0.0.1:8080", "proxy captured");
    check(int(o8["concurrency"]) == 6, "concurrency captured");
    check(int(o8["max_buffer_mb"]) == 64, "max-buffer-mb captured");
    check(bool(o8["quiet"]), "quiet captured");

    // bad integer and missing flag values err
    let r9 = cli.parse_args(["-N", "abc", "https://example.com/v.mp4"]);
    check(r9.is_err(), "bad -N integer errs");
    let r10 = cli.parse_args(["-f"]);
    check(r10.is_err(), "-f without value errs");
    let r11 = cli.parse_args(["--header", "nocolon"]);
    check(r11.is_err(), "malformed header errs");

    // help and version do not require a URL
    let r12 = cli.parse_args(["-h"]);
    check(r12.is_ok() and bool(r12.unwrap()["help"]), "-h without URL ok");
    let r13 = cli.parse_args(["--version"]);
    check(r13.is_ok() and bool(r13.unwrap()["version"]), "--version without URL ok");

    println("test_cli: ok");
}
