//! In-place screen translation overlay session controller (Windows & Linux, port of Mac `ScreenTextOverlay.swift`):
//!
//! Strict In-Place Isolation Contract:
//!  • NEVER writes to clipboard automatically (only on explicit Copy button click, which does not close the overlay).
//!  • NEVER pastes into the foreground app and NEVER opens TextCard.
//!  • NEVER saves to screen_text/history.rs.
//!  • NEVER auto-dismisses on a timer; stays open until Esc, outside click, × button, new capture, display change, or quit.

use std::collections::BTreeMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering::SeqCst};
use std::sync::{mpsc, Arc, Mutex};
use std::time::Duration;

use blurt_capture::overlay::{self, Kind, TranslateOverlay};
#[cfg(windows)]
use blurt_capture::CssRect;
use blurt_capture::Region;
use serde_json::{json, Value};
use tauri::{AppHandle, Emitter, EventId, Listener, WebviewWindow};
use tauri_plugin_global_shortcut::{GlobalShortcutExt, ShortcutState};

use super::direction;
use super::fast_translate::{self, CancelFlag, CloudEndpoint};
use super::grab::{write_bmp, Grab};
use super::in_place;
use super::rules::ScreenTextDocument;
use crate::dictation::keys::{self, OverlayKey};
use crate::dictation::{cloud, insert as ins};
use crate::{capture, paths};

static TOKEN: AtomicU64 = AtomicU64::new(0);
static SESSION: Mutex<Option<ActiveSession>> = Mutex::new(None);
static LAST_IN_PLACE: Mutex<Option<LastInPlace>> = Mutex::new(None);

#[derive(Clone)]
struct LastInPlace {
    region: Region,
    grab: Arc<Grab>,
    document: ScreenTextDocument,
}

struct ActiveSession {
    token: u64,
    cancel: CancelFlag,
    overlay: Option<TranslateOverlay<tauri::Wry>>,
    held_picker: Option<WebviewWindow>,
    ready_listener: Option<EventId>,
    action_listener: Option<EventId>,
    temp_bmp: Option<PathBuf>,
    full_text: String,
    got_partial: bool,
    got_final: bool,
    last_partial_seq: u64,
    is_ready: bool,
    pending_payload: Option<Value>,
    esc_shortcut: bool,
    #[cfg(windows)]
    mouse_stop: Option<Arc<AtomicBool>>,
    #[cfg(windows)]
    mouse_thread_id: Option<u32>,
}

#[cfg(windows)]
fn hook_active() -> bool {
    keys::is_running()
}

#[cfg(target_os = "linux")]
fn hook_active() -> bool {
    keys::mode() == "evdev"
}

fn temp_crop_path(token: u64) -> PathBuf {
    let dir = paths::blurt_home().join("run");
    let _ = std::fs::create_dir_all(&dir);
    dir.join(format!("translate-{}-{token}.bmp", std::process::id()))
}

/// Removes leftover `translate-*.bmp` files from previous runs once per process (leaving current PID's files intact
/// so concurrent instances do not delete each other's active crops, matching `capture/snap.rs::loupe_file`).
fn sweep_stale_crops_once() {
    static SWEPT: AtomicBool = AtomicBool::new(false);
    if SWEPT.swap(true, SeqCst) {
        return;
    }
    let dir = paths::blurt_home().join("run");
    let Ok(entries) = std::fs::read_dir(&dir) else { return };
    let mine = format!("translate-{}-", std::process::id());
    for entry in entries.flatten() {
        let name = entry.file_name();
        let Some(s) = name.to_str() else { continue };
        if s.starts_with("translate-") && s.ends_with(".bmp") && !s.starts_with(&mine) {
            let _ = std::fs::remove_file(entry.path());
        }
    }
}

