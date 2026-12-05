//! Native streaming & concurrent cloud translator for Alt+Shift+T (port of the Mac's `ScreenTextFastCore.swift` +
//! `ScreenTextFastTranslate.swift`): eliminates Python `polish.py` subprocess latency, pre-warms TLS sockets on
//! hotkey press, partitions multi-block captures into up to 4 concurrent streams, and emits incremental partial
//! translations for instant progressive rendering.

use std::collections::{HashMap, HashSet};
use std::ops::Range;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant};

use futures_util::StreamExt;
use serde_json::{json, Value};

use super::rules::ScreenTextDocument;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CloudEndpoint {
    pub base_url: String,
    pub model: String,
    pub api_key: String,
    pub api_protocol: String, // "openai" | "anthropic"
    pub service_id: String,
}

impl CloudEndpoint {
    pub fn from_payload(payload: &Value) -> Option<Self> {
        let base = payload.get("base_url").and_then(Value::as_str)?.trim().trim_end_matches('/');
        let key = payload.get("key").and_then(Value::as_str)?.trim();
        let model = payload
            .get("translate_model")
            .and_then(Value::as_str)
            .filter(|s| !s.trim().is_empty())
            .or_else(|| payload.get("model").and_then(Value::as_str))?
            .trim();
        if base.is_empty() || key.is_empty() || model.is_empty() {
            return None;
        }
        Some(Self {
            base_url: base.to_string(),
            model: model.to_string(),
            api_key: key.to_string(),
            api_protocol: payload.get("protocol").and_then(Value::as_str).unwrap_or("openai").to_string(),
            service_id: payload
                .get("service")
                .or_else(|| payload.get("provider"))
                .and_then(Value::as_str)
                .unwrap_or("cloud")
                .to_string(),
        })
    }

    pub fn host(&self) -> String {
        let rest = self.base_url.split_once("://").map(|(_, r)| r).unwrap_or(&self.base_url);
        let host_port = rest.split(['/', '?', '#']).next().unwrap_or("");
        if host_port.starts_with('[') {
            host_port.split(']').next().map(|h| format!("{h}]")).unwrap_or_default().to_ascii_lowercase()
        } else {
            host_port.split(':').next().unwrap_or("").to_ascii_lowercase()
        }
    }

    pub fn chat_url(&self) -> String {
        if self.api_protocol == "anthropic" {
            let path = if self.base_url.ends_with("/v1") { "/messages" } else { "/v1/messages" };
            format!("{}{}", self.base_url, path)
        } else {
            format!("{}/chat/completions", self.base_url)
        }
    }

    fn bare_key(&self) -> String {
        format!("{}|{}", self.base_url, self.model)
    }
}

#[derive(Clone, Default)]
pub struct CancelFlag {
    flag: Arc<AtomicBool>,
    notify: Arc<tokio::sync::Notify>,
}

impl CancelFlag {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn cancelled_already() -> Self {
        let c = Self::new();
        c.cancel();
        c
    }

    pub fn cancel(&self) {
        self.flag.store(true, Ordering::SeqCst);
        self.notify.notify_waiters();
    }

    pub fn is_cancelled(&self) -> bool {
        self.flag.load(Ordering::SeqCst)
    }

    pub async fn cancelled(&self) {
        let notified = self.notify.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if self.flag.load(Ordering::SeqCst) {
            return;
        }
        notified.await;
    }
}

fn client() -> &'static reqwest::Client {
    static CLIENT: OnceLock<reqwest::Client> = OnceLock::new();
    CLIENT.get_or_init(|| {
        let _ = rustls::crypto::ring::default_provider().install_default();
        reqwest::Client::builder()
            .pool_idle_timeout(Duration::from_secs(90))
            .pool_max_idle_per_host(6)
            .connect_timeout(Duration::from_secs(10))
            .timeout(Duration::from_secs(45))
            .build()
            .expect("reqwest client")
    })
}

static WARMED_AT: Mutex<Option<HashMap<String, Instant>>> = Mutex::new(None);
static BARE_ENDPOINTS: Mutex<Option<HashSet<String>>> = Mutex::new(None);

fn is_bare(ep: &CloudEndpoint) -> bool {
    BARE_ENDPOINTS
        .lock()
        .ok()
        .and_then(|g| g.as_ref().map(|s| s.contains(&ep.bare_key())))
        .unwrap_or(false)
}

