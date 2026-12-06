// dl_ffmpeg.mt — ffmpeg-as-downloader for grabit.
//
// ffmpeg streams network responses straight to disk with no memory cap,
// which makes this THE path for large/exotic direct URLs (netstack buffers
// whole bodies in RAM). Also owns the shared "grabit opts -> ffmpeg input
// arguments" translation used by the HLS and DASH downloaders, and the
// stderr-tail / duration helpers.

import "ffmpeg/lib" as ff;

fn crlf() -> string {
    return chr(13) + chr(10);
}

fn is_space(ch: string) -> bool {
    return ch == " " or ch == "\t" or ch == "\r" or ch == "\n";
}

/// Build ffmpeg input-option arguments from grabit opts:
///   user_agent -> -user_agent, referer -> -referer, plus a -headers block
///   carrying extra headers and cookies (CRLF-terminated lines, as the
///   http protocol requires). Returns an argv prefix (possibly empty).
public fn input_args(opts) {
    let out = list();
    if opts == null {
        return out;
    }
    if opts.has("user_agent") {
        let ua = string(opts["user_agent"]).trim();
        if len(ua) > 0 {
            out.push("-user_agent");
            out.push(ua);
        }
    }
    if opts.has("referer") {
        let ref = string(opts["referer"]).trim();
        if len(ref) > 0 {
            out.push("-referer");
            out.push(ref);
        }
    }
    let block = "";
    if opts.has("headers") and opts["headers"] != null {
        for (k, v) in opts["headers"] {
            block = block + string(k) + ": " + string(v) + crlf();
        }
    }
    if opts.has("cookies") and opts["cookies"] != null {
        let ck = "";
        for (name, value) in opts["cookies"] {
            if len(ck) > 0 {
                ck = ck + "; ";
            }
            ck = ck + string(name) + "=" + string(value);
        }
        if len(ck) > 0 {
            block = block + "Cookie: " + ck + crlf();
        }
    }
    if len(block) > 0 {
        out.push("-headers");
        out.push(block);
    }
    return out;
}

/// Last ~400 chars of an ffmpeg stderr dump, for error messages.
public fn tail_err(stderr: string) -> string {
    let s = string(stderr).trim();
    if len(s) <= 400 {
        return s;
    }
    return "…" + s.slice(len(s) - 400);
}

/// Duration of a local media file via ffprobe (0.0 when unavailable).
public fn probe_duration(path: string) -> float {
    let info = ff.media_info(path);
    if info.is_err() {
        return 0.0;
    }
    let d = float(info.unwrap()["duration"]);
    if d < 0.0 {
        return 0.0;
    }
    return d;
}

/// Download a URL to disk by streaming through ffmpeg (-c copy):
/// the LARGE-file / exotic-stream path with no in-memory buffering.
/// Payload: path, size, duration.
public fn download_direct(url: string, out_path: string, opts: map) {
    let argv = input_args(opts);
    argv.push("-i");
    argv.push(url);
    argv.push("-c");
    argv.push("copy");
    // opts["max_duration"] (seconds) caps the recording length (tests,
    // previewing): ffmpeg's own -t on the output side.
    if opts != null and opts.has("max_duration") and opts["max_duration"] != null {
        let max_dur = 0;
        try {
            max_dur = int(opts["max_duration"]);
        } catch (_e) {
            max_dur = 0;
        }
        if max_dur > 0 {
            argv.push("-t");
            argv.push(string(max_dur));
        }
    }
    argv.push(out_path);
    let run = ff.run(argv, map("loglevel", "error"));
    if run.is_err() {
        return err("ffmpeg failed to start: " + string(run.unwrap_err()));
    }
    let r = run.unwrap();
    if not bool(r["ok"]) {
        return err("ffmpeg download failed for " + url + ": " + tail_err(string(r["stderr"])));
    }
    let fs = file_size(out_path);
    if fs.is_err() {
        return err("ffmpeg reported success but " + out_path + " is missing");
    }
    let size = int(fs.unwrap());
    if size == 0 {
        return err("ffmpeg produced an empty file for " + url + ": " + tail_err(string(r["stderr"])));
    }
    return ok(map(
        "path", out_path,
        "size", size,
        "duration", probe_duration(out_path)
    ));
}
