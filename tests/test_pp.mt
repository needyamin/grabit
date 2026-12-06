// test_pp.mt — post-processor tests against real ffmpeg.
//
// Skip-guarded on the ffmpeg toolset only — media is generated locally
// with lavfi (testsrc video + sine audio), so no network is needed.
// The 1MB network asset used by test_manager is video-only, which is
// why audio tests here synthesize their own input.
import "src/pp_ffmpeg" as pp;
import "ffmpeg/lib" as ff;

fn check(cond: bool, msg: string) {
    if not cond {
        throw "FAIL: " + msg;
    }
}

fn temp_file(tag: string, ext: string) -> string {
    let t = env("TEMP");
    let dir = "/tmp";
    if t.is_some() {
        let p = string(t.unwrap()).trim();
        if len(p) > 0 {
            dir = p;
        }
    }
    return dir + "/grabit-test-pp-" + tag + "." + ext;
}

/// Generate a video+audio mp4 locally: 3s of testsrc + 440Hz sine.
fn gen_av(out_path: string) {
    let c = ff.cmd();
    c.set_opt("f", "lavfi");
    c.input("testsrc=duration=3:size=320x240:rate=10");
    c.set_opt("f", "lavfi");
    c.input("sine=frequency=440:duration=3");
    c.video_codec("libx264");
    c.audio_codec("aac");
    c.shortest();
    c.output(out_path);
    let res = c.run();
    if res.is_err() {
        throw "FAIL: lavfi av generation errored: " + string(res.unwrap_err());
    }
    if not bool(res.unwrap()["ok"]) {
        throw "FAIL: lavfi av generation failed: " + string(res.unwrap()["stderr"]).trim();
    }
}

/// Generate a video-only mp4 (for the mux path).
fn gen_video(out_path: string) {
    let c = ff.cmd();
    c.set_opt("f", "lavfi");
    c.input("testsrc=duration=3:size=320x240:rate=10");
    c.video_codec("libx264");
    c.output(out_path);
    let res = c.run();
    if res.is_err() {
        throw "FAIL: lavfi video generation errored: " + string(res.unwrap_err());
    }
    if not bool(res.unwrap()["ok"]) {
        throw "FAIL: lavfi video generation failed: " + string(res.unwrap()["stderr"]).trim();
    }
}

fn main() {
    // skip guard: ffmpeg toolset
    let avail = ff.check_available();
    if avail.is_err() {
        println("test_pp: SKIP (ffmpeg toolset unavailable)");
        return;
    }

    let av = temp_file("av", "mp4");
    let vid = temp_file("vid", "mp4");
    let aud = temp_file("aud", "m4a");
    let mkv = temp_file("out", "mkv");
    let mp3 = temp_file("out", "mp3");
    let muxed = temp_file("mux", "mp4");

    gen_av(av);
    gen_video(vid);

    // generate a standalone audio file (sine) for the mux path
    let ca = ff.cmd();
    ca.set_opt("f", "lavfi");
    ca.input("sine=frequency=440:duration=3");
    ca.audio_codec("aac");
    ca.output(aud);
    let ra = ca.run();
    if ra.is_err() or not bool(ra.unwrap()["ok"]) {
        throw "FAIL: lavfi audio generation failed";
    }

    // probe_duration sees a real duration
    let dur = pp.probe_duration(av);
    if dur.is_err() {
        throw "FAIL: probe_duration errored: " + string(dur.unwrap_err());
    }
    check(float(dur.unwrap()) > 2.5, "probe_duration > 2.5s (got " + string(dur.unwrap()) + ")");

    // remux mp4 -> mkv (container change, stream copy)
    let rm = pp.remux(av, mkv, map());
    if rm.is_err() {
        throw "FAIL: remux errored: " + string(rm.unwrap_err());
    }
    check(file_exists(mkv), "remux output exists");
    check(int(file_size(mkv).unwrap()) > 0, "remux output non-empty");

    // extract_audio mp4 -> mp3 (source has a real audio track)
    let rx = pp.extract_audio(av, mp3, "mp3");
    if rx.is_err() {
        throw "FAIL: extract_audio errored: " + string(rx.unwrap_err());
    }
    check(file_exists(mp3), "extract_audio output exists");
    check(int(file_size(mp3).unwrap()) > 1024, "extract_audio output non-trivial");
    let adur = pp.probe_duration(mp3);
    if adur.is_err() {
        throw "FAIL: probe_duration(mp3) errored: " + string(adur.unwrap_err());
    }
    check(float(adur.unwrap()) > 2.5, "mp3 duration > 2.5s");

    // mux separate video + audio into mp4 (faststart path)
    let rmx = pp.mux(vid, aud, muxed, map());
    if rmx.is_err() {
        throw "FAIL: mux errored: " + string(rmx.unwrap_err());
    }
    check(file_exists(muxed), "mux output exists");
    let mdur = pp.probe_duration(muxed);
    if mdur.is_err() {
        throw "FAIL: probe_duration(muxed) errored: " + string(mdur.unwrap_err());
    }
    check(float(mdur.unwrap()) > 2.5, "muxed duration > 2.5s");

    // error paths
    let bad = pp.extract_audio(av, temp_file("bad", "xyz"), "xyz");
    check(bad.is_err(), "unsupported audio format errs");
    let miss = pp.probe_duration(av + ".missing");
    check(miss.is_err(), "probe_duration on missing file errs");
    let nofile = pp.remux(av + ".missing", mkv, map());
    check(nofile.is_err(), "remux on missing input errs");
    let nomux = pp.mux(av + ".missing", aud, muxed, map());
    check(nomux.is_err(), "mux on missing video errs");

    file_delete(av);
    file_delete(vid);
    file_delete(aud);
    file_delete(mkv);
    file_delete(mp3);
    file_delete(muxed);

    println("test_pp: ok (lavfi-generated media, remux + extract + mux verified)");
}