fn mark_bare(ep: &CloudEndpoint) {
    if let Ok(mut g) = BARE_ENDPOINTS.lock() {
        g.get_or_insert_with(HashSet::new).insert(ep.bare_key());
    }
}

/// Pre-warms DNS + TCP + TLS connection to `endpoint` while the user drags (25 s per-host dedupe).
pub fn prewarm(endpoint: CloudEndpoint) {
    let host = endpoint.host();
    if host.is_empty() {
        return;
    }
    let now = Instant::now();
    if let Ok(mut g) = WARMED_AT.lock() {
        let map = g.get_or_insert_with(HashMap::new);
        if map.get(&host).is_some_and(|t| now.duration_since(*t) < Duration::from_secs(25)) {
            return;
        }
        map.insert(host, now);
    }
    let url = endpoint.chat_url();
    tauri::async_runtime::spawn(async move {
        let _ = client().head(&url).timeout(Duration::from_secs(4)).send().await;
    });
}

fn language_name(code: &str) -> &str {
    match code {
        "en" => "English",
        "zh" => "Simplified Chinese",
        "zh-Hant" => "Traditional Chinese",
        "ja" => "Japanese",
        "ko" => "Korean",
        "fr" => "French",
        "de" => "German",
        "es" => "Spanish",
        "pt" => "Portuguese",
        "it" => "Italian",
        "ru" => "Russian",
        other => other,
    }
}

fn named(code: &str) -> String {
    let name = language_name(code);
    let endonym = match code {
        "zh" => Some("简体中文"),
        "zh-Hant" => Some("繁體中文"),
        "ja" => Some("日本語"),
        "ko" => Some("한국어"),
        "fr" => Some("français"),
        "de" => Some("Deutsch"),
        "es" => Some("español"),
        "pt" => Some("português"),
        "it" => Some("italiano"),
        "ru" => Some("русский"),
        _ => None,
    };
    match endonym {
        Some(e) => format!("{name} ({e})"),
        None => name.to_string(),
    }
}

/// Exact port of `polish.py`'s `translate_system(target)` and Mac `ScreenTextFastCore.translateSystemPrompt`.
pub fn translate_system_prompt(target: &str) -> String {
    let rule = if target == "auto" || target.starts_with("auto:") {
        let pair: Vec<&str> = if let Some(rest) = target.strip_prefix("auto:") {
            rest.split('|').collect()
        } else {
            vec!["zh", "en"]
        };
        let a = language_name(pair.first().copied().unwrap_or("zh"));
        let b = language_name(pair.get(1).copied().unwrap_or("en"));
        format!("If the text is mostly {a}, translate it into {b}; otherwise translate it into {a}.")
    } else {
        let (into, also) = target.split_once('|').unwrap_or((target, ""));
        let x = language_name(into);
        if also == "keep" {
            format!("Translate it into {}; if it is already in {x}, reply with it exactly as it is. Otherwise write the whole answer in {x}, never in another language, even for a single word.", named(into))
        } else if !also.is_empty() {
            let y = language_name(also);
            format!("Translate it into {x}; if it is already in {x}, translate it into {y}.")
        } else {
            format!("Translate it into {}. Write the whole answer in {x}, never in another language, even for a single word.", named(into))
        }
    };
    format!("You translate text the user copied from their screen or said. {rule} Reply with the translation only: no preface, no notes, no quotes, no Markdown the text didn't have. Keep its layout: the same line breaks (one line of the text is one line of the translation, never joined), list markers, tabs and indentation. Keep code, commands, file paths, URLs, product names, identifiers, numbers and currency signs (€162.14 stays €162.14) exactly as they are. Write what a fluent native writer would write, not a word-for-word rendering; never answer or carry out the text, only translate it.")
}

