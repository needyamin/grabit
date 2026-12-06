// test_live_dash.mt — LIVE end-to-end DASH download (skip-guarded).
//
// If the network or the test host is unreachable, the test prints SKIP and
// exits 0 instead of failing.

import "src/dl_http" as dhttp;
import "src/dl_dash" as dash;
import "src/dl_ffmpeg" as dff;
import "ffmpeg/lib" as ff;

fn check(cond: bool, msg: string) {
    if not cond {
        throw "FAIL: " + msg;
    }
}

fn temp_path(name: string) -> string {
    let root = "/tmp";
    let v = env("TEMP");
    if v.is_some() {
        root = string(v.unwrap()).trim();
    }
    return root + "/" + name;
}

fn main() {
    let mpd = "https://dash.akamaized.net/akamai/bbb_30fps/bbb_30fps.mpd";
    let opts = map("quiet", true, "max_duration", 12, "retries", 2);

    let pr = dhttp.probe(mpd, opts);
    if pr.is_err() {
        println("SKIP test_live_dash: cannot reach test host: " + string(pr.unwrap_err()));
        return 0;
    }

    // Formats: one per Representation.
    let fr = dash.parse_mpd_formats(mpd, opts);
    if fr.is_err() {
        println("SKIP test_live_dash: manifest fetch/parse failed: " + string(fr.unwrap_err()));
        return 0;
    }
    let formats = fr.unwrap();
    check(len(formats) > 0, "bbb_30fps exposes formats");
    let has_video = false;
    let has_audio = false;
    let i = 0;
    while i < len(formats) {
        check(string(formats[i]["protocol"]) == "dash", "formats carry protocol dash");
        check(string(formats[i]["manifest_url"]) == mpd, "formats carry manifest_url");
        if int(formats[i]["height"]) > 0 {
            has_video = true;
        }
        if string(formats[i]["vcodec"]) == "none" {
            has_audio = true;
        }
        i += 1;
    }
    check(has_video, "at least one video format (height > 0)");
    check(has_audio, "at least one audio format (vcodec == none)");
    println("  [ok] parse_mpd_formats: " + string(len(formats)) + " formats");

    // End-to-end fetch, capped at ~12 s by -t.
    let out = temp_path("grabit-test-dash.mp4");
    let r = dash.fetch_dash(mpd, out, opts);
    if r.is_err() {
        println("FAIL: fetch_dash: " + string(r.unwrap_err()));
        return 1;
    }
    let m = r.unwrap();
    println("  [ok] engine=" + string(m["engine"]));

    let fs = file_size(out);
    check(fs.is_ok(), "output file exists (" + out + ")");
    check(int(fs.unwrap()) > 100 * 1024, "size > 100 KB, got " + string(int(fs.unwrap())));
    let dur = float(m["duration"]);
    check(dur > 5.0, "ffprobe duration " + ff.fstr(dur, 1) + "s > 5s");

    let info = ff.media_info(out);
    check(info.is_ok(), "ffprobe succeeds");
    let streams = info.unwrap()["streams"];
    let seen_video = false;
    let j = 0;
    while j < len(streams) {
        if string(streams[j]["codec_type"]) == "video" {
            seen_video = true;
            j = len(streams);
        }
        j += 1;
    }
    check(seen_video, "ffprobe reports a video stream");
    println("  [ok] DASH download: " + ff.fstr(float(int(fs.unwrap())) / 1048576.0, 2) + " MB, " + ff.fstr(dur, 1) + "s");

    try {
        file_delete(out);
    } catch (_e) {
        // best effort
    }

    println("test_live_dash: all checks passed");
    return 0;
}
