// lib.mt — Public facade for the Spid3r netstack package.
//
// Consumers import only this module:
//
//   import "netstack/lib" as ns;
//
// Every public function is re-exported flat; the README groups them as
// namespaces (core / url / log / http / auth / graphql) for readability.
// Transport modules (TCP/UDP/WebSocket, FTP/SFTP) live in other packages
// and will extend this facade separately.

import "core" as core;
import "url" as urlm;
import "logger" as logger;
import "http" as http;
import "auth" as auth;
import "graphql" as graphql;
import "transport" as tp;
import "ws" as wsm;
import "file_transfer" as ftm;

public const VERSION: string = "0.1.0";

// ---------------------------------------------------------------------------
// Core helpers
// ---------------------------------------------------------------------------

public fn is_fail(res) -> bool {
    return core.is_fail(res);
}

public fn reason(res) -> string {
    return core.reason(res);
}

public fn field(m: map, key: string, dflt: string) -> string {
    return core.field(m, key, dflt);
}

public fn ifield(m: map, key: string, dflt: int) -> int {
    return core.ifield(m, key, dflt);
}

public fn bfield(m: map, key: string, dflt: bool) -> bool {
    return core.bfield(m, key, dflt);
}

public fn clamp_int(v: int, lo: int, hi: int) -> int {
    return core.clamp_int(v, lo, hi);
}

public fn env_text(name: string, dflt: string) -> string {
    return core.env_text(name, dflt);
}

public fn ms_since(t0: int) -> int {
    return core.ms_since(t0);
}

public fn non_empty(s: string, what: string) {
    return core.non_empty(s, what);
}

public fn parse_json(text: string, what: string) {
    return core.parse_json(text, what);
}

public fn json_text(v) -> string {
    return core.json_text(v);
}

public fn to_text(v) -> string {
    return core.to_text(v);
}

public fn to_hex(nums: list) -> string {
    return core.to_hex(nums);
}

public fn from_hex(text: string) {
    return core.from_hex(text);
}

public fn merge(base: map, extra: map) -> map {
    return core.merge(base, extra);
}

public fn list_contains(items: list, want) -> bool {
    return core.list_contains(items, want);
}

public fn join_errors(a: string, b: string) -> string {
    return core.join_errors(a, b);
}

public fn preview(s: string, max_len: int = 200) -> string {
    return core.preview(s, max_len);
}

// ---------------------------------------------------------------------------
// URL utilities
// ---------------------------------------------------------------------------

public fn url_parse(u: string) {
    return urlm.parse(u);
}

public fn is_http_url(u: string) -> bool {
    return urlm.is_http_url(u);
}

public fn is_https_url(u: string) -> bool {
    return urlm.is_https_url(u);
}

public fn url_encode_component(s: string) -> string {
    return urlm.encode_component(s);
}

public fn url_decode_component(s: string) -> string {
    return urlm.decode_component(s);
}

public fn url_encode_path(s: string) -> string {
    return urlm.encode_path(s);
}

public fn url_encode_query(params: map) -> string {
    return urlm.encode_query(params);
}

public fn form_encode(params: map) -> string {
    return urlm.form_encode(params);
}

public fn url_parse_query(q: string) -> map {
    return urlm.parse_query(q);
}

public fn url_build(base: string, path: string = "", params: map = null) {
    return urlm.build(base, path, params);
}

public fn url_join(base: string, rel: string) {
    return urlm.resolve(base, rel);
}

public fn url_normalize(u: string) {
    return urlm.normalize(u);
}

public fn url_scheme(u: string) -> string {
    return urlm.scheme_of(u);
}

public fn url_host(u: string) -> string {
    return urlm.host_of(u);
}

public fn url_port(u: string) -> int {
    return urlm.port_of(u);
}

public fn url_effective_port(u: string) -> int {
    return urlm.effective_port(u);
}

public fn url_path(u: string) -> string {
    return urlm.path_of(u);
}

public fn url_origin(u: string) -> string {
    return urlm.origin(u);
}

public fn url_get_param(u: string, key: string) -> string {
    return urlm.get_param(u, key);
}

public fn url_set_param(u: string, key: string, value: string) {
    return urlm.set_param(u, key, value);
}

