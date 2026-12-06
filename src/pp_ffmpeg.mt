// pp_ffmpeg.mt — ffmpeg post-processors for grabit: mux, remux,
// extract-audio, duration probe.
//
// All process execution goes through the vendored `ffmpeg` package
// (fluent builder + managed run), so binary resolution, overwrite policy
// and log capture stay consistent with the rest of the ecosystem.
//
// Every public function returns ok(...)/err(...) with an actionable
// message (house style) and verifies the output file actually exists
// with a non-trivial size before reporting success.

import "ffmpeg/lib" as ff;

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

/// Smallest output size (bytes) still considered a successful product.
const MIN_OUTPUT_BYTES: int = 1024;

fn trim_err(res, stage: string) {
    if res.is_err() {
        return err(stage + ": " + string(res.unwrap_err()));
    }
    return res;
}

/// Verify a produced output file: exists and above the size floor.
fn output_ok(path: string, stage: string, min_bytes: int) {
    if not file_exists(path) {
        return err(stage + " produced no output file: " + path);
    }
    let sz = file_size(path);
    if sz.is_err() {
        return err(stage + " output unreadable: " + string(sz.unwrap_err()));
    }
    if int(sz.unwrap()) < min_bytes {
        return err(stage + " output is truncated (" + string(int(sz.unwrap())) + " bytes): " + path);
    }
    return ok(true);
}

/// Extension of a path, lowercased ("" when none).
fn ext_of(p: string) -> string {
    return path_ext(p).lower();
}

/// Codec name for an audio target format.
fn audio_codec_for(fmt: string) -> string {
    let f = fmt.lower().trim();
    if f == "mp3" {
        return "libmp3lame";
    }
    if f == "m4a" or f == "aac" or f == "m4b" {
        return "aac";
    }
    if f == "flac" {
        return "flac";
    }
    if f == "ogg" or f == "oga" {
        return "libvorbis";
    }
    if f == "opus" {
        return "libopus";
    }
    if f == "wav" {
        return "pcm_s16le";
    }
    return "";
}

// ---------------------------------------------------------------------------
// public API
// ---------------------------------------------------------------------------

/// Mux a video file with a separate audio file into `out_path`.
///
/// Uses `-c copy` with explicit stream maps (0:v:0 + 1:a:0); adds
/// `-movflags +faststart` for mp4 outputs and the AAC ADTS→ASC filter
/// when merging an MPEG-TS video into mp4. opts keys (all optional):
///   extra        list of raw ffmpeg tokens appended before the output
///
/// Returns ok(out_path) after verifying the file exists and is non-trivial.
public fn mux(video: string, audio: string, out_path: string, opts: map) {
    if not file_exists(video) {
        return err("mux: video input not found: " + video);
    }
    if not file_exists(audio) {
        return err("mux: audio input not found: " + audio);
    }
    let c = ff.cmd();
    c.input(video);
    c.input(audio);
    c.map("0:v:0");
    c.map("1:a:0");
    c.copy();
    let out_ext = ext_of(out_path);
    let video_ext = ext_of(video);
    if out_ext == "mp4" {
        c.movflags("+faststart");
        if video_ext == "ts" {
            c.raw_argv(list("-bsf:a", "aac_adtstoasc"));
        }
    }
    if opts.has("extra") and opts["extra"] != null {
        c.raw_argv(opts["extra"]);
    }
    c.output(out_path);
    let res = c.run();
    let checked = trim_err(res, "mux");
    if checked.is_err() {
        return checked;
    }
    let cap = checked.unwrap();
    if not bool(cap["ok"]) {
        return err("mux: ffmpeg failed (code " + string(int(cap["code"])) + "): " + string(cap["stderr"]).trim());
    }
    let v = output_ok(out_path, "mux", MIN_OUTPUT_BYTES);
    if v.is_err() {
        return v;
    }
    return ok(out_path);
}

/// Extract the audio track of `in_path` into `out_path`.
///
/// `fmt` selects the target audio format ("mp3", "m4a", "flac", "ogg",
/// "opus", "wav"); the codec is mapped accordingly (mp3→libmp3lame,
/// m4a→aac, flac→flac, ...). Delegates to the ffmpeg package's
/// extract_audio (which enforces -vn and an audio extension).
///
/// Returns ok(out_path) after verifying the file exists and is non-trivial.
public fn extract_audio(in_path: string, out_path: string, fmt: string) {
    if not file_exists(in_path) {
        return err("extract_audio: input not found: " + in_path);
    }
    let codec = audio_codec_for(fmt);
    if codec == "" {
        return err("extract_audio: unsupported audio format '" + fmt + "' (supported: mp3, m4a, aac, flac, ogg, opus, wav)");
    }
    let opts = map("audio_codec", codec);
    if fmt.lower().trim() == "mp3" {
        opts.set("audio_bitrate", "192k");
    }
    let res = ff.extract_audio(in_path, out_path, opts);
    let checked = trim_err(res, "extract_audio");
    if checked.is_err() {
        return checked;
    }
    let cap = checked.unwrap();
    if not bool(cap["ok"]) {
        return err("extract_audio: ffmpeg failed (code " + string(int(cap["code"])) + "): " + string(cap["stderr"]).trim());
    }
    let v = output_ok(out_path, "extract_audio", MIN_OUTPUT_BYTES);
    if v.is_err() {
        return v;
    }
    return ok(out_path);
}

/// Remux `in_path` into the container implied by `out_path` without
/// re-encoding (`-c copy`). Example: ts → mp4 (adds -bsf:a
/// aac_adtstoasc) or mp4 → mkv. opts keys (all optional):
///   extra        list of raw ffmpeg tokens appended before the output
///
/// Returns ok(out_path) after verifying the file exists and is non-trivial.
public fn remux(in_path: string, out_path: string, opts: map) {
    if not file_exists(in_path) {
        return err("remux: input not found: " + in_path);
    }
    let c = ff.cmd();
    c.input(in_path);
    c.copy();
    let in_ext = ext_of(in_path);
    let out_ext = ext_of(out_path);
    if out_ext == "mp4" {
        c.movflags("+faststart");
        if in_ext == "ts" {
            c.raw_argv(list("-bsf:a", "aac_adtstoasc"));
        }
    }
    if opts.has("extra") and opts["extra"] != null {
        c.raw_argv(opts["extra"]);
    }
    c.output(out_path);
    let res = c.run();
    let checked = trim_err(res, "remux");
    if checked.is_err() {
        return checked;
    }
    let cap = checked.unwrap();
    if not bool(cap["ok"]) {
        return err("remux: ffmpeg failed (code " + string(int(cap["code"])) + "): " + string(cap["stderr"]).trim());
    }
    let v = output_ok(out_path, "remux", 1);
    if v.is_err() {
        return v;
    }
    return ok(out_path);
}

/// Duration of a media file in seconds (ffprobe-backed).
/// Errors when the duration is unknown (-1 from ffprobe).
public fn probe_duration(path: string) {
    if not file_exists(path) {
        return err("probe_duration: file not found: " + path);
    }
    let res = ff.duration(path);
    if res.is_err() {
        return err("probe_duration: " + string(res.unwrap_err()));
    }
    let dur = float(res.unwrap());
    if dur < 0.0 {
        return err("probe_duration: duration unknown for: " + path);
    }
    return ok(dur);
}
