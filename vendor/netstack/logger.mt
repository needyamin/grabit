// logger.mt — Leveled, scoped logging for netstack.
//
// Module-level state keeps the current level, scope tag and color flag.
// Every emit returns ok(true) when written, ok(false) when filtered, and
// err(...) for an unknown level, so callers can stay Result-based.

let state = map("level", 2, "scope", "netstack", "colors", false);

const LEVEL_NUM = map("trace", 0, "debug", 1, "info", 2, "warn", 3, "error", 4, "silent", 5);

fn level_label(n: int) -> string {
    if n == 0 {
        return "TRACE";
    }
    if n == 1 {
        return "DEBUG";
    }
    if n == 2 {
        return "INFO";
    }
    if n == 3 {
        return "WARN";
    }
    if n == 4 {
        return "ERROR";
    }
    return "LOG";
}

fn level_color(n: int) -> string {
    let esc = chr(27);
    if n == 0 {
        return esc + "[90m";
    }
    if n == 1 {
        return esc + "[36m";
    }
    if n == 2 {
        return esc + "[32m";
    }
    if n == 3 {
        return esc + "[33m";
    }
    return esc + "[31m";
}

fn color_reset() -> string {
    return chr(27) + "[0m";
}

/// Set the active level by name: trace, debug, info, warn, error or silent.
public fn set_level(name: string) {
    let n = string(name).trim().lower();
    if not LEVEL_NUM.has(n) {
        return err("Unknown log level '" + name + "'. Use trace, debug, info, warn, error or silent.");
    }
    state["level"] = LEVEL_NUM[n];
    return ok(map("level", n));
}

/// Current level as a number (0 trace .. 5 silent).
public fn level() -> int {
    return int(state["level"]);
}

/// Current level as a lowercase name.
public fn level_name() -> string {
    return level_label(int(state["level"])).lower();
}

/// Set the scope tag printed in front of every line.
public fn set_scope(tag: string) {
    let t = string(tag).trim();
    if len(t) == 0 {
        return err("Scope tag must not be empty");
    }
    state["scope"] = t;
    return ok(map("scope", t));
}

/// Current scope tag.
public fn scope() -> string {
    return string(state["scope"]);
}

/// Enable or disable ANSI colors on emitted lines.
public fn set_colors(on: bool) {
    state["colors"] = on;
    return ok(map("colors", on));
}

/// True when messages at the given level name are currently emitted.
public fn enabled(level_str: string) -> bool {
    let n = string(level_str).trim().lower();
    if not LEVEL_NUM.has(n) {
        return false;
    }
    return int(LEVEL_NUM[n]) >= int(state["level"]);
}

/// Emit one line at a level name. ok(true) written, ok(false) filtered.
public fn log(level_str: string, msg: string) {
    let n = string(level_str).trim().lower();
    if not LEVEL_NUM.has(n) {
        return err("Unknown log level '" + level_str + "'. Use trace, debug, info, warn, error or silent.");
    }
    let num = int(LEVEL_NUM[n]);
    if num < int(state["level"]) {
        return ok(false);
    }
    let line = "[" + string(state["scope"]) + "][" + level_label(num) + "] " + string(msg);
    if state["colors"] == true {
        println(level_color(num) + line + color_reset());
    } else {
        println(line);
    }
    return ok(true);
}

public fn trace(msg: string) {
    return log("trace", msg);
}

public fn debug(msg: string) {
    return log("debug", msg);
}

public fn info(msg: string) {
    return log("info", msg);
}

public fn warn(msg: string) {
    return log("warn", msg);
}

public fn error(msg: string) {
    return log("error", msg);
}

/// Log a Result payload: JSON on success, error text on failure.
/// When ok_msg is non-empty it replaces the JSON dump on success.
public fn log_result(res, ok_msg: string = "") {
    if res.is_err() {
        return log("error", string(res.unwrap_err()));
    }
    let body = string(ok_msg);
    if len(body) == 0 {
        try {
            body = json_write(res.unwrap());
        } catch (_e) {
            body = string(res.unwrap());
        }
    }
    return log("info", body);
}