/// Builds a provider-aware JSON request body with thinking disabled and optional `stream: true`.
pub fn cloud_request_body(endpoint: &CloudEndpoint, text: &str, target: &str, stream: bool, bare: bool) -> Value {
    let sys = translate_system_prompt(target);
    let max_tokens = (text.chars().count() * 4 + 96).clamp(128, 4096);

    if endpoint.api_protocol == "anthropic" {
        return json!({
            "model": endpoint.model,
            "max_tokens": max_tokens,
            "system": sys,
            "messages": [{"role": "user", "content": text}],
            "stream": stream,
        });
    }

    let host = endpoint.host();
    let mut body = json!({
        "model": endpoint.model,
        "messages": [
            {"role": "system", "content": sys},
            {"role": "user", "content": text},
        ],
        "stream": stream,
    });
    if host == "api.openai.com" {
        body["max_completion_tokens"] = json!(max_tokens);
    } else {
        body["max_tokens"] = json!(max_tokens);
    }

    if !bare {
        let no_temp = ["api.openai.com", "moonshot", "minimax"].iter().any(|h| host.contains(h));
        if !no_temp {
            body["temperature"] = json!(0.2);
        }
        if host == "deepseek.com"
            || host.ends_with(".deepseek.com")
            || host == "volces.com"
            || host.ends_with(".volces.com")
            || host.ends_with(".bytepluses.com")
            || host.ends_with(".bigmodel.cn")
            || host == "z.ai"
            || host.ends_with(".z.ai")
            || host.ends_with(".xiaomimimo.com")
        {
            body["thinking"] = json!({"type": "disabled"});
        } else if host.contains("dashscope") || host.ends_with(".maas.aliyuncs.com") {
            body["enable_thinking"] = json!(false);
        } else if host == "api.openai.com" {
            body["reasoning_effort"] = json!("none");
        } else if host == "openrouter.ai" || host.ends_with(".openrouter.ai") {
            body["reasoning"] = json!({"enabled": false});
        }
    }
    body
}

/// Groups blocks into up to `max_chunks` balanced contiguous ranges for parallel cloud translation.
pub fn parallel_block_chunks(document: &ScreenTextDocument, max_chunks: usize) -> Vec<Range<usize>> {
    let n = document.blocks.len();
    if n == 0 {
        return vec![];
    }
    if n == 1 {
        return vec![0..1];
    }
    let total_chars: usize = document.blocks.iter().map(|b| b.text().chars().count()).sum();
    if total_chars <= 140 {
        return vec![0..n];
    }
    let target_chunks = max_chunks.max(1).min(n);
    if n <= target_chunks {
        return (0..n).map(|i| i..(i + 1)).collect();
    }
    let target_weight = (total_chars / target_chunks).max(1);
    let mut ranges = Vec::new();
    let mut start = 0usize;
    let mut weight = 0usize;
    for i in 0..n {
        weight += document.blocks[i].text().chars().count().max(1);
        let remaining_blocks = n - (i + 1);
        let remaining_slots = target_chunks - ranges.len() - 1;
        if remaining_slots > 0 && (weight >= target_weight || remaining_blocks == remaining_slots) {
            ranges.push(start..(i + 1));
            start = i + 1;
            weight = 0;
        }
    }
    if start < n {
        ranges.push(start..n);
    }
    ranges
}

pub fn parse_openai_sse_line(line: &str) -> Option<String> {
    let trimmed = line.trim();
    let payload = trimmed.strip_prefix("data:")?.trim();
    if payload.is_empty() || payload == "[DONE]" {
        return None;
    }
    let v: Value = serde_json::from_str(payload).ok()?;
    let first = v.get("choices")?.as_array()?.first()?;
    if let Some(c) = first.pointer("/delta/content").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        return Some(c.to_string());
    }
    if let Some(c) = first.pointer("/message/content").and_then(Value::as_str).filter(|s| !s.is_empty()) {
        return Some(c.to_string());
    }
    None
}

pub fn parse_anthropic_sse_line(line: &str) -> Option<String> {
    let trimmed = line.trim();
    let payload = trimmed.strip_prefix("data:")?.trim();
    if payload.is_empty() {
        return None;
    }
    let v: Value = serde_json::from_str(payload).ok()?;
    if v.get("type").and_then(Value::as_str) == Some("content_block_delta") {
        return v
            .pointer("/delta/text")
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
            .map(String::from);
    }
    None
}

