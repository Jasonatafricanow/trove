//! Optional Streamable HTTP JSON-RPC 2.0 transport (`--http 127.0.0.1:<port>`) for `trove-mcp`.
//!
//! Security guarantees:
//! - Strictly loopback-only bind (`127.0.0.1` / `::1` / `localhost`).
//! - Mandatory `Host` whitelist rejecting missing/empty or non-loopback `Host` (`403 Forbidden`).
//! - Strict `Origin` & `Sec-Fetch-Site` checks with ZERO CORS headers (`Access-Control-Allow-Origin`).
//! - Optional constant-time `X-Trove-Token` / `Authorization: Bearer <token>` authentication (`401`).
//! - Pure `std::net` implementation (zero async runtime bloat).

use serde_json::{json, Value};
use std::collections::HashMap;
use std::io::{BufRead, BufReader, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream, ToSocketAddrs};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;
use trove_core::net_guard::{
    ct_eq, loopback_host_allowed, origin_sec_fetch_allowed, OriginPolicy,
};

const MAX_HTTP_BODY_BYTES: usize = 4 * 1024 * 1024;
const MAX_HEADER_LINES: usize = 128;
pub const MAX_REQUEST_LINE_BYTES: usize = 8192;
pub const MAX_HEADER_LINE_BYTES: usize = 8192;
pub const MAX_HTTP_CONCURRENT_CONNS: usize = 8;
const HEADER_READ_TIMEOUT: Duration = Duration::from_secs(5);
const BODY_READ_TIMEOUT: Duration = Duration::from_secs(15);

#[derive(Debug, PartialEq, Eq)]
enum LineReadError {
    TooLong,
    InvalidUtf8,
    Io,
}

/// Read a single `\n`-terminated line strictly capped at `max_bytes` using `Read::take`,
/// preventing unbounded heap growth (OOM DoS) from unauthenticated clients.
fn read_line_capped<R: BufRead>(
    reader: &mut R,
    max_bytes: usize,
) -> Result<Option<String>, LineReadError> {
    let mut buf: Vec<u8> = Vec::with_capacity(256.min(max_bytes));
    let mut limited = reader.by_ref().take((max_bytes + 1) as u64);
    let n = limited.read_until(b'\n', &mut buf).map_err(|_| LineReadError::Io)?;
    if n == 0 {
        return Ok(None);
    }
    if buf.len() > max_bytes || (buf.len() == max_bytes && !buf.ends_with(b"\n")) {
        return Err(LineReadError::TooLong);
    }
    String::from_utf8(buf)
        .map(Some)
        .map_err(|_| LineReadError::InvalidUtf8)
}

struct ActiveSlotGuard {
    active: Arc<AtomicUsize>,
}

impl ActiveSlotGuard {
    fn try_acquire(active: &Arc<AtomicUsize>, limit: usize) -> Option<Self> {
        let mut cur = active.load(Ordering::Acquire);
        loop {
            if cur >= limit {
                return None;
            }
            match active.compare_exchange_weak(
                cur,
                cur + 1,
                Ordering::AcqRel,
                Ordering::Acquire,
            ) {
                Ok(_) => {
                    return Some(Self {
                        active: Arc::clone(active),
                    });
                }
                Err(actual) => cur = actual,
            }
        }
    }
}

impl Drop for ActiveSlotGuard {
    fn drop(&mut self) {
        self.active.fetch_sub(1, Ordering::AcqRel);
    }
}

pub fn parse_loopback_bind(raw: &str) -> Result<SocketAddr, String> {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return Err("--http 地址不能为空，例如 127.0.0.1:8775".into());
    }
    let addrs: Vec<SocketAddr> = trimmed
        .to_socket_addrs()
        .map_err(|e| format!("无法解析 --http 监听地址 {trimmed:?}：{e}"))?
        .collect();
    let Some(addr) = addrs.into_iter().find(|a| a.ip().is_loopback()) else {
        return Err(format!(
            "安全拒绝：--http 仅允许绑定本机回环地址（127.0.0.1 / localhost / [::1]），收到 {trimmed:?}"
        ));
    };
    Ok(addr)
}

#[inline]
pub fn constant_time_eq(a: &[u8], b: &[u8]) -> bool {
    ct_eq(a, b)
}

#[inline]
pub fn http_host_allowed(host_hdr: Option<&str>) -> bool {
    loopback_host_allowed(host_hdr, None, None)
}