fn destroy_session(app: &AppHandle, mut s: ActiveSession) {
    s.cancel.cancel();
    keys::OVERLAY_ACTIVE.store(false, SeqCst);
    keys::OVERLAY_PEEK_READY.store(false, SeqCst);
    keys::set_overlay_tx(None);
    if s.esc_shortcut {
        s.esc_shortcut = false;
        let _ = app.global_shortcut().unregister("Escape");
    }
    #[cfg(windows)]
    {
        if let Ok(mut g) = MOUSE_CTX.lock() {
            if g.as_ref().is_some_and(|c| c.token == s.token) {
                *g = None;
            }
        }
        if let Some(stop) = s.mouse_stop.take() {
            stop.store(true, SeqCst);
        }
        if let Some(tid) = s.mouse_thread_id.take() {
            stop_mouse_hook(tid);
        }
    }
    if let Some(id) = s.ready_listener.take() {
        app.unlisten(id);
    }
    if let Some(id) = s.action_listener.take() {
        app.unlisten(id);
    }
    if let Some(p) = s.held_picker.take() {
        let _ = p.destroy();
    }
    if let Some(ov) = s.overlay.take() {
        ov.close();
    }
    if let Some(bmp) = s.temp_bmp.take() {
        let _ = std::fs::remove_file(bmp);
    }
}

/// Closes any open in-place translation overlay cleanly and cancels in-flight requests.
pub fn close(app: &AppHandle) {
    TOKEN.fetch_add(1, SeqCst);
    let prev = SESSION.lock().unwrap().take();
    if let Some(s) = prev {
        destroy_session(app, s);
    }
}

fn close_if_token(app: &AppHandle, token: u64) {
    let prev = {
        let mut g = SESSION.lock().unwrap();
        if TOKEN.compare_exchange(token, token + 1, SeqCst, SeqCst).is_err() {
            return;
        }
        if g.as_ref().is_some_and(|s| s.token == token) {
            g.take()
        } else {
            None
        }
    };
    if let Some(s) = prev {
        destroy_session(app, s);
    }
}

/// Opens the loading overlay immediately over `region` (zero-flicker handoff from `held_picker`), then runs OCR and
/// streams the translation directly into the overlay.
pub fn start_from_pick<F>(
    app: AppHandle,
    region: Region,
    held_picker: Option<WebviewWindow>,
    grab: Arc<Grab>,
    ocr_fn: F,
) where
    F: FnOnce(&Grab, &CancelFlag) -> Result<ScreenTextDocument, String> + Send + 'static,
{
    *LAST_IN_PLACE.lock().unwrap() = None;
    let Some((token, cancel)) = open_loading(&app, region, held_picker, grab.clone()) else {
        super::flow::toast_in_place(&app, "capture.text.failed", json!({}), 4000, None);
        return;
    };
    std::thread::spawn(move || {
        let doc = match ocr_fn(&grab, &cancel) {
            Ok(d) => d,
            Err(e) => {
                if e == "cancelled" || cancel.is_cancelled() || TOKEN.load(SeqCst) != token {
                    return;
                }
                eprintln!("screen text in-place ocr: {e}");
                close_if_token(&app, token);
                super::flow::toast_in_place(&app, "capture.text.failed", json!({}), 4000, None);
                return;
            }
        };
        if cancel.is_cancelled() || TOKEN.load(SeqCst) != token {
            return;
        }
        if doc.text.trim().is_empty() || doc.blocks.is_empty() {
            close_if_token(&app, token);
            super::flow::toast_in_place(&app, "capture.text.none", json!({}), 3000, None);
            return;
        }
        run_translation(app, token, region, grab, doc);
    });
}

/// Retries the most recent failed in-place translation (from the island's "Try again" button). Returns true if handled.
pub fn retry(app: &AppHandle) -> bool {
    let Some(last) = LAST_IN_PLACE.lock().unwrap().clone() else {
        return false;
    };
    let app = app.clone();
    std::thread::spawn(move || {
        let Some((token, _)) = open_loading(&app, last.region, None, last.grab.clone()) else {
            return;
        };
        run_translation(app, token, last.region, last.grab, last.document);
    });
    true
}

/// Clears `LAST_IN_PLACE` when a copy-mode translation runs so the island's "Try again" retries the right mode.
pub fn clear_last() {
    *LAST_IN_PLACE.lock().unwrap() = None;
}