public fn url_remove_param(u: string, key: string) {
    return urlm.remove_param(u, key);
}

// ---------------------------------------------------------------------------
// Logging
// ---------------------------------------------------------------------------

public fn log_set_level(name: string) {
    return logger.set_level(name);
}

public fn log_level() -> int {
    return logger.level();
}

public fn log_level_name() -> string {
    return logger.level_name();
}

public fn log_set_scope(tag: string) {
    return logger.set_scope(tag);
}

public fn log_scope() -> string {
    return logger.scope();
}

public fn log_set_colors(on: bool) {
    return logger.set_colors(on);
}

public fn log_enabled(level_str: string) -> bool {
    return logger.enabled(level_str);
}

public fn log(level_str: string, msg: string) {
    return logger.log(level_str, msg);
}

public fn log_trace(msg: string) {
    return logger.trace(msg);
}

public fn log_debug(msg: string) {
    return logger.debug(msg);
}

public fn log_info(msg: string) {
    return logger.info(msg);
}

public fn log_warn(msg: string) {
    return logger.warn(msg);
}

public fn log_error(msg: string) {
    return logger.error(msg);
}

public fn log_result(res, ok_msg: string = "") {
    return logger.log_result(res, ok_msg);
}

// ---------------------------------------------------------------------------
// HTTP client
// ---------------------------------------------------------------------------

public fn http_default_opts() -> map {
    return http.default_opts();
}

public fn request(method: string, target: string, headers = null, body = null, opts = null) {
    return http.request(method, target, headers, body, opts);
}

public fn get(target: string, headers = null, opts = null) {
    return http.get(target, headers, opts);
}

public fn head(target: string, headers = null, opts = null) {
    return http.head(target, headers, opts);
}

public fn post(target: string, body, headers = null, opts = null) {
    return http.post(target, body, headers, opts);
}

public fn put(target: string, body, headers = null, opts = null) {
    return http.put(target, body, headers, opts);
}

public fn patch(target: string, body, headers = null, opts = null) {
    return http.patch(target, body, headers, opts);
}

public fn delete(target: string, headers = null, opts = null) {
    return http.delete(target, headers, opts);
}

public fn post_json(target: string, data, headers = null, opts = null) {
    return http.post_json(target, data, headers, opts);
}

public fn post_form(target: string, params: map, headers = null, opts = null) {
    return http.post_form(target, params, headers, opts);
}

public fn get_json(target: string, headers = null, opts = null) {
    return http.get_json(target, headers, opts);
}

public fn response_header(resp: map, name: string) -> string {
    return http.header(resp, name);
}

public fn ok_status(resp: map) -> bool {
    return http.ok_status(resp);
}

public fn status_family(code: int) -> string {
    return http.status_family(code);
}

public fn build_multipart(fields: map = null, files: list = null) {
    return http.build_multipart(fields, files);
}

public fn parse_multipart(body, content_type: string) {
    return http.parse_multipart(body, content_type);
}

public fn upload_file(target: string, field_name: string, path: string, headers = null, opts = null) {
    return http.upload_file(target, field_name, path, headers, opts);
}

public fn download(target: string, path: string, headers = null, opts = null) {
    return http.download(target, path, headers, opts);
}

public fn download_text(target: string, path: string, headers = null, opts = null) {
    return http.download_text(target, path, headers, opts);
}

public fn new_cookie_jar() -> map {
    return http.new_cookie_jar();
}

public fn store_cookies(jar: map, target: string, resp: map) {
    return http.store_cookies(jar, target, resp);
}

public fn cookie_header(jar: map, target: string) -> string {
    return http.cookie_header(jar, target);
}

public fn request_cookies(jar: map, method: string, target: string, headers = null, body = null, opts = null) {
    return http.request_cookies(jar, method, target, headers, body, opts);
}

// ---------------------------------------------------------------------------
// Auth
// ---------------------------------------------------------------------------

public fn basic(user: string, pass: string) -> string {
    return auth.basic(user, pass);
}

public fn basic_header(user: string, pass: string) -> map {
    return auth.basic_header(user, pass);
}