#[inline]
pub fn http_origin_allowed(origin_hdr: Option<&str>, sec_fetch_site: Option<&str>, port: u16) -> bool {
    origin_sec_fetch_allowed(origin_hdr, sec_fetch_site, port, OriginPolicy::MCP_STRICT)
}

pub fn token_authorized(headers: &HashMap<String, String>, expected_token: Option<&str>) -> bool {
    let Some(expected) = expected_token.map(str::trim).filter(|s| !s.is_empty()) else {
        return true;
    };
    if let Some(got) = headers.get("x-trove-token") {
        if constant_time_eq(got.trim().as_bytes(), expected.as_bytes()) {
            return true;
        }
    }
    if let Some(auth) = headers.get("authorization") {
        if let Some(bearer) = auth
            .trim()
            .strip_prefix("Bearer ")
            .or_else(|| auth.trim().strip_prefix("bearer "))
        {
            if constant_time_eq(bearer.trim().as_bytes(), expected.as_bytes()) {
                return true;
            }
        }
    }
    false
}

fn write_http_response(
    stream: &mut TcpStream,
    status: u16,
    reason: &str,
    content_type: &str,
    body: &[u8],
    protocol_version: Option<&str>,
) {
    let mut head = format!(
        "HTTP/1.1 {status} {reason}\r\n\
         Content-Type: {content_type}\r\n\
         Content-Length: {}\r\n\
         Cache-Control: no-store\r\n\
         X-Content-Type-Options: nosniff\r\n\
         Connection: close\r\n",
        body.len()
    );
    if let Some(pv) = protocol_version {
        head.push_str(&format!("MCP-Protocol-Version: {pv}\r\n"));
    }
    head.push_str("\r\n");
    let _ = stream.write_all(head.as_bytes());
    if !body.is_empty() {
        let _ = stream.write_all(body);
    }
    let _ = stream.flush();
}

