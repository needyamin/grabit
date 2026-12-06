// media_api.mt — the higher-level media API grabit exposes to Spid3r.
//
// Architecture rule (deliberate): this module NEVER reimplements a codec or
// a container. Every operation delegates to the vendored `ffmpeg` package,
// which builds the argv list and spawns the real ffmpeg binary. What this
// layer adds is:
//
//   - one idiomatic entry point per job (probe / mux / encode / remux /
//     extract audio) with the house ok()/err() Result contract
//   - friendly option names mapped onto the backend's argv, so callers do
//     not need to know ffmpeg flag spelling
//   - output verification: a job that "succeeded" but wrote nothing is a
//     failure here
//
// Anything genuinely media-specific (codec tables, filter graphs, presets)
// stays inside the ffmpeg package — that is the boundary the spec asks for.

import "ffmpeg/lib" as ff;
import "pp_ffmpeg" as pp;
import "ffmpeg_locator" as ff_loc;

/// Smallest output size still considered a successful product.
const MIN_OUTPUT_BYTES: int = 1024;

// ---------------------------------------------------------------------------
// helpers
// ---------------------------------------------------------------------------

fn ext_of(p: string) -> string {
    return path_ext(p).lower();
}

fn has_real(opts: map, key: string) -> bool {
    if opts == null or not opts.has(key) {
        return false;
    }
    return opts[key] != null;
}

fn s_opt(opts: map, key: string, fallback: string) -> string {
    if has_real(opts, key) {
        let s = string(opts[key]).trim();
        if len(s) > 0 {
            return s;
        }
    }
    return fallback;
}

fn i_opt(opts: map, key: string, fallback: int) -> int {
    if has_real(opts, key) {
        try {
            return int(opts[key]);
        } catch (_e) {
            return fallback;
        }
    }
    return fallback;
}

/// Map a friendly quality name to a CRF value ("" when unknown).
fn crf_for_quality(q: string) -> int {
    let v = q.lower().trim();
    if v == "lossless" {
        return 0;
    }
    if v == "high" {
        return 18;
    }
    if v == "medium" or v == "balanced" {
        return 23;
    }
    if v == "low" or v == "small" {
        return 28;
    }
    return -1;
}

/// Verify a produced file exists and is non-trivial.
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

// ---------------------------------------------------------------------------
// probing
// ---------------------------------------------------------------------------

/// Full media metadata for a file.
///
/// Returns ok(map) with (when present):
///   duration (float, -1 unknown), size, bit_rate, format_name,
///   has_video, video_codec, width, height, fps, pix_fmt,
///   has_audio, audio_codec, sample_rate, channels, audio_bitrate,
///   streams (raw list), chapters (raw list)
public fn probe(path: string) {
    ff_loc.ensure_ffmpeg();
    let r = ff.media_info(path);
    if r.is_err() {
        return r;
    }
    let m = r.unwrap();
    // ffprobe reports the total bit rate in the format section, not as a
    // top-level key; lift it so callers get one predictable shape.
    if not m.has("bit_rate") and m.has("format") {
        let f = m["format"];
        if f.has("bit_rate") {
            m["bit_rate"] = f["bit_rate"];
        }
    }
    return ok(m);
}

/// The raw ffprobe stream list for a file.
public fn streams(path: string) {
    ff_loc.ensure_ffmpeg();
    return ff.streams(path);
}

/// Duration in seconds (err when unknown).
public fn duration(path: string) {
    let r = probe(path);
    if r.is_err() {
        return r;
    }
    let d = float(r.unwrap()["duration"]);
    if d < 0.0 {
        return err("duration unknown for: " + path);
    }
    return ok(d);
}

// ---------------------------------------------------------------------------
// muxing / remuxing
// ---------------------------------------------------------------------------

/// Merge a video file and an audio file into `out_path` (-c copy).
/// The container follows `out_path`'s extension. opts: extra (list).
public fn mux(video: string, audio: string, out_path: string, opts: map) {
    ff_loc.ensure_ffmpeg();
    return pp.mux(video, audio, out_path, opts);
}

/// Rewrap into a new container without re-encoding (-c copy).
public fn remux(in_path: string, out_path: string, opts: map) {
    ff_loc.ensure_ffmpeg();
    return pp.remux(in_path, out_path, opts);
}

// ---------------------------------------------------------------------------
// encoding
// ---------------------------------------------------------------------------