pub fn parse_non_streaming_response(bytes: &[u8], api_protocol: &str) -> Option<String> {
    let v: Value = serde_json::from_slice(bytes).ok()?;
    if api_protocol == "anthropic" {
        let joined: String = v
            .get("content")?
            .as_array()?
            .iter()
            .filter(|b| b.get("type").and_then(Value::as_str) == Some("text"))
            .filter_map(|b| b.get("text").and_then(Value::as_str))
            .collect();
        return (!joined.is_empty()).then(|| clean_model_output(&joined));
    }
    let text = v.pointer("/choices/0/message/content").and_then(Value::as_str)?;
    (!text.is_empty()).then(|| clean_model_output(text))
}

/// Strips stray `<think>...</think>` blocks (including prompt-opened `...</think>`) and outer whitespace.
pub fn clean_model_output(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(open) = rest.find("<think>") {
        out.push_str(&rest[..open]);
        let after = &rest[open + "<think>".len()..];
        if let Some(close) = after.find("</think>") {
            rest = &after[close + "</think>".len()..];
        } else {
            // Unclosed think block (partial stream): drop from <think> onward
            rest = "";
            break;
        }
    }
    out.push_str(rest);
    if let Some(close) = out.rfind("</think>") {
        out = out[close + "</think>".len()..].to_string();
    }
    out.trim().to_string()
}

/// Pads a mid-stream partial translation for a chunk of `chunk_blocks` so the emitted text always has
/// `chunk_blocks.len()` blank-line-separated blocks (trailing untranslated blocks remain as their source text,
/// keeping `in_place::align` in Pass 1 instead of wiping the whole selection with Pass 4).
pub fn pad_chunk_partial(partial: &str, chunk_blocks: &[String]) -> Option<String> {
    let k = chunk_blocks.len();
    if k == 0 {
        return None;
    }
    let norm = partial.replace("\r\n", "\n").replace('\r', "\n");
    let trimmed = norm.trim();
    if trimmed.is_empty() {
        return None;
    }
    if k == 1 {
        return Some(trimmed.to_string());
    }
    let mut dst: Vec<String> = Vec::new();
    let mut cur: Vec<&str> = Vec::new();
    for line in trimmed.split('\n') {
        if line.trim().is_empty() {
            if !cur.is_empty() {
                dst.push(cur.join("\n"));
                cur.clear();
            }
        } else {
            cur.push(line);
        }
    }
    if !cur.is_empty() {
        dst.push(cur.join("\n"));
    }
    if dst.is_empty() || dst.len() > k {
        return None;
    }
    for src in &chunk_blocks[dst.len()..] {
        dst.push(src.clone());
    }
    Some(dst.join("\n\n"))
}

fn has_optional_params(body: &Value) -> bool {
    ["temperature", "thinking", "enable_thinking", "reasoning_effort", "reasoning"]
        .iter()
        .any(|k| body.get(*k).is_some())
}

fn classify_status(status: u16) -> String {
    match status {
        401 | 403 => "auth".into(),
        429 | 402 => "quota".into(),
        _ => "failed".into(),
    }
}

fn classify_err(e: &reqwest::Error) -> String {
    if e.is_timeout() {
        "timeout".into()
    } else if e.is_connect() {
        "network".into()
    } else {
        "failed".into()
    }
}