fn open_loading(
    app: &AppHandle,
    region: Region,
    held_picker: Option<WebviewWindow>,
    grab: Arc<Grab>,
) -> Option<(u64, CancelFlag)> {
    // Advance TOKEN and close any previous overlay before creating new state (never hold SESSION across destroy)
    let token = TOKEN.fetch_add(1, SeqCst) + 1;
    if let Some(prev) = SESSION.lock().unwrap().take() {
        destroy_session(app, prev);
    }
    sweep_stale_crops_once();
    let cancel = CancelFlag::new();
    let can_hook = hook_active();

    // Write cropped BMP to $BLURT_HOME/run/ (~1 ms, inside assetProtocol scope $HOME/.blurt/**) so the overlay shows
    // the exact frozen crop immediately on both Windows and Linux with zero stale-still issues.
    let bmp_path = temp_crop_path(token);
    let mut params = BTreeMap::new();
    let temp_bmp = if write_bmp(&bmp_path, &grab).is_ok() {
        params.insert("crop", overlay::file_src(&bmp_path));
        Some(bmp_path)
    } else {
        None
    };
    params.insert("grabW", grab.w.to_string());
    params.insert("grabH", grab.h.to_string());
    if !can_hook {
        // Linux portal mode (no evdev) or dictation hook disabled: bare Alt cannot be observed and Esc may not arrive
        // through a low-level hook, so hide the Alt-peek promise and offer a clickable cancel button while loading.
        params.insert("peek", "0".into());
        params.insert("cancel", "1".into());
    }

    let has_picker = held_picker.is_some();

    // Pre-install ActiveSession BEFORE registering listeners or opening the WebView so early READY, Esc, action,
    // or display-change events can never observe an empty SESSION and drop pending patches or leak an orphan window.
    *SESSION.lock().unwrap() = Some(ActiveSession {
        token,
        cancel: cancel.clone(),
        overlay: None,
        held_picker,
        ready_listener: None,
        action_listener: None,
        temp_bmp,
        full_text: String::new(),
        got_partial: false,
        got_final: false,
        last_partial_seq: 0,
        is_ready: false,
        pending_payload: None,
        esc_shortcut: false,
        #[cfg(windows)]
        mouse_stop: None,
        #[cfg(windows)]
        mouse_thread_id: None,
    });

    // Register READY and ACTION listeners BEFORE opening the WebView window (zero race with early READY)
    let label = Kind::Translate.label();
    let app_ready = app.clone();
    let ready_listener = overlay::listen_from(app, overlay::ev::READY, label, move |_| {
        let (picker, replay) = SESSION
            .lock()
            .ok()
            .and_then(|mut g| {
                let s = g.as_mut().filter(|s| s.token == token)?;
                s.is_ready = true;
                Some((s.held_picker.take(), s.pending_payload.clone()))
            })
            .unwrap_or((None, None));
        if let Some(p) = picker {
            let _ = p.destroy();
        }
        if let Some(payload) = replay {
            let _ = app_ready.emit_to(Kind::Translate.label(), overlay::ev::TRANSLATE, payload);
        }
    });

    let app_act = app.clone();
    let action_listener = overlay::listen_from(app, overlay::ev::ACTION, label, move |v| {
        if TOKEN.load(SeqCst) != token {
            return;
        }
        match v["action"].as_str() {
            Some("translate.copy") => {
                // Explicit user click: copy full translated text to clipboard ONLY now; never close overlay.
                let text = SESSION
                    .lock()
                    .unwrap()
                    .as_ref()
                    .filter(|s| s.token == token)
                    .map(|s| s.full_text.clone())
                    .unwrap_or_default();
                if !text.is_empty() {
                    ins::set_text(&text);
                }
            }
            Some("translate.close") => close_if_token(&app_act, token),
            _ => {}
        }
    });

    {
        let mut g = SESSION.lock().unwrap();
        if let Some(s) = g.as_mut().filter(|s| s.token == token && TOKEN.load(SeqCst) == token) {
            s.ready_listener = Some(ready_listener);
            s.action_listener = Some(action_listener);
        } else {
            drop(g);
            app.unlisten(ready_listener);
            app.unlisten(action_listener);
            return None;
        }
    }

    let cfg = capture::overlay_config();
    let app_disp = app.clone();
    let ov = match overlay::open_translate(app, &cfg, region, params, move || {
        close_if_token(&app_disp, token);
    }) {
        Ok(o) => o,
        Err(e) => {
            eprintln!("screen text in-place open_translate: {e}");
            close_if_token(app, token);
            return None;
        }
    };

    #[cfg(windows)]
    let (hit_rects, origin, scale) = (ov.hit_rects(), ov.origin(), ov.scale());

    {
        let mut g = SESSION.lock().unwrap();
        if let Some(s) = g.as_mut().filter(|s| s.token == token && TOKEN.load(SeqCst) == token) {
            s.overlay = Some(ov);
        } else {
            drop(g);
            ov.close();
            return None;
        }
    }

    // 1500 ms safety fallback to destroy held picker if READY never arrives (destroy outside SESSION lock)
    if has_picker {
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_millis(1500));
            let picker = SESSION
                .lock()
                .ok()
                .and_then(|mut g| g.as_mut().filter(|s| s.token == token)?.held_picker.take());
            if let Some(p) = picker {
                let _ = p.destroy();
            }
        });
    }

    // Wire keyboard hook events (Esc dismiss + Alt hold-to-peek) while verified active under SESSION lock
    if can_hook {
        let (ktx, krx) = mpsc::channel::<OverlayKey>();
        {
            let g = SESSION.lock().unwrap();
            if !g.as_ref().is_some_and(|s| s.token == token) || TOKEN.load(SeqCst) != token {
                return None;
            }
            keys::set_overlay_tx(Some(ktx));
            keys::OVERLAY_ACTIVE.store(true, SeqCst);
            keys::OVERLAY_PEEK_READY.store(false, SeqCst);
        }
        let app_k = app.clone();
        std::thread::spawn(move || {
            while let Ok(ev) = krx.recv() {
                if TOKEN.load(SeqCst) != token {
                    break;
                }
                match ev {
                    OverlayKey::Escape => {
                        close_if_token(&app_k, token);
                        break;
                    }
                    OverlayKey::Peek(on) => {
                        let _ = app_k.emit_to(Kind::Translate.label(), overlay::ev::TRANSLATE, json!({"op": "peek", "on": on}));
                    }
                }
            }
        });
    } else {
        // Fallback when no low-level key hook is running (Linux portal mode or dictation hook disabled): best-effort
        // temporary Escape global shortcut matching TextCard, cleaned up in destroy_session.
        let registered = app
            .global_shortcut()
            .on_shortcut("Escape", move |app_sc, _sc, ev| {
                if ev.state == ShortcutState::Pressed {
                    close_if_token(app_sc, token);
                }
            })
            .is_ok();
        if registered {
            let mut g = SESSION.lock().unwrap();
            if let Some(s) = g.as_mut().filter(|s| s.token == token && TOKEN.load(SeqCst) == token) {
                s.esc_shortcut = true;
            } else {
                drop(g);
                let _ = app.global_shortcut().unregister("Escape");
                return None;
            }
        }
    }

    // Windows: lightweight WH_MOUSE_LL click-outside dismissal (never swallows the click)
    #[cfg(windows)]
    {
        let (mouse_stop, mouse_thread_id) = start_mouse_outside_hook(app.clone(), token, hit_rects, origin, scale);
        let mut g = SESSION.lock().unwrap();
        if let Some(s) = g.as_mut().filter(|s| s.token == token && TOKEN.load(SeqCst) == token) {
            s.mouse_stop = Some(mouse_stop);
            s.mouse_thread_id = mouse_thread_id;
        } else {
            drop(g);
            mouse_stop.store(true, SeqCst);
            if let Some(tid) = mouse_thread_id {
                stop_mouse_hook(tid);
            }
            if let Ok(mut mg) = MOUSE_CTX.lock() {
                if mg.as_ref().is_some_and(|c| c.token == token) {
                    *mg = None;
                }
            }
            return None;
        }
    }

    // 12 s patience timer ("Still translating…") while still in loading state with no partial patches yet
    {
        let app_wait = app.clone();
        std::thread::spawn(move || {
            std::thread::sleep(Duration::from_secs(12));
            let still_loading = SESSION
                .lock()
                .unwrap()
                .as_ref()
                .is_some_and(|s| s.token == token && !s.got_partial);
            if still_loading {
                let _ = app_wait.emit_to(Kind::Translate.label(), overlay::ev::TRANSLATE, json!({"op": "still_waiting"}));
            }
        });
    }

    Some((token, cancel))
}