/// Translate friendly options into the backend's argv keys.
///
/// Friendly -> backend:
///   video_codec / codec_v     video_codec
///   audio_codec / codec_a     audio_codec
///   bitrate / video_bitrate   -b:v (via extra)
///   audio_bitrate             audio_bitrate
///   sample_rate               -ar (via extra)
///   resolution / width+height resolution
///   fps                       fps
///   quality (high|medium|low|lossless or 0-51)  crf
///   crf                       crf
///   preset, pix_fmt, faststart, vf, af, extra pass through
fn backend_opts(opts: map) {
    let o = map();
    let vc = s_opt(opts, "video_codec", s_opt(opts, "codec_v", ""));
    if len(vc) > 0 {
        o["video_codec"] = vc;
    }
    let ac = s_opt(opts, "audio_codec", s_opt(opts, "codec_a", ""));
    if len(ac) > 0 {
        o["audio_codec"] = ac;
    }
    let ab = s_opt(opts, "audio_bitrate", "");
    if len(ab) > 0 {
        o["audio_bitrate"] = ab;
    }
    let res = s_opt(opts, "resolution", "");
    if len(res) > 0 {
        o["resolution"] = res;
    }
    let w = i_opt(opts, "width", 0);
    let h = i_opt(opts, "height", 0);
    if w > 0 and h > 0 {
        o["width"] = w;
        o["height"] = h;
    }
    let fps = s_opt(opts, "fps", "");
    if len(fps) > 0 {
        o["fps"] = fps;
    }
    let pix = s_opt(opts, "pix_fmt", "");
    if len(pix) > 0 {
        o["pix_fmt"] = pix;
    }
    let preset = s_opt(opts, "preset", "");
    if len(preset) > 0 {
        o["preset"] = preset;
    }
    if has_real(opts, "faststart") {
        o["faststart"] = bool(opts["faststart"]);
    }
    let vf = s_opt(opts, "vf", "");
    if len(vf) > 0 {
        o["vf"] = vf;
    }
    let af = s_opt(opts, "af", "");
    if len(af) > 0 {
        o["af"] = af;
    }

    // quality: named or numeric -> crf
    let q = s_opt(opts, "quality", "");
    if len(q) > 0 {
        let named = crf_for_quality(q);
        if named >= 0 {
            o["crf"] = named;
        } else {
            let numeric = i_opt(opts, "quality", -1);
            if numeric >= 0 and numeric <= 51 {
                o["crf"] = numeric;
            } else {
                return err("quality must be lossless/high/medium/low or a CRF 0-51, got '" + q + "'");
            }
        }
    } else if has_real(opts, "crf") {
        o["crf"] = i_opt(opts, "crf", -1);
    }

    // raw pass-through for flags the backend has no first-class key for
    let extra = list();
    if has_real(opts, "bitrate") {
        extra.push("-b:v");
        extra.push(s_opt(opts, "bitrate", ""));
    }
    let sr = i_opt(opts, "sample_rate", 0);
    if sr > 0 {
        extra.push("-ar");
        extra.push(string(sr));
    }
    if has_real(opts, "extra") and opts["extra"] != null {
        for t in opts["extra"] {
            extra.push(string(t));
        }
    }
    if len(extra) > 0 {
        o["extra"] = extra;
    }
    return ok(o);
}

/// Encode/transcode `in_path` into `out_path`.
///
/// Codecs default from the output extension (mp4 -> h264/aac, webm ->
/// vp9/opus, mp3 -> libmp3lame, ...), so `media_encode(a, b, map())` is a
/// sensible call. Returns ok(out_path) after verifying the output exists.
public fn encode(in_path: string, out_path: string, opts: map) {
    if not file_exists(in_path) {
        return err("encode: input not found: " + in_path);
    }
    if len(ext_of(out_path)) == 0 {
        return err("encode: output path needs an extension: " + out_path);
    }
    let r = ff_loc.ensure_ffmpeg();
    if r.is_err() {
        return r;
    }
    let o = backend_opts(opts);
    if o.is_err() {
        return o;
    }
    let res = ff.convert(in_path, out_path, o.unwrap());
    if res.is_err() {
        return err("encode: " + string(res.unwrap_err()));
    }
    let cap = res.unwrap();
    if not bool(cap["ok"]) {
        return err("encode: ffmpeg failed (code " + string(int(cap["code"])) + "): " + string(cap["stderr"]).trim());
    }
    let v = output_ok(out_path, "encode", MIN_OUTPUT_BYTES);
    if v.is_err() {
        return v;
    }
    return ok(out_path);
}

/// Codec name for an audio target format ("" when unsupported).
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

/// Extract the audio track as mp3/m4a/flac/ogg/opus/wav.
/// opts: audio_bitrate ("192k"), sample_rate (44100), channels, quality.
public fn extract_audio(in_path: string, out_path: string, fmt: string, opts: map) {
    if not file_exists(in_path) {
        return err("extract_audio: input not found: " + in_path);
    }
    let codec = audio_codec_for(fmt);
    if len(codec) == 0 {
        return err("extract_audio: unsupported audio format '" + fmt + "' (supported: mp3, m4a, aac, flac, ogg, opus, wav)");
    }
    let r = ff_loc.ensure_ffmpeg();
    if r.is_err() {
        return r;
    }
    let o = map("audio_codec", codec, "video_only", false);
    if fmt.lower().trim() == "mp3" {
        o["audio_bitrate"] = "192k";
    }
    let extra = list();
    if has_real(opts, "audio_bitrate") {
        o["audio_bitrate"] = s_opt(opts, "audio_bitrate", "");
    }
    let sr = i_opt(opts, "sample_rate", 0);
    if sr > 0 {
        extra.push("-ar");
        extra.push(string(sr));
    }
    if has_real(opts, "quality") {
        let named = crf_for_quality(s_opt(opts, "quality", ""));
        if named >= 0 {
            o["crf"] = named;
        }
    }
    if len(extra) > 0 {
        o["extra"] = extra;
    }
    let res = ff.extract_audio(in_path, out_path, o);
    if res.is_err() {
        return err("extract_audio: " + string(res.unwrap_err()));
    }
    let cap = res.unwrap();
    if not bool(cap["ok"]) {
        return err("extract_audio: ffmpeg failed (code " + string(int(cap["code"])) + "): " + string(cap["stderr"]).trim());
    }
    let v = output_ok(out_path, "extract_audio", MIN_OUTPUT_BYTES);
    if v.is_err() {
        return v;
    }
    return ok(out_path);
}