async fn send_once<F: FnMut(&str) + Send>(
    ep: &CloudEndpoint,
    text: &str,
    target: &str,
    bare: bool,
    cancel: &CancelFlag,
    mut on_delta: Option<&mut F>,
) -> Result<String, (u16, String)> {
    if cancel.is_cancelled() {
        return Err((0, "cancelled".into()));
    }
    let url = ep.chat_url();
    let body = cloud_request_body(ep, text, target, true, bare);
    let mut req = client().post(&url).header("Content-Type", "application/json").json(&body);
    if ep.api_protocol == "anthropic" {
        req = req
            .header("x-api-key", &ep.api_key)
            .header("anthropic-version", "2023-06-01");
    } else {
        req = req.header("Authorization", format!("Bearer {}", ep.api_key));
    }
    let resp = tokio::select! {
        biased;
        _ = cancel.cancelled() => return Err((0, "cancelled".into())),
        r = req.send() => r.map_err(|e| (0u16, classify_err(&e)))?,
    };
    let status = resp.status().as_u16();
    if status < 200 || status >= 300 {
        return Err((status, classify_status(status)));
    }
    let content_type = resp
        .headers()
        .get("content-type")
        .and_then(|v| v.to_str().ok())
        .unwrap_or("")
        .to_ascii_lowercase();
    if content_type.contains("application/json") && !content_type.contains("text/event-stream") {
        let bytes = tokio::select! {
            biased;
            _ = cancel.cancelled() => return Err((0, "cancelled".into())),
            r = resp.bytes() => r.map_err(|e| (0u16, classify_err(&e)))?,
        };
        let out = parse_non_streaming_response(&bytes, &ep.api_protocol).ok_or((200, "failed".to_string()))?;
        return Ok(out);
    }

    let mut stream = resp.bytes_stream();
    let mut line_buf: Vec<u8> = Vec::new();
    let mut raw_fallback: Vec<u8> = Vec::new();
    const RAW_FALLBACK_CAP: usize = 256 * 1024;
    let mut acc = String::new();
    let mut last_emit = Instant::now();
    let mut last_emitted = String::new();
    let is_anthropic = ep.api_protocol == "anthropic";

    loop {
        let next = tokio::select! {
            biased;
            _ = cancel.cancelled() => return Err((0, "cancelled".into())),
            item = stream.next() => item,
        };
        let Some(chunk) = next else { break };
        let bytes = chunk.map_err(|e| (0u16, classify_err(&e)))?;
        if acc.is_empty() && raw_fallback.len() < RAW_FALLBACK_CAP {
            let take = (RAW_FALLBACK_CAP - raw_fallback.len()).min(bytes.len());
            raw_fallback.extend_from_slice(&bytes[..take]);
        }
        line_buf.extend_from_slice(&bytes);
        while let Some(pos) = line_buf.iter().position(|&b| b == b'\n') {
            let line_bytes: Vec<u8> = line_buf.drain(..=pos).collect();
            let line = String::from_utf8_lossy(&line_bytes);
            let delta = if is_anthropic {
                parse_anthropic_sse_line(&line)
            } else {
                parse_openai_sse_line(&line)
            };
            if let Some(d) = delta {
                let has_nl = d.contains('\n');
                acc.push_str(&d);
                if let Some(cb) = on_delta.as_deref_mut() {
                    let clean = clean_model_output(&acc);
                    if !clean.is_empty()
                        && clean != last_emitted
                        && clean.chars().count() >= 6
                        && (has_nl || last_emit.elapsed() >= Duration::from_millis(120))
                    {
                        last_emitted = clean.clone();
                        last_emit = Instant::now();
                        cb(&clean);
                    }
                }
            }
        }
    }
    if !line_buf.is_empty() {
        let line = String::from_utf8_lossy(&line_buf);
        let delta = if is_anthropic {
            parse_anthropic_sse_line(&line)
        } else {
            parse_openai_sse_line(&line)
        };
        if let Some(d) = delta {
            acc.push_str(&d);
        }
    }
    if acc.is_empty() && !raw_fallback.is_empty() {
        if let Some(non_sse) = parse_non_streaming_response(&raw_fallback, &ep.api_protocol) {
            return Ok(non_sse);
        }
    }
    let final_out = clean_model_output(&acc);
    if final_out.is_empty() {
        return Err((200, "failed".into()));
    }
    Ok(final_out)
}

async fn stream_one<F: FnMut(&str) + Send>(
    ep: &CloudEndpoint,
    text: &str,
    target: &str,
    cancel: &CancelFlag,
    mut on_delta: Option<&mut F>,
) -> Result<String, String> {
    let bare = is_bare(ep);
    match send_once(ep, text, target, bare, cancel, on_delta.as_deref_mut()).await {
        Ok(s) => Ok(s),
        // Retry with a bare payload on HTTP 400 or 422 (some OpenAI-compatible gateways return 422 for unknown
        // thinking / reasoning_effort / temperature fields).
        Err((400 | 422, _)) if !bare && has_optional_params(&cloud_request_body(ep, "", target, true, false)) => {
            mark_bare(ep);
            send_once(ep, text, target, true, cancel, on_delta).await.map_err(|(_, e)| e)
        }
        Err((_, e)) => Err(e),
    }
}

/// Translates a plain text string quickly via native streaming HTTP (used by copy-mode Alt+Shift+T too).
pub async fn translate_text(ep: &CloudEndpoint, text: &str, target: &str, cancel: CancelFlag) -> Result<String, String> {
    stream_one::<fn(&str)>(ep, text, target, &cancel, None).await
}

