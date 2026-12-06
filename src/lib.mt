// lib.mt — Public facade for the Spid3r grabit package.
//
// Consumers import only this module:
//
//   import "grabit/lib" as dl;
//
// grabit is a yt-dlp-style media download engine: it extracts downloadable
// formats from a URL (direct media, HLS m3u8, DASH mpd; site extractors grow
// from v0.2.0), selects a format (-f expressions), downloads it, and
// post-processes with ffmpeg (mux, audio extraction, remux).
//
// The one-call entry point is dl.download(url, opts); lower layers are
// re-exported for advanced use (custom extractors, manual pipelines, CLIs).

import "errors" as errors;
import "info_dict" as info_dict;
import "format_sel" as format_sel;
import "outtmpl" as outtmpl;
import "registry" as registry;
import "manager" as manager;
import "dl_http" as dl_http;
import "dl_hls" as dl_hls;
import "dl_dash" as dl_dash;
import "dl_ffmpeg" as dl_ffmpeg;
import "pp_ffmpeg" as pp;
import "media_api" as media;
import "ffmpeg_locator" as ff_loc;

public const VERSION: string = "0.1.0";

// ---------------------------------------------------------------------------
// One-call download
// ---------------------------------------------------------------------------

/// Download media from a URL. opts keys (all optional):
///   "format"      -f expression: "b" (default), "bv+ba", "ba", "worst", "/" fallbacks
///   "output"      output template, default "%(title)s [%(id)s].%(ext)s"
///   "audio_only"  true → extract audio after download (-x)
///   "audio_format" mp3|m4a|flac|ogg|opus|wav (default "mp3", with audio_only)
///   "merge_format" container for merged downloads, default "mp4"
///   "cookies"     cookies file path (passed to netstack)
///   "referer"     Referer header
///   "headers"     map of extra headers
///   "proxy"       proxy URL (passed to netstack)
///   "concurrency" HLS segment workers, default 4
///   "max_buffer_mb" above this size, direct downloads use ffmpeg streaming (default 512)
///   "quiet"       suppress downloader progress printing
/// Returns ok(map{"path", "info", "log"}).
public fn download(url: string, opts: map) {
    return manager.download(url, opts);
}

/// Convenience: download with default options, save to the default template.
public fn grab(url: string) {
    return manager.download(url, map());
}

/// Download a single Format (as returned inside InfoDict["formats"]) to an
/// exact output path. Protocol dispatch: https (small → netstack, large →
/// ffmpeg streaming), hls, dash.
public fn fetch_format(fmt: map, out_path: string, opts: map) {
    return manager.fetch_format(fmt, out_path, opts);
}

// ---------------------------------------------------------------------------
// Extraction & selection
// ---------------------------------------------------------------------------

/// Extract downloadable formats for a URL → list of InfoDict maps.
public fn extract(url: string, opts: map) {
    return registry.match_and_extract(url, opts);
}

/// Select a format from formats with a -f style expression.
/// Returns {"merge": false, "format": F} or {"merge": true, "video": V, "audio": A}.
public fn select_format(formats: list, expr: string) {
    return format_sel.select_format(formats, expr);
}

/// yt-dlp `-F` style format table (text).
public fn list_formats(formats: list) -> string {
    return format_sel.list_formats(formats);
}

/// Render an output template: %(title)s %(id)s %(ext)s %(extractor)s %(format_id)s.
/// tmpl "" uses the default "%(title)s [%(id)s].%(ext)s".
public fn render_outtmpl(tmpl: string, info: map, chosen: map, ext_override: string) {
    return outtmpl.render(tmpl, info, chosen, ext_override);
}

// ---------------------------------------------------------------------------
// Downloaders (advanced use)
// ---------------------------------------------------------------------------

/// Native HLS: parse an m3u8 playlist text (pure; no network).
public fn parse_m3u8(text: string, base_url: string) {
    return dl_hls.parse_m3u8(text, base_url);
}

/// Fetch master m3u8 → one Format per variant.
public fn parse_master_url(url: string, opts: map) {
    return dl_hls.parse_master_url(url, opts);
}

/// Download an HLS stream to out_path (TS via concat demuxer; fMP4/complex
/// via ffmpeg reading the playlist). AES-128 streams err until v0.2.0.
public fn fetch_hls(manifest_url: string, out_path: string, opts: map) {
    return dl_hls.fetch_hls(manifest_url, out_path, opts);
}

/// Native DASH: parse mpd text (pure; no network).
public fn parse_mpd(text: string, base_url: string) {
    return dl_dash.parse_mpd(text, base_url);
}

/// Expand a DASH SegmentTemplate ($RepresentationID$/$Bandwidth$/$Number$/$Time$).
public fn expand_template(tmpl: string, rep_id: string, bandwidth: int, number: int, time: int) -> string {
    return dl_dash.expand_template(tmpl, rep_id, bandwidth, number, time);
}