fn run_translation(app: AppHandle, token: u64, region: Region, grab: Arc<Grab>, doc: ScreenTextDocument) {
    let text = doc.text.clone();
    let setting = crate::settings::read_config()
        .pointer("/record/screen_text/translate/target")
        .and_then(|v| v.as_str())
        .map(|t| if t == "zh-Hans" { "zh" } else { t })
        .filter(|t| !t.is_empty())
        .unwrap_or("auto")
        .to_owned();
    let detected = direction::language(&text);
    let target = match direction::plan(&setting, &detected, &direction::pair()) {
        direction::Plan::Already(lang) => {
            *LAST_IN_PLACE.lock().unwrap() = None;
            close_if_token(&app, token);
            super::flow::toast_in_place(
                &app,
                "capture.text.already_in_place",
                json!({"lang": super::flow::language_name(&lang)}),
                4000,
                None,
            );
            return;
        }
        direction::Plan::Send(t) => t,
    };

    let Some(c) = cloud::payload("translate").or_else(|| cloud::payload("polish")) else {
        close_if_token(&app, token);
        super::flow::toast_in_place(
            &app,
            "capture.text.translate_needs_model",
            json!({}),
            6000,
            Some(("text.settings", "capture.text.open_settings")),
        );
        return;
    };
    let Some(ep) = CloudEndpoint::from_payload(&c) else {
        close_if_token(&app, token);
        super::flow::toast_in_place(
            &app,
            "capture.text.translate_needs_model",
            json!({}),
            6000,
            Some(("text.settings", "capture.text.open_settings")),
        );
        return;
    };

    super::flow::clear_last_copy();

    let cancel = SESSION
        .lock()
        .unwrap()
        .as_ref()
        .filter(|s| s.token == token)
        .map(|s| s.cancel.clone())
        .unwrap_or_else(CancelFlag::cancelled_already);

    let app_p = app.clone();
    let doc_p = doc.clone();
    let grab_p = grab.clone();
    let target_final = target.clone();
    let src_trim = text.trim().to_string();
    let color_cache = Arc::new(Mutex::new(in_place::ColorCache::default()));
    let latest_partial_seq = Arc::new(AtomicU64::new(0));

    tauri::async_runtime::spawn(async move {
        let cache_p = color_cache.clone();
        let latest_p = latest_partial_seq.clone();
        let on_partial = move |seq: u64, partial_text: String| {
            if TOKEN.load(SeqCst) != token {
                return;
            }
            latest_p.fetch_max(seq, SeqCst);
            let app_b = app_p.clone();
            let doc_b = doc_p.clone();
            let grab_b = grab_p.clone();
            let cache_b = cache_p.clone();
            let latest_b = latest_p.clone();
            tauri::async_runtime::spawn_blocking(move || {
                // Coalesce superseded partial frames before doing any alignment/color work
                if TOKEN.load(SeqCst) != token || latest_b.load(SeqCst) > seq {
                    return;
                }
                push_patches(&app_b, token, &doc_b, &grab_b, &partial_text, true, Some(seq), &cache_b);
            });
        };
        let res = fast_translate::translate_document_streaming(ep, doc.clone(), target, cancel, on_partial).await;
        if TOKEN.load(SeqCst) != token {
            return;
        }
        match res {
            Ok(out) => {
                *LAST_IN_PLACE.lock().unwrap() = None;
                if let Some(lang) = target_final.strip_suffix("|keep").filter(|_| out.trim() == src_trim) {
                    close_if_token(&app, token);
                    super::flow::toast_in_place(
                        &app,
                        "capture.text.already_in_place",
                        json!({"lang": super::flow::language_name(lang)}),
                        4000,
                        None,
                    );
                    return;
                }
                let app_f = app.clone();
                let doc_f = doc.clone();
                let grab_f = grab.clone();
                let cache_f = color_cache.clone();
                let _ = tauri::async_runtime::spawn_blocking(move || {
                    push_patches(&app_f, token, &doc_f, &grab_f, &out, false, None, &cache_f);
                })
                .await;
            }
            Err(code) if code == "cancelled" => {}
            Err(code) => {
                let is_auth = code.contains("auth") || code.contains("key");
                if is_auth {
                    // Invalid API key won't succeed on retry: release grab RAM and offer Settings… (matches Mac).
                    *LAST_IN_PLACE.lock().unwrap() = None;
                    close_if_token(&app, token);
                    super::flow::toast_in_place(
                        &app,
                        "capture.text.translate_key_in_place",
                        json!({}),
                        8000,
                        Some(("text.settings", "capture.text.open_settings")),
                    );
                    return;
                }
                // Only retain the BGRA grab for "Try again" when a retryable request actually failed.
                *LAST_IN_PLACE.lock().unwrap() = Some(LastInPlace {
                    region,
                    grab,
                    document: doc,
                });
                close_if_token(&app, token);
                let msg = match code.as_str() {
                    c if c.contains("rate") || c.contains("quota") => "capture.text.translate_quota_in_place",
                    c if c.contains("network") || c.contains("timeout") || c.contains("offline") => "capture.text.translate_offline_in_place",
                    _ => "capture.text.translate_failed_in_place",
                };
                super::flow::toast_in_place(&app, msg, json!({}), 6000, Some(("text.retry", "capture.text.try_again")));
            }
        }
    });
}

