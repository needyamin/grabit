// core.mt — Shared result helpers, defensive field access and small
// conversion utilities used by every other netstack module.

/// True when a Result holds an error.
public fn is_fail(res) -> bool {
    return res.is_err();
}

/// Error text from a failed Result, "" when it succeeded.
public fn reason(res) -> string {
    if res.is_err() {
        return string(res.unwrap_err());
    }
    return "";
}

/// Return a string field from a map, or a default when absent/null.
public fn field(m: map, key: string, dflt: string) -> string {
    if m.has(key) and m[key] != null {
        return string(m[key]);
    }
    return dflt;
}

/// Return an int field from a map, or a default when absent or non-numeric.
public fn ifield(m: map, key: string, dflt: int) -> int {
    if not m.has(key) or m[key] == null {
        return dflt;
    }
    try {
        return int(m[key]);
    } catch (_e) {
        return dflt;
    }
}

/// Return a bool field from a map, accepting bools and truthy strings.
public fn bfield(m: map, key: string, dflt: bool) -> bool {
    if not m.has(key) or m[key] == null {
        return dflt;
    }
    let v = m[key];
    if type_of(v) == "bool" {
        return v;
    }
    let s = string(v).lower().trim();
    if s == "true" or s == "1" or s == "yes" or s == "on" {
        return true;
    }
    if s == "false" or s == "0" or s == "no" or s == "off" {
        return false;
    }
    return dflt;
}

/// Clamp an int into [lo, hi].
public fn clamp_int(v: int, lo: int, hi: int) -> int {
    if v < lo {
        return lo;
    }
    if v > hi {
        return hi;
    }
    return v;
}

/// Read an environment variable as trimmed text, or a default when unset.
public fn env_text(name: string, dflt: string) -> string {
    let v = env(name);
    if v.is_some() {
        let t = string(v.unwrap()).trim();
        if len(t) > 0 {
            return t;
        }
    }
    return dflt;
}

/// Milliseconds elapsed since a now_ms() timestamp.
public fn ms_since(t0: int) -> int {
    return now_ms() - t0;
}

/// Require a non-empty string, returning the trimmed value.
public fn non_empty(s: string, what: string) {
    let t = string(s).trim();
    if len(t) == 0 {
        return err(what + " must not be empty");
    }
    return ok(t);
}

/// Parse JSON text, converting builtin throws into err().
public fn parse_json(text: string, what: string) {
    try {
        return ok(json_parse(text));
    } catch (e) {
        return err("Invalid JSON in " + what + ": " + string(e));
    }
}

/// Serialize a value as JSON text.
public fn json_text(v) -> string {
    return json_write(v);
}

/// Convert bytes (via utf8) or any other value to text.
public fn to_text(v) -> string {
    if type_of(v) == "bytes" {
        return v.utf8();
    }
    return string(v);
}

/// Lowercase hex encoding of a list of byte values.
public fn to_hex(nums: list) -> string {
    let out = "";
    for n in nums {
        let v = int(n) % 256;
        out = out + hex_digit(v / 16) + hex_digit(v % 16);
    }
    return out;
}

const HEX_CHARS: string = "0123456789abcdef";

fn hex_val(c: string) -> int {
    return HEX_CHARS.index_of(string(c));
}

/// Decode hex text (even length, 0-9a-fA-F) into bytes.
public fn from_hex(text: string) {
    let t = string(text).trim().lower();
    if len(t) == 0 {
        return err("Hex text is empty");
    }
    if len(t) % 2 != 0 {
        return err("Hex text has an odd length");
    }
    let nums = list();
    let i = 0;
    while i < len(t) {
        let hi = hex_val(t.slice(i, i + 1));
        let lo = hex_val(t.slice(i + 1, i + 2));
        if hi < 0 or lo < 0 {
            return err("Invalid hex character at position " + string(i));
        }
        nums.push(hi * 16 + lo);
        i += 2;
    }
    return ok(bytes(nums));
}

fn hex_digit(v: int) -> string {
    if v < 10 {
        return chr(48 + v);
    }
    return chr(87 + v);
}

/// Merge two maps into a new map; values from `extra` win.
public fn merge(base: map, extra: map) -> map {
    let out = map();
    for (k, v) in base {
        out[k] = v;
    }
    for (k, v) in extra {
        out[k] = v;
    }
    return out;
}

/// True when a list contains a value, compared by string form.
public fn list_contains(items: list, want) -> bool {
    let w = string(want);
    for item in items {
        if string(item) == w {
            return true;
        }
    }
    return false;
}

/// Join two error messages with "; ", dropping empty sides.
public fn join_errors(a: string, b: string) -> string {
    if len(a) == 0 {
        return b;
    }
    if len(b) == 0 {
        return a;
    }
    return a + "; " + b;
}

/// Truncate text for error previews and log lines.
public fn preview(s: string, max_len: int = 200) -> string {
    let t = string(s);
    if len(t) > max_len {
        return t.slice(0, max_len) + "...";
    }
    return t;
}