/// Fetch mpd master → Formats (video + audio representations).
public fn parse_mpd_formats(url: string, opts: map) {
    return dl_dash.parse_mpd_formats(url, opts);
}

/// Download a DASH stream to out_path.
public fn fetch_dash(manifest_url: string, out_path: string, opts: map) {
    return dl_dash.fetch_dash(manifest_url, out_path, opts);
}

/// ffmpeg-as-downloader: stream ANY direct URL to disk (-c copy). Use for
/// large files; netstack buffering makes small downloads cheaper.
public fn download_direct(url: string, out_path: string, opts: map) {
    return dl_ffmpeg.download_direct(url, out_path, opts);
}

/// Probe a URL: {"content_type", "length" (0 unknown), "final_url"}.
public fn probe(url: string, opts: map) {
    return dl_http.probe(url, opts);
}

/// Small buffered HTTP download (netstack). Large files: download_direct.
public fn download_small(url: string, path: string, opts: map) {
    return dl_http.download_small(url, path, opts);
}

// ---------------------------------------------------------------------------
// Post-processing (ffmpeg)
// ---------------------------------------------------------------------------

/// Merge a video and an audio file (-c copy).
public fn mux(video: string, audio: string, out_path: string, opts: map) {
    return pp.mux(video, audio, out_path, opts);
}

/// Extract/transcode the audio track (mp3/m4a/flac/ogg/opus/wav).
public fn extract_audio(in_path: string, out_path: string, fmt: string) {
    return pp.extract_audio(in_path, out_path, fmt);
}

/// Container remux (-c copy).
public fn remux(in_path: string, out_path: string, opts: map) {
    return pp.remux(in_path, out_path, opts);
}

/// Media duration in seconds (ffprobe; errs on unknown).
public fn probe_duration(path: string) {
    return pp.probe_duration(path);
}

// ---------------------------------------------------------------------------
// Media API (generic, not download-specific)
// ---------------------------------------------------------------------------

/// Full media metadata: duration, format, size, bit rate, has_video,
/// video_codec, width, height, fps, pix_fmt, has_audio, audio_codec,
/// sample_rate, channels, audio_bitrate, streams, chapters.
public fn media_probe(path: string) {
    return media.probe(path);
}

/// Raw ffprobe stream list.
public fn media_streams(path: string) {
    return media.streams(path);
}

/// Duration in seconds (err when unknown).
public fn media_duration(path: string) {
    return media.duration(path);
}

/// Merge a video file and an audio file into out_path (-c copy).
/// The container follows the output extension (mp4, mkv, ...).
public fn media_mux(video: string, audio: string, out_path: string, opts: map) {
    return media.mux(video, audio, out_path, opts);
}

/// Rewrap into a different container without re-encoding (-c copy).
public fn media_remux(in_path: string, out_path: string, opts: map) {
    return media.remux(in_path, out_path, opts);
}

/// Encode/transcode a media file.
/// opts keys (all optional): video_codec, audio_codec, bitrate ("4M"),
/// audio_bitrate ("192k"), sample_rate (44100), resolution ("1280x720"),
/// width+height, fps, quality ("high"|"medium"|"low"|"lossless" or CRF 0-51),
/// crf, preset, pix_fmt, faststart, vf, af, extra (raw argv list).
/// Codecs default smartly from the output extension.
public fn media_encode(in_path: string, out_path: string, opts: map) {
    return media.encode(in_path, out_path, opts);
}

/// Extract the audio track as mp3/m4a/flac/ogg/opus/wav.
/// opts keys: audio_bitrate, sample_rate, quality.
public fn media_extract_audio(in_path: string, out_path: string, fmt: string, opts: map) {
    return media.extract_audio(in_path, out_path, fmt, opts);
}

/// True when an ffmpeg/ffprobe binary is resolvable (system, env, or the
/// bundled build under tools/).
public fn ffmpeg_available() {
    return ff_loc.ensure_ffmpeg();
}

// ---------------------------------------------------------------------------
// InfoDict helpers & Result utilities
// ---------------------------------------------------------------------------

/// Build a Format map (see InfoDict contract in src/info_dict.mt).
public fn fmt_new(format_id: string, url: string, ext: string, protocol: string) -> map {
    return info_dict.fmt_new(format_id, url, ext, protocol);
}

/// Build an InfoDict map.
public fn info_new(id: string, title: string, webpage_url: string) -> map {
    return info_dict.info_new(id, title, webpage_url);
}

/// True when a Result holds an error.
public fn is_fail(res) -> bool {
    return errors.is_fail(res);
}

/// Error text from a failed Result, "" when it succeeded.
public fn reason(res) -> string {
    return errors.reason(res);
}