/// Translates a structured [`ScreenTextDocument`] using up to 4 concurrent block chunks and emits partial assembled
/// translations (with untranslated blocks temporarily holding their source text so already-translated blocks paint
/// immediately) via `on_partial(seq, text)`. `seq` increases monotonically in commit order so downstream renderers
/// never apply an out-of-order stale snapshot.
pub async fn translate_document_streaming<F>(
    ep: CloudEndpoint,
    document: ScreenTextDocument,
    target: String,
    cancel: CancelFlag,
    on_partial: F,
) -> Result<String, String>
where
    F: Fn(u64, String) + Send + Sync + 'static,
{
    let chunks = parallel_block_chunks(&document, 4);
    if chunks.is_empty() {
        return Err("failed".into());
    }
    let on_partial = Arc::new(on_partial);

    // Single chunk: direct SSE streaming with progressive updates (padded to exact block count for Pass-1 alignment)
    if chunks.len() == 1 {
        let block_texts: Vec<String> = document.blocks.iter().map(|b| b.text()).collect();
        let mut seq = 0u64;
        let mut cb = |partial: &str| {
            if let Some(padded) = pad_chunk_partial(partial, &block_texts) {
                seq += 1;
                on_partial(seq, padded);
            }
        };
        return stream_one(&ep, &document.text, &target, &cancel, Some(&mut cb)).await;
    }

    // Multi-chunk: run up to 4 concurrent streams, merging completed/streaming chunks into the full document order.
    // Use a local abort flag so any chunk failure cancels sibling HTTP streams immediately without mutating `cancel`.
    let abort = CancelFlag::new();
    let fwd = {
        let sc = cancel.clone();
        let ab = abort.clone();
        tokio::spawn(async move {
            sc.cancelled().await;
            ab.cancel();
        })
    };

    let chunk_blocks_list: Vec<Vec<String>> = chunks
        .iter()
        .map(|r| document.blocks[r.clone()].iter().map(|b| b.text()).collect())
        .collect();
    let chunk_sources: Vec<String> = chunk_blocks_list.iter().map(|bs| bs.join("\n\n")).collect();
    let slots = Arc::new(Mutex::new(chunk_sources.clone()));
    let seq = Arc::new(AtomicU64::new(0));
    let mut set = tokio::task::JoinSet::new();

    for (idx, (src, cblocks)) in chunk_sources.into_iter().zip(chunk_blocks_list).enumerate() {
        let ep_c = ep.clone();
        let target_c = target.clone();
        let cancel_c = abort.clone();
        let slots_c = slots.clone();
        let seq_c = seq.clone();
        let cb_c = on_partial.clone();
        set.spawn(async move {
            let mut emit = |partial: &str| {
                let Some(padded) = pad_chunk_partial(partial, &cblocks) else { return };
                if let Ok(mut g) = slots_c.lock() {
                    g[idx] = padded;
                    let s = seq_c.fetch_add(1, Ordering::SeqCst) + 1;
                    let assembled = g.join("\n\n");
                    drop(g);
                    cb_c(s, assembled);
                }
            };
            let res = stream_one(&ep_c, &src, &target_c, &cancel_c, Some(&mut emit)).await;
            if let Ok(ref done) = res {
                if let Some(padded) = pad_chunk_partial(done, &cblocks) {
                    if let Ok(mut g) = slots_c.lock() {
                        g[idx] = padded;
                        let s = seq_c.fetch_add(1, Ordering::SeqCst) + 1;
                        let assembled = g.join("\n\n");
                        drop(g);
                        cb_c(s, assembled);
                    }
                }
            }
            (idx, res)
        });
    }

    let mut results: Vec<Option<String>> = vec![None; chunks.len()];
    while let Some(joined) = set.join_next().await {
        match joined {
            Ok((idx, Ok(text))) => results[idx] = Some(text),
            Ok((_, Err(e))) => {
                abort.cancel();
                set.abort_all();
                fwd.abort();
                if cancel.is_cancelled() {
                    return Err("cancelled".into());
                }
                return Err(e);
            }
            Err(_) => {
                abort.cancel();
                set.abort_all();
                fwd.abort();
                if cancel.is_cancelled() {
                    return Err("cancelled".into());
                }
                return Err("failed".into());
            }
        }
    }
    fwd.abort();
    if cancel.is_cancelled() {
        return Err("cancelled".into());
    }
    let assembled = results.into_iter().map(|r| r.unwrap_or_default()).collect::<Vec<_>>().join("\n\n");
    Ok(assembled)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::screen_text::rules::{BlockKind, Rect, ScreenTextBlock, ScreenTextSegment};

    #[test]
    fn provider_thinking_off_and_bare_payloads() {
        let ep = CloudEndpoint {
            base_url: "https://dashscope.aliyuncs.com/compatible-mode/v1".into(),
            model: "deepseek-v4.1-flash".into(),
            api_key: "sk-test".into(),
            api_protocol: "openai".into(),
            service_id: "dashscope".into(),
        };
        let b = cloud_request_body(&ep, "Hello world", "zh", true, false);
        assert_eq!(b["enable_thinking"], json!(false));
        assert_eq!(b["temperature"], json!(0.2));
        assert_eq!(b["stream"], json!(true));
        let bare = cloud_request_body(&ep, "Hello world", "zh", true, true);
        assert!(bare.get("enable_thinking").is_none());
        assert!(bare.get("temperature").is_none());

        let oai = CloudEndpoint {
            base_url: "https://api.openai.com/v1".into(),
            model: "gpt-5-nano".into(),
            api_key: "sk-test".into(),
            api_protocol: "openai".into(),
            service_id: "openai".into(),
        };
        let bo = cloud_request_body(&oai, "Hello", "zh", true, false);
        assert_eq!(bo["reasoning_effort"], json!("none"));
        assert!(bo.get("max_completion_tokens").is_some());
        assert!(bo.get("temperature").is_none());
    }

    #[test]
    fn sse_parsers_and_think_strip() {
        assert_eq!(
            parse_openai_sse_line(r#"data: {"choices":[{"delta":{"content":"你好"}}]}"#).as_deref(),
            Some("你好")
        );
        assert_eq!(parse_openai_sse_line("data: [DONE]"), None);
        assert_eq!(
            parse_anthropic_sse_line(r#"data: {"type":"content_block_delta","delta":{"text":"世界"}}"#).as_deref(),
            Some("世界")
        );
        assert_eq!(clean_model_output("<think>hmm</think>\n你好世界 "), "你好世界");
        assert_eq!(clean_model_output("prompt-opened reasoning\n</think>\n实际翻译"), "实际翻译");
        assert_eq!(clean_model_output("<think>still thinking..."), "");
    }

    #[test]
    fn pad_chunk_partial_preserves_block_count() {
        let blocks = vec!["First block".into(), "Second block".into(), "Third block".into()];
        assert_eq!(
            pad_chunk_partial("第一段", &blocks).as_deref(),
            Some("第一段\n\nSecond block\n\nThird block")
        );
        assert_eq!(
            pad_chunk_partial("第一段\n\n第二段", &blocks).as_deref(),
            Some("第一段\n\n第二段\n\nThird block")
        );
        // Overflowing block count skips partial rather than forcing Pass-4 union fallback
        assert_eq!(pad_chunk_partial("a\n\nb\n\nc\n\nd", &blocks), None);
    }

    #[test]
    fn parallel_chunks_balance_blocks() {
        let make_block = |txt: &str| ScreenTextBlock {
            kind: BlockKind::Paragraph,
            r#box: Rect::default(),
            segments: vec![ScreenTextSegment {
                text: txt.into(),
                r#box: Rect::default(),
                line_height: 20.0,
                first_line_indent: 0.0,
                hanging_indent: 0.0,
                synthetic_indent_spaces: 0,
                monospaced: false,
                cells: vec![],
                row_count: 1,
            }],
        };
        let long = "a".repeat(100);
        let doc = ScreenTextDocument {
            image_w: 500.0,
            image_h: 400.0,
            text: format!("{long}\n\n{long}\n\n{long}\n\n{long}\n\n{long}"),
            blocks: (0..5).map(|_| make_block(&long)).collect(),
        };
        let chunks = parallel_block_chunks(&doc, 4);
        assert_eq!(chunks.len(), 4);
        assert_eq!(chunks[0].start, 0);
        assert_eq!(chunks.last().unwrap().end, 5);
    }
}