pub fn handle_http_connection<F>(
    mut stream: TcpStream,
    bound_port: u16,
    expected_token: Option<&str>,
    mut dispatch_jsonrpc: F,
) where
    F: FnMut(&Value) -> Option<Value>,
{
    let _ = stream.set_read_timeout(Some(HEADER_READ_TIMEOUT));
    let _ = stream.set_write_timeout(Some(BODY_READ_TIMEOUT));

    let mut reader = BufReader::new(match stream.try_clone() {
        Ok(s) => s,
        Err(_) => return,
    });

    let req_line = match read_line_capped(&mut reader, MAX_REQUEST_LINE_BYTES) {
        Ok(Some(line)) => line,
        Ok(None) | Err(LineReadError::Io) => return,
        Err(LineReadError::TooLong) => {
            write_http_response(
                &mut stream,
                414,
                "URI Too Long",
                "application/json; charset=utf-8",
                br#"{"error":"request line too long"}"#,
                None,
            );
            return;
        }
        Err(LineReadError::InvalidUtf8) => {
            write_http_response(
                &mut stream,
                400,
                "Bad Request",
                "application/json; charset=utf-8",
                br#"{"error":"invalid utf-8 in request line"}"#,
                None,
            );
            return;
        }
    };
    let parts: Vec<&str> = req_line.trim_end().split_whitespace().collect();
    if parts.len() < 2 {
        write_http_response(
            &mut stream,
            400,
            "Bad Request",
            "application/json; charset=utf-8",
            br#"{"error":"invalid request line"}"#,
            None,
        );
        return;
    }
    let method = parts[0];
    let path = parts[1].split('?').next().unwrap_or("/");

    let mut headers: HashMap<String, String> = HashMap::new();
    let mut header_terminator_seen = false;
    for _ in 0..MAX_HEADER_LINES {
        match read_line_capped(&mut reader, MAX_HEADER_LINE_BYTES) {
            Ok(None) | Err(LineReadError::Io) => break,
            Err(LineReadError::TooLong) => {
                write_http_response(
                    &mut stream,
                    431,
                    "Request Header Fields Too Large",
                    "application/json; charset=utf-8",
                    br#"{"error":"header line too long"}"#,
                    None,
                );
                return;
            }
            Err(LineReadError::InvalidUtf8) => {
                write_http_response(
                    &mut stream,
                    400,
                    "Bad Request",
                    "application/json; charset=utf-8",
                    br#"{"error":"invalid utf-8 in header"}"#,
                    None,
                );
                return;
            }
            Ok(Some(line)) => {
                let t = line.trim_end_matches(['\r', '\n']);
                if t.is_empty() {
                    header_terminator_seen = true;
                    break;
                }
                if let Some((k, v)) = t.split_once(':') {
                    headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_string());
                }
            }
        }
    }
    if !header_terminator_seen && headers.len() >= MAX_HEADER_LINES {
        write_http_response(
            &mut stream,
            431,
            "Request Header Fields Too Large",
            "application/json; charset=utf-8",
            br#"{"error":"too many headers"}"#,
            None,
        );
        return;
    }

    // 1. Strict Host whitelist (reject missing/empty or non-loopback)
    if !http_host_allowed(headers.get("host").map(String::as_str)) {
        write_http_response(
            &mut stream,
            403,
            "Forbidden",
            "application/json; charset=utf-8",
            br#"{"error":"forbidden: Host must be 127.0.0.1 / localhost / [::1]"}"#,
            None,
        );
        return;
    }

    // 2. Strict Origin + Sec-Fetch-Site guard (zero CORS headers)
    if !http_origin_allowed(
        headers.get("origin").map(String::as_str),
        headers.get("sec-fetch-site").map(String::as_str),
        bound_port,
    ) {
        write_http_response(
            &mut stream,
            403,
            "Forbidden",
            "application/json; charset=utf-8",
            br#"{"error":"forbidden: cross-origin request rejected"}"#,
            None,
        );
        return;
    }

    // 3. Optional X-Trove-Token / Bearer authentication
    if !token_authorized(&headers, expected_token) {
        write_http_response(
            &mut stream,
            401,
            "Unauthorized",
            "application/json; charset=utf-8",
            br#"{"error":"unauthorized: invalid or missing X-Trove-Token"}"#,
            None,
        );
        return;
    }

    // Headers passed auth/origin checks: allow longer read timeout for request body.
    let _ = stream.set_read_timeout(Some(BODY_READ_TIMEOUT));
    let _ = reader.get_ref().set_read_timeout(Some(BODY_READ_TIMEOUT));

    // Read body if Content-Length specified
    let content_len: usize = headers
        .get("content-length")
        .and_then(|s| s.parse::<usize>().ok())
        .unwrap_or(0);
    if content_len > MAX_HTTP_BODY_BYTES {
        write_http_response(
            &mut stream,
            413,
            "Payload Too Large",
            "application/json; charset=utf-8",
            br#"{"error":"request body too large"}"#,
            None,
        );
        return;
    }
    let mut body = vec![0u8; content_len];
    if content_len > 0 && reader.read_exact(&mut body).is_err() {
        write_http_response(
            &mut stream,
            400,
            "Bad Request",
            "application/json; charset=utf-8",
            br#"{"error":"incomplete request body"}"#,
            None,
        );
        return;
    }

    match (method, path) {
        ("GET", "/health") => {
            let payload = json!({"status": "ok", "transport": "streamable-http", "server": "trove-mcp"});
            let bytes = serde_json::to_vec(&payload).unwrap_or_else(|_| b"{}".to_vec());
            write_http_response(
                &mut stream,
                200,
                "OK",
                "application/json; charset=utf-8",
                &bytes,
                Some("2025-03-26"),
            );
        }
        ("DELETE", "/mcp") | ("DELETE", "/") => {
            write_http_response(
                &mut stream,
                200,
                "OK",
                "application/json; charset=utf-8",
                br#"{"closed":true}"#,
                Some("2025-03-26"),
            );
        }
        ("POST", "/mcp") | ("POST", "/") => {
            let parsed: Value = match serde_json::from_slice(&body) {
                Ok(v) => v,
                Err(e) => {
                    let err = json!({
                        "jsonrpc": "2.0",
                        "id": Value::Null,
                        "error": {"code": -32700, "message": format!("JSON 解析失败：{e}")}
                    });
                    let bytes = serde_json::to_vec(&err).unwrap();
                    write_http_response(
                        &mut stream,
                        400,
                        "Bad Request",
                        "application/json; charset=utf-8",
                        &bytes,
                        Some("2025-03-26"),
                    );
                    return;
                }
            };
            if let Some(arr) = parsed.as_array() {
                let mut responses = Vec::new();
                for item in arr {
                    if let Some(resp) = dispatch_jsonrpc(item) {
                        responses.push(resp);
                    }
                }
                if responses.is_empty() {
                    write_http_response(
                        &mut stream,
                        202,
                        "Accepted",
                        "application/json; charset=utf-8",
                        b"",
                        Some("2025-03-26"),
                    );
                } else {
                    let bytes = serde_json::to_vec(&Value::Array(responses)).unwrap();
                    write_http_response(
                        &mut stream,
                        200,
                        "OK",
                        "application/json; charset=utf-8",
                        &bytes,
                        Some("2025-03-26"),
                    );
                }
            } else {
                match dispatch_jsonrpc(&parsed) {
                    Some(resp) => {
                        let pv = resp
                            .get("result")
                            .and_then(|r| r.get("protocolVersion"))
                            .and_then(|v| v.as_str())
                            .unwrap_or("2025-03-26")
                            .to_string();
                        let bytes = serde_json::to_vec(&resp).unwrap();
                        write_http_response(
                            &mut stream,
                            200,
                            "OK",
                            "application/json; charset=utf-8",
                            &bytes,
                            Some(&pv),
                        );
                    }
                    None => {
                        write_http_response(
                            &mut stream,
                            202,
                            "Accepted",
                            "application/json; charset=utf-8",
                            b"",
                            Some("2025-03-26"),
                        );
                    }
                }
            }
        }
        _ => {
            write_http_response(
                &mut stream,
                404,
                "Not Found",
                "application/json; charset=utf-8",
                br#"{"error":"not found; use POST /mcp or GET /health"}"#,
                None,
            );
        }
    }
}

