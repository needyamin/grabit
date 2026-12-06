// errors.mt — Result helpers for grabit, mirroring the house style.
//
// Every grabit function that can fail returns ok(value) / err("reason")
// with actionable messages. These helpers make success checks and error
// extraction uniform across the package and its consumers.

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
