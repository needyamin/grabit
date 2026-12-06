// outtmpl.mt — the `-o` output template engine (yt-dlp subset for v0.1.0).
//
// Supported fields inside %(...):
//   %(title)s  %(id)s  %(ext)s  %(extractor)s  %(format_id)s
//
// A literal percent sign is written "%%". Any other field name or unknown
// %-sequence is an actionable error.
//
// Directory support (yt-dlp semantics): literal "/" or "\" separators in
// the template split the output into a directory prefix (passed through
// UNSANITIZED — it is the user's own path) and a filename component.
// Field values are sanitized before insertion, and field values can never
// introduce directory structure themselves (forbidden chars incl. "/"
// become "_"), so "AC/DC" titles cannot escape the filename. The filename
// component additionally gets trailing dot/space trimming and the 180-char
// cap. Directory CREATION is the caller's job (no mkdir builtin in
// Spid3r v1.5.6) — render only returns the composed path.

const DEFAULT_TMPL_STR: string = "%(title)s [%(id)s].%(ext)s";

const BAD_CHARS: string = "<>:\"/\\|?*";
const FIELD_LIST: string = "title, id, ext, extractor, format_id";
const MAX_NAME_LEN: int = 180;

/// The default output template (yt-dlp compatible).
public const DEFAULT_TMPL: string = DEFAULT_TMPL_STR;

/// True for ASCII control characters and DEL.
fn is_ctrl(c: string) -> bool {
    if c.len() == 0 {
        return false;
    }
    let code = ord(c.slice(0, 1));
    return code < 32 or code == 127;
}

fn is_bad_char(c: string) -> bool {
    if is_ctrl(c) {
        return true;
    }
    return BAD_CHARS.contains(c);
}

/// Sanitize a FIELD value for safe insertion: forbidden filename
/// characters (including "/" and "\" so fields can never introduce
/// directory structure) become "_". No trailing-trim and no length cap —
/// those apply to the final filename component only.
fn sanitize_value(v: string) -> string {
    let out = "";
    let n = v.len();
    let i = 0;
    while i < n {
        let c = v.slice(i, i + 1);
        if is_bad_char(c) {
            out = out + "_";
        } else {
            out = out + c;
        }
        i = i + 1;
    }
    return out;
}

/// Replace forbidden filename characters, trim trailing dots/spaces and cap
/// the length at 180 characters.
public fn sanitize_filename(name: string) -> string {
    let out = "";
    let n = name.len();
    let i = 0;
    while i < n {
        let c = name.slice(i, i + 1);
        if is_bad_char(c) {
            out = out + "_";
        } else {
            out = out + c;
        }
        i = i + 1;
    }
    while out.len() > 0 {
        let last = out.slice(out.len() - 1, out.len());
        if last == "." or last == " " {
            out = out.slice(0, out.len() - 1);
        } else {
            break;
        }
    }
    if out.len() > MAX_NAME_LEN {
        out = out.slice(0, MAX_NAME_LEN);
        while out.len() > 0 {
            let last = out.slice(out.len() - 1, out.len());
            if last == "." or last == " " {
                out = out.slice(0, out.len() - 1);
            } else {
                break;
            }
        }
    }
    return out;
}

/// Resolve %(ext)s: ext_override wins, then the chosen format's ext, then
/// the info dict's ext.
fn resolve_ext(chosen: map, ext_override: string, info: map) -> string {
    if ext_override != "" {
        return ext_override;
    }
    if chosen != null {
        if chosen.has("format") {
            let f = chosen["format"];
            if f != null and f.has("ext") {
                let e = string(f["ext"]);
                if e != "" {
                    return e;
                }
            }
        }
        if chosen.has("video") {
            let f = chosen["video"];
            if f != null and f.has("ext") {
                let e = string(f["ext"]);
                if e != "" {
                    return e;
                }
            }
        }
    }
    return string(info["ext"]);
}

/// Resolve %(format_id)s from the chosen-selection map produced by
/// format_sel.select_format; "" when nothing was chosen.
fn resolve_format_id(chosen: map) -> string {
    if chosen == null {
        return "";
    }
    if chosen.has("format") {
        let f = chosen["format"];
        if f != null {
            return string(f["format_id"]);
        }
    }
    if chosen.has("video") and chosen.has("audio") {
        let v = chosen["video"];
        let a = chosen["audio"];
        if v != null and a != null {
            return string(v["format_id"]) + "+" + string(a["format_id"]);
        }
    }
    return "";
}

/// Render an output template against an info dict. `tmpl` may be "" to use
/// the default template. `chosen` is the select_format result map (or null).
/// `ext_override` replaces %(ext)s when non-empty.
public fn render(tmpl: string, info: map, chosen: map, ext_override: string) {
    let t = tmpl;
    if t == "" {
        t = DEFAULT_TMPL_STR;
    }
    let ext_val = resolve_ext(chosen, ext_override, info);
    let fid_val = resolve_format_id(chosen);
    let out = "";
    let n = t.len();
    let i = 0;
    while i < n {
        let c = t.slice(i, i + 1);
        if c != "%" {
            out = out + c;
            i = i + 1;
            continue;
        }
        // at a "%"
        if i + 1 < n and t.slice(i + 1, i + 2) == "%" {
            out = out + "%";
            i = i + 2;
            continue;
        }
        if i + 1 >= n or t.slice(i + 1, i + 2) != "(" {
            return err("output template has an unsupported %-sequence at position " + string(i) + " (supported fields: " + FIELD_LIST + ")");
        }
        let rest = t.slice(i + 2, n);
        let close = rest.index_of(")");
        if close < 0 {
            return err("output template has an unclosed %(...): field (supported fields: " + FIELD_LIST + ")");
        }
        let name = rest.slice(0, close);
        // the conversion must be "s" (the char right after the closing paren)
        if close + 1 >= rest.len() or rest.slice(close + 1, close + 2) != "s" {
            return err("output template field '" + name + "' must use %(" + name + ")s (supported fields: " + FIELD_LIST + ")");
        }
        let val = "";
        if name == "title" {
            val = string(info["title"]);
        } else if name == "id" {
            val = string(info["id"]);
        } else if name == "ext" {
            val = ext_val;
        } else if name == "extractor" {
            val = string(info["extractor"]);
        } else if name == "format_id" {
            val = fid_val;
        } else {
            return err("output template field '" + name + "' is not supported (supported fields: " + FIELD_LIST + ")");
        }
        out = out + sanitize_value(val);
        i = i + 2 + close + 2;
    }
    // split the rendered path at the LAST directory separator. Field
    // values were sanitized, so every separator here comes from the
    // literal template (yt-dlp-style directory support).
    let n_out = out.len();
    let sep_pos = -1;
    let j = 0;
    while j < n_out {
        let c = out.slice(j, j + 1);
        if c == "/" or c == "\\" {
            sep_pos = j;
        }
        j = j + 1;
    }
    if sep_pos < 0 {
        return ok(sanitize_filename(out));
    }
    let dir_part = out.slice(0, sep_pos);
    let name_part = sanitize_filename(out.slice(sep_pos + 1, n_out));
    if name_part == "" {
        return err("output template '" + tmpl + "' renders to an empty filename (directory part: '" + dir_part + "')");
    }
    return ok(dir_part + out.slice(sep_pos, sep_pos + 1) + name_part);
}