public fn bearer(token: string) -> map {
    return auth.bearer(token);
}

public fn api_key(name: string, value: string) -> map {
    return auth.api_key(name, value);
}

public fn sha256_hex(text: string) -> string {
    return auth.sha256_hex(text);
}

public fn hmac_sha256_hex(key: string, msg: string) -> string {
    return auth.hmac_sha256_hex(key, msg);
}

public fn secure_equals(a: string, b: string) -> bool {
    return auth.secure_equals(a, b);
}

public fn jwt_encode_hs256(payload: map, secret: string, header_extra: map = null) {
    return auth.jwt_encode_hs256(payload, secret, header_extra);
}

public fn jwt_decode(token: string) {
    return auth.jwt_decode(token);
}

public fn jwt_verify_hs256(token: string, secret: string, leeway_s: int = 60) {
    return auth.jwt_verify_hs256(token, secret, leeway_s);
}

public fn jwt_claims(token: string) {
    return auth.jwt_claims(token);
}

public fn oauth2_client_credentials(token_url: string, client_id: string, client_secret: string, scope: string = "") {
    return auth.oauth2_client_credentials(token_url, client_id, client_secret, scope);
}

// ---------------------------------------------------------------------------
// GraphQL
// ---------------------------------------------------------------------------

public fn graphql_request(endpoint: string, payload: map, opts: map = null) {
    return graphql.request(endpoint, payload, opts);
}

public fn graphql_query(endpoint: string, q: string, variables: map = null, opts: map = null) {
    return graphql.query(endpoint, q, variables, opts);
}

public fn graphql_mutation(endpoint: string, q: string, variables: map = null, opts: map = null) {
    return graphql.mutation(endpoint, q, variables, opts);
}

// ---------------------------------------------------------------------------
// TCP / UDP transport (module: transport.mt, owner: nettransport)
//
// Facade names are "tp_" + the module's own function name; transport's
// internal API is untouched. tp_local / tp_close / tp_info / tp_is_open
// are generic and work on TCP conns, listeners and UDP sockets alike.
// Names mirror native builtins deliberately avoided (tcp_connect,
// udp_bind, ...) so `spid3r check` stays warning-free.
// ---------------------------------------------------------------------------

public fn tp_connect(host: string, port: int, opts: map) { return tp.connect(host, port, opts); }
public fn tp_connect_addr(addr: string, opts: map) { return tp.connect_addr(addr, opts); }
public fn tp_listen(host: string, port: int, opts: map) { return tp.listen(host, port, opts); }
public fn tp_listen_addr(addr: string, opts: map) { return tp.listen_addr(addr, opts); }
public fn tp_accept(listener: map, opts: map) { return tp.accept(listener, opts); }
public fn tp_accept_timeout(listener: map, wait_ms: int, opts: map) { return tp.accept_timeout(listener, wait_ms, opts); }
public fn tp_read(conn: map, max: int, opts: map) { return tp.read(conn, max, opts); }
public fn tp_read_exact(conn: map, n: int, opts: map) { return tp.read_exact(conn, n, opts); }
public fn tp_read_line(conn: map, opts: map) { return tp.read_line(conn, opts); }
public fn tp_read_until(conn: map, delim: string, opts: map) { return tp.read_until(conn, delim, opts); }
public fn tp_write(conn: map, data: string, opts: map) { return tp.write(conn, data, opts); }
public fn tp_write_bytes(conn: map, data, opts: map) { return tp.write_bytes(conn, data, opts); }
public fn tp_set_timeout(conn: map, ms: int) { return tp.set_timeout(conn, ms); }
public fn tp_local(handle: map) { return tp.local(handle); }
public fn tp_peer(conn: map) { return tp.peer(conn); }
public fn tp_info(handle: map) { return tp.info(handle); }
public fn tp_is_open(handle: map) -> bool { return tp.is_open(handle); }
public fn tp_poll(conns: list, opts: map) { return tp.poll(conns, opts); }
public fn tp_close(handle: map) { return tp.close(handle); }