fn push_patches(
    app: &AppHandle,
    token: u64,
    doc: &ScreenTextDocument,
    grab: &Grab,
    translated: &str,
    partial: bool,
    seq: Option<u64>,
    color_cache: &Arc<Mutex<in_place::ColorCache>>,
) {
    if TOKEN.load(SeqCst) != token {
        return;
    }
    let aligned = in_place::align(doc, translated);
    let patches = {
        let mut cache = color_cache.lock().unwrap();
        in_place::build_patches_cached(&aligned, grab, &mut cache)
    };
    if patches.is_empty() {
        return;
    }
    // Skip Compare pairs & dominant surface during progressive partial frames (Compare mode is only enabled on final).
    let (pairs, surface) = if partial {
        (Vec::new(), Value::Null)
    } else {
        (
            in_place::bilingual_pairs(&aligned),
            serde_json::to_value(in_place::dominant_surface(&patches)).unwrap_or(Value::Null),
        )
    };

    let payload = json!({
        "op": "patches",
        "partial": partial,
        "patches": patches,
        "pairs": pairs,
        "surface": surface,
        "grabW": grab.w,
        "grabH": grab.h,
    });

    let emit_now = if let Ok(mut g) = SESSION.lock() {
        if TOKEN.load(SeqCst) != token {
            return;
        }
        let Some(s) = g.as_mut().filter(|s| s.token == token) else { return };
        if partial {
            if s.got_final {
                return;
            }
            if let Some(q) = seq {
                if q <= s.last_partial_seq {
                    return;
                }
                s.last_partial_seq = q;
            }
        } else {
            s.got_final = true;
            // Flip OVERLAY_PEEK_READY strictly inside SESSION lock while session & token are verified live so a
            // concurrent close/destroy_session can never leave OVERLAY_PEEK_READY stuck true after dismissal.
            if hook_active() {
                keys::OVERLAY_PEEK_READY.store(true, SeqCst);
            }
        }
        s.got_partial = true;
        s.full_text = translated.to_string();
        s.pending_payload = Some(payload.clone());
        s.is_ready
    } else {
        false
    };

    if emit_now {
        let _ = app.emit_to(Kind::Translate.label(), overlay::ev::TRANSLATE, payload);
    }
}