/// Dispatch an accepted `TcpStream` onto a bounded worker slot (`MAX_HTTP_CONCURRENT_CONNS`),
/// returning `503 Service Unavailable` immediately when all slots are busy so slow/stalled
/// clients never block the accept loop or exhaust threads.
pub fn spawn_http_connection_bounded<F>(
    mut stream: TcpStream,
    bound_port: u16,
    expected_token: Option<Arc<str>>,
    active_slots: &Arc<AtomicUsize>,
    dispatcher: &Arc<Mutex<F>>,
) where
    F: FnMut(&Value) -> Option<Value> + Send + 'static,
{
    let Some(slot_guard) = ActiveSlotGuard::try_acquire(active_slots, MAX_HTTP_CONCURRENT_CONNS)
    else {
        let _ = stream.set_write_timeout(Some(Duration::from_secs(2)));
        write_http_response(
            &mut stream,
            503,
            "Service Unavailable",
            "application/json; charset=utf-8",
            br#"{"error":"server busy: too many concurrent connections"}"#,
            None,
        );
        return;
    };
    let disp = Arc::clone(dispatcher);
    let spawn_res = thread::Builder::new()
        .name("trove-mcp-http".into())
        .spawn(move || {
            let _guard = slot_guard;
            handle_http_connection(stream, bound_port, expected_token.as_deref(), |msg| {
                let mut f = disp.lock().unwrap_or_else(|e| e.into_inner());
                (*f)(msg)
            });
        });
    if spawn_res.is_err() {
        // `slot_guard` already dropped if move didn't happen or inside thread failure.
    }
}

pub fn serve_streamable_http<F>(
    bind_raw: &str,
    expected_token: Option<&str>,
    dispatch_jsonrpc: F,
) -> Result<(), String>
where
    F: FnMut(&Value) -> Option<Value> + Send + 'static,
{
    let addr = parse_loopback_bind(bind_raw)?;
    let listener = TcpListener::bind(addr)
        .map_err(|e| format!("无法绑定 --http {addr}：{e}"))?;
    let bound_port = listener.local_addr().map(|a| a.port()).unwrap_or(addr.port());
    eprintln!(
        "[mcp] Streamable HTTP 监听 http://{}:{}/mcp（{}）",
        addr.ip(),
        bound_port,
        if expected_token.is_some() {
            "X-Trove-Token 已启用"
        } else {
            "本机回环鉴权"
        }
    );
    let token_arc: Option<Arc<str>> = expected_token.map(Arc::from);
    let active_slots = Arc::new(AtomicUsize::new(0));
    let dispatcher = Arc::new(Mutex::new(dispatch_jsonrpc));
    for stream in listener.incoming().flatten() {
        spawn_http_connection_bounded(
            stream,
            bound_port,
            token_arc.clone(),
            &active_slots,
            &dispatcher,
        );
    }
    Ok(())
}