public fn tp_bind(host: string, port: int, opts: map) { return tp.bind(host, port, opts); }
public fn tp_bind_addr(addr: string, opts: map) { return tp.bind_addr(addr, opts); }
public fn tp_send(sock: map, addr: string, data, opts: map) { return tp.send(sock, addr, data, opts); }
public fn tp_send_parts(sock: map, host: string, port: int, data, opts: map) { return tp.send_parts(sock, host, port, data, opts); }
public fn tp_recv(sock: map, max: int, opts: map) { return tp.recv(sock, max, opts); }
public fn tp_broadcast(sock: map, enable: bool) { return tp.broadcast(sock, enable); }

public fn format_addr(host: string, port: int) -> string { return tp.format_addr(host, port); }
public fn split_addr(addr: string) { return tp.split_addr(addr); }
public fn is_valid_port(port: int) -> bool { return tp.is_valid_port(port); }
public fn is_valid_bind_port(port: int) -> bool { return tp.is_valid_bind_port(port); }
public fn resolve_timeout(opts: map, fallback: int) -> int { return tp.resolve_timeout(opts, fallback); }
public fn resolve_max(opts: map, fallback: int) -> int { return tp.resolve_max(opts, fallback); }
public fn bytes_to_string(b) -> string { return tp.bytes_to_string(b); }

// ---------------------------------------------------------------------------
// WebSocket (module: ws.mt, owner: nettransport)
//
// ws_send / ws_send_bytes / ws_recv / ws_close are native builtin names,
// so the facade uses ws_write / ws_write_bytes / ws_read / ws_disconnect
// to keep `spid3r check` free of shadow warnings.
// ---------------------------------------------------------------------------

public fn ws_open(url: string, opts: map) { return wsm.open(url, opts); }
public fn ws_write(h: map, text: string, opts: map) { return wsm.send(h, text, opts); }
public fn ws_write_bytes(h: map, data, opts: map) { return wsm.send_bytes(h, data, opts); }
public fn ws_read(h: map, opts: map) { return wsm.recv(h, opts); }
public fn ws_recv_raw(h: map) { return wsm.recv_raw(h); }
public fn ws_text(h: map, opts: map) { return wsm.text(h, opts); }
public fn ws_binary(h: map, opts: map) { return wsm.binary(h, opts); }
public fn ws_disconnect(h: map) { return wsm.close(h); }
public fn ws_is_open(h: map) -> bool { return wsm.is_open(h); }
public fn ws_info(h: map) { return wsm.info(h); }

// ---------------------------------------------------------------------------
// FTP / FTPS / SFTP file transfer (module: file_transfer.mt, owner: nettransfer)
//
// Facade names are "ft_" + the module's own function name; none collide
// with native builtins or existing facade names. All operations take a
// target URL (ftp://, ftps://, sftp://) and an opts map per
// ft_default_opts(); every function returns Result.
// ---------------------------------------------------------------------------

public fn ft_default_opts() -> map { return ftm.default_opts(); }

public fn ft_validate_host(host: string) { return ftm.validate_host(host); }
public fn ft_validate_port(port: int) { return ftm.validate_port(port); }
public fn ft_validate_user(user: string) { return ftm.validate_user(user); }
public fn ft_validate_password(password: string) { return ftm.validate_password(password); }
public fn ft_validate_remote_path(path: string) { return ftm.validate_remote_path(path); }
public fn ft_validate_local_path(path: string) { return ftm.validate_local_path(path); }

public fn ft_parse_target(raw: string) { return ftm.parse_target(raw); }

public fn ft_resolve_curl(o: map = null) { return ftm.resolve_curl(o); }
public fn ft_resolve_sftp(o: map = null) { return ftm.resolve_sftp(o); }

public fn ft_capabilities() { return ftm.capabilities(); }
public fn ft_probe() { return ftm.probe(); }

public fn ft_upload(target: string, local_path: string, opts = null) { return ftm.upload(target, local_path, opts); }
public fn ft_download(target: string, local_path: string, opts = null) { return ftm.download(target, local_path, opts); }
public fn ft_list_remote(target: string, opts = null) { return ftm.list_remote(target, opts); }
public fn ft_delete(target: string, opts = null) { return ftm.delete(target, opts); }
public fn ft_mkdir(target: string, opts = null) { return ftm.mkdir(target, opts); }