// ------------------------------------------------------------------ Windows click-outside WH_MOUSE_LL hook

#[cfg(windows)]
struct MouseHookCtx {
    app: AppHandle,
    token: u64,
    rects: Arc<Mutex<Vec<CssRect>>>,
    origin: (i32, i32),
    scale: f64,
}

#[cfg(windows)]
static MOUSE_CTX: Mutex<Option<MouseHookCtx>> = Mutex::new(None);

#[cfg(windows)]
fn start_mouse_outside_hook(
    app: AppHandle,
    token: u64,
    rects: Arc<Mutex<Vec<CssRect>>>,
    origin: (i32, i32),
    scale: f64,
) -> (Arc<AtomicBool>, Option<u32>) {
    let stop = Arc::new(AtomicBool::new(false));
    *MOUSE_CTX.lock().unwrap() = Some(MouseHookCtx { app, token, rects, origin, scale });
    let (tid_tx, tid_rx) = mpsc::channel::<Option<u32>>();
    let stop_t = stop.clone();
    std::thread::Builder::new()
        .name("translate-mouse".into())
        .spawn(move || unsafe {
            use windows::Win32::System::Threading::GetCurrentThreadId;
            use windows::Win32::UI::WindowsAndMessaging::{
                DispatchMessageW, GetMessageW, PeekMessageW, SetWindowsHookExW, TranslateMessage,
                UnhookWindowsHookEx, MSG, PM_NOREMOVE, WH_MOUSE_LL,
            };
            // Ensure this thread's Win32 message queue exists before publishing `tid` so PostThreadMessageW(WM_QUIT)
            // can never race against queue creation and fail with ERROR_INVALID_THREAD_ID.
            let mut msg = MSG::default();
            let _ = PeekMessageW(&mut msg, None, 0, 0, PM_NOREMOVE);
            let tid = GetCurrentThreadId();
            if stop_t.load(SeqCst) {
                let _ = tid_tx.send(None);
                return;
            }
            let Ok(hook) = SetWindowsHookExW(WH_MOUSE_LL, Some(mouse_hook_proc), None, 0) else {
                let _ = tid_tx.send(None);
                return;
            };
            let _ = tid_tx.send(Some(tid));
            while !stop_t.load(SeqCst) {
                let r = GetMessageW(&mut msg, None, 0, 0);
                if r.0 <= 0 {
                    break;
                }
                let _ = TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
            let _ = UnhookWindowsHookEx(hook);
        })
        .ok();
    let tid = tid_rx.recv_timeout(Duration::from_millis(500)).ok().flatten();
    (stop, tid)
}

#[cfg(windows)]
fn stop_mouse_hook(tid: u32) {
    unsafe {
        use windows::Win32::Foundation::{LPARAM, WPARAM};
        use windows::Win32::UI::WindowsAndMessaging::{PostThreadMessageW, WM_QUIT};
        let _ = PostThreadMessageW(tid, WM_QUIT, WPARAM(0), LPARAM(0));
    }
}

#[cfg(windows)]
unsafe extern "system" fn mouse_hook_proc(
    code: i32,
    wparam: windows::Win32::Foundation::WPARAM,
    lparam: windows::Win32::Foundation::LPARAM,
) -> windows::Win32::Foundation::LRESULT {
    use windows::Win32::UI::WindowsAndMessaging::{
        CallNextHookEx, MSLLHOOKSTRUCT, WM_LBUTTONDOWN, WM_MBUTTONDOWN, WM_RBUTTONDOWN,
    };
    if code >= 0 {
        let msg = wparam.0 as u32;
        if msg == WM_LBUTTONDOWN || msg == WM_RBUTTONDOWN || msg == WM_MBUTTONDOWN {
            let m = &*(lparam.0 as *const MSLLHOOKSTRUCT);
            let dismiss_target = MOUSE_CTX.lock().ok().and_then(|g| {
                let ctx = g.as_ref()?;
                if TOKEN.load(SeqCst) != ctx.token {
                    return None;
                }
                let cx = (m.pt.x - ctx.origin.0) as f64 / ctx.scale;
                let cy = (m.pt.y - ctx.origin.1) as f64 / ctx.scale;
                let inside = ctx
                    .rects
                    .lock()
                    .ok()?
                    .iter()
                    .any(|r| cx >= r.x && cx < r.x + r.w && cy >= r.y && cy < r.y + r.h);
                (!inside).then(|| (ctx.app.clone(), ctx.token))
            });
            if let Some((app, tok)) = dismiss_target {
                // Never block the hook callback or swallow the user's click
                std::thread::spawn(move || close_if_token(&app, tok));
            }
        }
    }
    CallNextHookEx(None, code, wparam, lparam)
}
