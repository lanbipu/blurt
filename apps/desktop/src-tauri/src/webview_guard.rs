//! WebView navigation confinement, WebView2 browser-chrome hardening, and custom load-failure recovery.
//!
//! On Windows, Tauri renders every window in Microsoft Edge WebView2. By default WebView2 enables its built-in
//! Edge error page (complete with Edge styling and "Microsoft Edge" branding) whenever a navigation fails or a
//! renderer process exits, and inherits system proxy / PAC rules that can hijack internal `http://tauri.localhost`
//! requests. This module prevents both:
//! 1. Every window passes identical `WEBVIEW2_ARGS` (including `--no-proxy-server`, since Blurt's webviews only load
//!    local Tauri assets and talk to Rust over IPC — all external network calls live in Rust/Python).
//! 2. `plugin()` confines every webview's top-level navigations to Blurt's own app origins (`on_navigation`) so a
//!    stray link or dropped `.url`/file can never navigate a Blurt window out to a broken external page.
//! 3. On Windows, `install()` turns off WebView2's built-in error page (`SetIsBuiltInErrorPageEnabled(false)`),
//!    browser accelerator keys, autofill/password popups, and (outside `"main"`) external drops and context menus.
//! 4. Failed navigations (`NavigationCompleted` with `!IsSuccess`, ignoring `OPERATION_CANCELED`) and renderer crashes
//!    (`ProcessFailed`) auto-retry once silently and then fall back cleanly:
//!    - App windows (`"main"`, `"viewer-*"`): render a self-contained Blurt-styled fallback page with a working
//!      "Try Again" button (wired back through WebMessageReceived) — zero Edge UI or branding.
//!    - Persistent overlay (`"blurt-island"`): retries briefly without ever painting an opaque error over the desktop.
//!    - Transient overlays (`picker`, `note`, `textcard`, `translate`, `rec-*`, `remote-banner`): log and close cleanly
//!      so a broken overlay never lingers over the user's screen.

use tauri::plugin::{Builder as PluginBuilder, TauriPlugin};
use tauri::{AppHandle, Manager, Url, Webview, Wry};

#[cfg(any(windows, test))]
use crate::l10n;

/// Message posted by the inline fallback HTML page (`about:blank`) when the user clicks Try Again.
const RETRY_MESSAGE: &str = "blurt-error-retry";

/// Classification of a Blurt webview for load-failure recovery.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum WindowRole {
    /// Normal desktop window with a chrome frame (`main`, `viewer-*`): shows Blurt's native fallback page on failure.
    AppWindow,
    /// Persistent full-work-area transparent overlay (`blurt-island`): retries transparently, never covers the screen.
    PersistentOverlay,
    /// Short-lived transparent overlay (`picker`, `note`, `textcard`, `translate`, `rec-*`, `remote-banner`):
    /// close cleanly on failure so nothing broken lingers over the desktop.
    TransientOverlay,
}

pub(crate) fn role_for_label(label: &str) -> WindowRole {
    if label == "main" || label.starts_with("viewer-") {
        WindowRole::AppWindow
    } else if label == blurt_capture::overlay::Kind::Island.label() {
        WindowRole::PersistentOverlay
    } else {
        WindowRole::TransientOverlay
    }
}

/// Only Blurt's own local app URLs (plus `about:blank` used by initial load and `NavigateToString`) may load inside
/// any Blurt webview. External links open in the user's browser via `tauri-plugin-opener`, never inside a webview.
pub(crate) fn is_allowed_app_url(url: &Url) -> bool {
    is_allowed_app_url_with_dev(url, cfg!(debug_assertions))
}

fn is_allowed_app_url_with_dev(url: &Url, allow_dev_localhost: bool) -> bool {
    if url.as_str() == "about:blank" {
        return true;
    }
    match url.scheme() {
        "tauri" => true,
        "http" | "https" => match url.host_str() {
            Some("tauri.localhost") => true,
            Some("localhost" | "127.0.0.1") if allow_dev_localhost => true,
            _ => false,
        },
        _ => false,
    }
}

/// True when `src` is a real reloadable Blurt app URL (never `about:blank` or an error page).
#[cfg(any(windows, test))]
fn is_reloadable_app_url(src: &str) -> bool {
    let Ok(url) = Url::parse(src) else { return false };
    url.as_str() != "about:blank" && is_allowed_app_url(&url)
}

/// Canonical fallback URL to reload if a window failed before recording any valid source URL.
#[cfg(any(windows, test))]
pub(crate) fn default_url_for(label: &str) -> String {
    let base = if cfg!(debug_assertions) {
        "http://localhost:1420/"
    } else if cfg!(windows) {
        "http://tauri.localhost/"
    } else {
        "tauri://localhost/"
    };
    if label == blurt_capture::overlay::Kind::Island.label() {
        format!("{base}overlays/island.html")
    } else {
        format!("{base}index.html")
    }
}

/// Built-in plugin registered on `tauri::Builder` so EVERY webview (main, viewers, and `blurt-capture` overlays)
/// gets navigation confinement and WebView2 hardening automatically on creation.
pub fn plugin() -> TauriPlugin<Wry> {
    PluginBuilder::new("blurt-webview-guard")
        .on_navigation(|wv, url| {
            let allow = is_allowed_app_url(url);
            if !allow {
                eprintln!("blurt: blocked non-app navigation in '{}': {}", wv.label(), url);
            }
            allow
        })
        .on_webview_ready(|wv| {
            install(&wv);
        })
        .build()
}

/// Apply WebView2 settings and error-page guards to `wv` (no-op on macOS / Linux).
/// Safe to call repeatedly (`setup`, `on_webview_ready`, `on_page_load`).
#[cfg(windows)]
pub fn install(wv: &Webview) {
    win::install(wv);
}

#[cfg(not(windows))]
pub fn install(_wv: &Webview) {}

/// Install the guard synchronously on the main window during `setup()` before the event loop pumps.
pub fn install_main(app: &AppHandle) {
    if let Some(w) = app.get_webview_window("main") {
        install(w.as_ref());
    }
}

/// Forget per-window attachment state when a window is destroyed so recreated overlays always re-attach.
#[cfg(windows)]
pub fn forget(label: &str) {
    win::forget(label);
}

#[cfg(not(windows))]
pub fn forget(_label: &str) {}

#[cfg(any(windows, test))]
fn escape_html(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        match ch {
            '&' => out.push_str("&amp;"),
            '<' => out.push_str("&lt;"),
            '>' => out.push_str("&gt;"),
            '"' => out.push_str("&quot;"),
            '\'' => out.push_str("&#39;"),
            _ => out.push(ch),
        }
    }
    out
}

/// Self-contained Blurt-styled HTML fallback page for app windows (`main`, `viewer-*`).
/// Zero external requests, zero Edge/browser wording, follows system light/dark mode and Blurt tokens.
#[cfg(any(windows, test))]
pub(crate) fn error_page_html() -> String {
    error_page_html_with(
        l10n::lang(),
        &l10n::t("webview.load_failed.title"),
        &l10n::t("webview.load_failed.detail"),
        &l10n::t("webview.load_failed.retry"),
    )
}

#[cfg(any(windows, test))]
fn error_page_html_with(lang: &str, title: &str, detail: &str, retry: &str) -> String {
    let lang = escape_html(lang);
    let title = escape_html(title);
    let detail = escape_html(detail);
    let retry = escape_html(retry);
    format!(
        r#"<!doctype html>
<html lang="{lang}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>{title}</title>
<style>
  :root {{
    color-scheme: light dark;
    --bg: #f7f6f3;
    --card: #ffffff;
    --ink: #1c1c1c;
    --mute: rgba(28, 28, 28, 0.64);
    --line: rgba(0, 0, 0, 0.08);
    --icon-bg: rgba(11, 115, 94, 0.10);
    --icon-fg: #0b735e;
    --btn-bg: linear-gradient(to bottom right, #028932 0%, #02866f 45%, #087eb3 100%);
    --btn-fg: #ffffff;
    --focus: #109478;
  }}
  @media (prefers-color-scheme: dark) {{
    :root {{
      --bg: #202020;
      --card: #2b2b2b;
      --ink: rgba(255, 255, 255, 0.92);
      --mute: rgba(255, 255, 255, 0.64);
      --line: rgba(255, 255, 255, 0.08);
      --icon-bg: rgba(97, 219, 189, 0.14);
      --icon-fg: #61dbbd;
      --btn-bg: #61dbbd;
      --btn-fg: #04261e;
      --focus: #61dbbd;
    }}
  }}
  * {{ box-sizing: border-box; }}
  html, body {{
    margin: 0;
    height: 100%;
    background: var(--bg);
    color: var(--ink);
    font-family: "Segoe UI Variable Text", "Segoe UI", "Microsoft YaHei UI", "Microsoft YaHei", system-ui, sans-serif;
    font-size: 14px;
    line-height: 1.5;
    -webkit-font-smoothing: antialiased;
    user-select: none;
  }}
  main {{
    min-height: 100%;
    display: flex;
    align-items: center;
    justify-content: center;
    padding: 32px;
  }}
  .card {{
    width: 100%;
    max-width: 380px;
    padding: 28px 28px 24px;
    border-radius: 12px;
    background: var(--card);
    border: 1px solid var(--line);
    text-align: center;
  }}
  .mark {{
    width: 44px;
    height: 44px;
    margin: 0 auto 16px;
    border-radius: 12px;
    background: var(--icon-bg);
    color: var(--icon-fg);
    display: flex;
    align-items: center;
    justify-content: center;
  }}
  h1 {{
    margin: 0 0 8px;
    font-size: 17px;
    font-weight: 600;
    line-height: 1.35;
    text-wrap: balance;
  }}
  p {{
    margin: 0 0 22px;
    font-size: 13.5px;
    color: var(--mute);
    text-wrap: balance;
  }}
  button {{
    appearance: none;
    border: 0;
    border-radius: 8px;
    padding: 8px 18px;
    min-height: 34px;
    font: inherit;
    font-weight: 500;
    background: var(--btn-bg);
    color: var(--btn-fg);
    cursor: pointer;
    transition: opacity 120ms ease;
  }}
  button:hover {{ opacity: 0.92; }}
  button:active {{ opacity: 0.84; }}
  button:focus-visible {{
    outline: 2px solid var(--focus);
    outline-offset: 2px;
  }}
</style>
</head>
<body>
<main>
  <section class="card" role="alert">
    <div class="mark" aria-hidden="true">
      <svg width="22" height="22" viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">
        <path d="M21 12a9 9 0 1 1-2.64-6.36"/>
        <polyline points="21 3 21 9 15 9"/>
      </svg>
    </div>
    <h1>{title}</h1>
    <p>{detail}</p>
    <button id="retry" type="button" autofocus>{retry}</button>
  </section>
</main>
<script>
  document.addEventListener('contextmenu', function (e) {{ e.preventDefault(); }});
  function retryLoad() {{
    try {{
      if (window.chrome && window.chrome.webview) {{
        window.chrome.webview.postMessage('{RETRY_MESSAGE}');
      }}
    }} catch (_) {{}}
  }}
  document.getElementById('retry').addEventListener('click', retryLoad);
  window.addEventListener('keydown', function (e) {{
    if (e.key === 'Enter' || e.key === 'F5' || ((e.ctrlKey || e.metaKey) && e.key.toLowerCase() === 'r')) {{
      e.preventDefault();
      retryLoad();
    }}
  }});
</script>
</body>
</html>"#
    )
}

#[cfg(windows)]
mod win {
    use std::collections::HashMap;
    use std::sync::{Arc, Mutex, OnceLock};
    use std::time::{Duration, Instant};

    use tauri::{AppHandle, Manager, Webview};
    use webview2_com::Microsoft::Web::WebView2::Win32::{
        COREWEBVIEW2_PROCESS_FAILED_KIND, COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED,
        COREWEBVIEW2_PROCESS_FAILED_KIND_FRAME_RENDER_PROCESS_EXITED,
        COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED, COREWEBVIEW2_WEB_ERROR_STATUS,
        COREWEBVIEW2_WEB_ERROR_STATUS_OPERATION_CANCELED, ICoreWebView2, ICoreWebView2Controller4,
        ICoreWebView2Settings3, ICoreWebView2Settings4,
    };
    use webview2_com::{
        take_pwstr, NavigationCompletedEventHandler, ProcessFailedEventHandler, WebMessageReceivedEventHandler,
    };
    use windows::core::{Interface, BOOL, HSTRING, PWSTR};

    use super::{
        default_url_for, error_page_html, is_reloadable_app_url, role_for_label, WindowRole, RETRY_MESSAGE,
    };

    struct NavState {
        last_app_url: String,
        auto_retries: u8,
        last_auto_retry: Option<Instant>,
        last_crash: Option<Instant>,
        showing_error: bool,
    }

    fn attached() -> &'static Mutex<HashMap<String, usize>> {
        static MAP: OnceLock<Mutex<HashMap<String, usize>>> = OnceLock::new();
        MAP.get_or_init(Default::default)
    }

    pub(super) fn forget(label: &str) {
        if let Ok(mut map) = attached().lock() {
            map.remove(label);
        }
    }

    unsafe fn source_of(core: &ICoreWebView2) -> String {
        let mut pwstr = PWSTR::null();
        if core.Source(&mut pwstr).is_ok() {
            take_pwstr(pwstr)
        } else {
            String::new()
        }
    }

    fn close_failed_overlay(app: &AppHandle, label: &str) {
        if label == blurt_capture::overlay::Kind::Translate.label() {
            // Releases SESSION, cancels OCR/translate, clears OVERLAY_ACTIVE/OVERLAY_PEEK_READY, and unregisters Esc.
            crate::screen_text::overlay::close(app);
            return;
        }
        if let Some(w) = app.get_webview_window(label) {
            let _ = w.destroy();
        }
    }

    fn schedule_island_retry(app: AppHandle, label: String, target: String, delay: Duration) {
        std::thread::spawn(move || {
            std::thread::sleep(delay);
            let app2 = app.clone();
            let _ = app.run_on_main_thread(move || {
                let Some(w) = app2.get_webview_window(&label) else { return };
                let _ = w.with_webview(move |p| unsafe {
                    if let Ok(core) = p.controller().CoreWebView2() {
                        let _ = core.Navigate(&HSTRING::from(target));
                    }
                });
            });
        });
    }

    pub(super) fn install(wv: &Webview) {
        let label = wv.label().to_string();
        let role = role_for_label(&label);
        let initial_url = wv
            .url()
            .ok()
            .map(|u| u.to_string())
            .filter(|u| is_reloadable_app_url(u))
            .unwrap_or_else(|| default_url_for(&label));
        let app = wv.app_handle().clone();

        let _ = wv.with_webview(move |p| unsafe {
            // Every window except "main" (which handles Explorer drops via folder_drop.rs) disables WebView2's
            // external drop target so dropping a file or link onto an overlay/viewer can never navigate it away
            // or swallow drops meant for windows beneath a transparent overlay.
            if label != "main" {
                if let Ok(c4) = p.controller().cast::<ICoreWebView2Controller4>() {
                    let _ = c4.SetAllowExternalDrop(false);
                }
            }
            let Ok(core) = p.controller().CoreWebView2() else { return };
            if let Ok(settings) = core.Settings() {
                // Never show Microsoft Edge's built-in error page or "Microsoft Edge" branding.
                let _ = settings.SetIsBuiltInErrorPageEnabled(false);
                if label != "main" {
                    let _ = settings.SetAreDefaultContextMenusEnabled(false);
                }
                if let Ok(s3) = settings.cast::<ICoreWebView2Settings3>() {
                    let _ = s3.SetAreBrowserAcceleratorKeysEnabled(false);
                }
                if let Ok(s4) = settings.cast::<ICoreWebView2Settings4>() {
                    let _ = s4.SetIsPasswordAutosaveEnabled(false);
                    let _ = s4.SetIsGeneralAutofillEnabled(false);
                }
            }

            let raw_ptr = core.as_raw() as usize;
            {
                let Ok(mut map) = attached().lock() else { return };
                if map.get(&label).copied() == Some(raw_ptr) {
                    return;
                }
                map.insert(label.clone(), raw_ptr);
            }

            let live_src = source_of(&core);
            let start_url = if is_reloadable_app_url(&live_src) { live_src.clone() } else { initial_url };
            let state = Arc::new(Mutex::new(NavState {
                last_app_url: start_url.clone(),
                auto_retries: 0,
                last_auto_retry: None,
                last_crash: None,
                showing_error: false,
            }));

            // 1) NavigationCompleted: catch any failed load (network, proxy, missing asset, HTTP error) and recover
            //    with Blurt's own UI instead of letting Edge's error page appear.
            {
                let state = state.clone();
                let label = label.clone();
                let app = app.clone();
                let handler = NavigationCompletedEventHandler::create(Box::new(move |sender, args| {
                    let (Some(webview), Some(args)) = (sender, args) else { return Ok(()) };
                    let mut ok = BOOL::default();
                    if args.IsSuccess(&mut ok).is_err() {
                        return Ok(());
                    }
                    let src = source_of(&webview);
                    if ok.as_bool() {
                        if is_reloadable_app_url(&src) {
                            if let Ok(mut st) = state.lock() {
                                st.last_app_url = src;
                                st.auto_retries = 0;
                                st.showing_error = false;
                            }
                        }
                        return Ok(());
                    }

                    let mut status = COREWEBVIEW2_WEB_ERROR_STATUS::default();
                    let _ = args.WebErrorStatus(&mut status);
                    // Benign cancellation (blocked non-app URL in on_navigation, superseded Navigate, window closing).
                    if status == COREWEBVIEW2_WEB_ERROR_STATUS_OPERATION_CANCELED {
                        return Ok(());
                    }

                    eprintln!(
                        "blurt: webview '{}' navigation failed: status={:?} url={}",
                        label, status, src
                    );

                    let target = {
                        let Ok(mut st) = state.lock() else { return Ok(()) };
                        if is_reloadable_app_url(&src) {
                            st.last_app_url = src;
                        }
                        st.last_app_url.clone()
                    };

                    match role {
                        WindowRole::AppWindow => {
                            let do_retry = {
                                let Ok(mut st) = state.lock() else { return Ok(()) };
                                let stale = st
                                    .last_auto_retry
                                    .map(|t| t.elapsed() > Duration::from_secs(5))
                                    .unwrap_or(true);
                                if st.auto_retries == 0 && stale {
                                    st.auto_retries = 1;
                                    st.last_auto_retry = Some(Instant::now());
                                    st.showing_error = false;
                                    true
                                } else {
                                    st.showing_error = true;
                                    false
                                }
                            };
                            if do_retry {
                                let _ = webview.Navigate(&HSTRING::from(target));
                            } else {
                                let html = error_page_html();
                                let _ = webview.NavigateToString(&HSTRING::from(html));
                            }
                        }
                        WindowRole::PersistentOverlay => {
                            let attempt = {
                                let Ok(mut st) = state.lock() else { return Ok(()) };
                                if st.auto_retries < 2 {
                                    st.auto_retries += 1;
                                    Some(st.auto_retries)
                                } else {
                                    None
                                }
                            };
                            if let Some(n) = attempt {
                                let delay = Duration::from_millis(if n == 1 { 300 } else { 1500 });
                                schedule_island_retry(app.clone(), label.clone(), target, delay);
                            }
                        }
                        WindowRole::TransientOverlay => {
                            close_failed_overlay(&app, &label);
                        }
                    }
                    Ok(())
                }));
                let mut token = 0i64;
                let _ = core.add_NavigationCompleted(&handler, &mut token);
            }

            // 2) ProcessFailed: replace WebView2's sad-tab / crash screen with an automatic recovery or Blurt fallback.
            {
                let state = state.clone();
                let label = label.clone();
                let app = app.clone();
                let handler = ProcessFailedEventHandler::create(Box::new(move |sender, args| {
                    let Some(args) = args else { return Ok(()) };
                    let mut kind = COREWEBVIEW2_PROCESS_FAILED_KIND::default();
                    let _ = args.ProcessFailedKind(&mut kind);
                    eprintln!("blurt: webview '{}' process failed: kind={:?}", label, kind);

                    if kind != COREWEBVIEW2_PROCESS_FAILED_KIND_RENDER_PROCESS_EXITED
                        && kind != COREWEBVIEW2_PROCESS_FAILED_KIND_FRAME_RENDER_PROCESS_EXITED
                        && kind != COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED
                    {
                        return Ok(());
                    }

                    match role {
                        WindowRole::AppWindow => {
                            let Some(webview) = sender else { return Ok(()) };
                            let (recover, target) = {
                                let Ok(mut st) = state.lock() else { return Ok(()) };
                                let ok_to_reload = st
                                    .last_crash
                                    .map(|t| t.elapsed() > Duration::from_secs(10))
                                    .unwrap_or(true);
                                st.last_crash = Some(Instant::now());
                                st.auto_retries = 1;
                                if ok_to_reload && kind != COREWEBVIEW2_PROCESS_FAILED_KIND_BROWSER_PROCESS_EXITED {
                                    st.showing_error = false;
                                    (true, st.last_app_url.clone())
                                } else {
                                    st.showing_error = true;
                                    (false, st.last_app_url.clone())
                                }
                            };
                            if recover {
                                let _ = webview.Navigate(&HSTRING::from(target));
                            } else {
                                let html = error_page_html();
                                let _ = webview.NavigateToString(&HSTRING::from(html));
                            }
                        }
                        WindowRole::PersistentOverlay => {
                            let target = state.lock().ok().and_then(|mut st| {
                                let ok = st
                                    .last_crash
                                    .map(|t| t.elapsed() > Duration::from_secs(10))
                                    .unwrap_or(true);
                                if !ok {
                                    return None;
                                }
                                st.last_crash = Some(Instant::now());
                                Some(st.last_app_url.clone())
                            });
                            if let Some(target) = target {
                                schedule_island_retry(
                                    app.clone(),
                                    label.clone(),
                                    target,
                                    Duration::from_millis(500),
                                );
                            }
                        }
                        WindowRole::TransientOverlay => {
                            close_failed_overlay(&app, &label);
                        }
                    }
                    Ok(())
                }));
                let mut token = 0i64;
                let _ = core.add_ProcessFailed(&handler, &mut token);
            }

            // 3) WebMessageReceived: handle the "Try Again" button on our inline Blurt fallback page (`about:blank`).
            if role == WindowRole::AppWindow {
                let state = state.clone();
                let handler = WebMessageReceivedEventHandler::create(Box::new(move |sender, args| {
                    let (Some(webview), Some(args)) = (sender, args) else { return Ok(()) };
                    let mut msg = PWSTR::null();
                    if args.TryGetWebMessageAsString(&mut msg).is_err() {
                        return Ok(());
                    }
                    if take_pwstr(msg) != RETRY_MESSAGE {
                        return Ok(());
                    }
                    let mut src = PWSTR::null();
                    let from = if args.Source(&mut src).is_ok() { take_pwstr(src) } else { String::new() };
                    if from != "about:blank" {
                        return Ok(());
                    }
                    let target = {
                        let Ok(mut st) = state.lock() else { return Ok(()) };
                        if !st.showing_error {
                            return Ok(());
                        }
                        st.showing_error = false;
                        // Keep auto_retries = 1 so a failed manual retry returns straight to the fallback page.
                        st.auto_retries = 1;
                        st.last_app_url.clone()
                    };
                    let _ = webview.Navigate(&HSTRING::from(target));
                    Ok(())
                }));
                let mut token = 0i64;
                let _ = core.add_WebMessageReceived(&handler, &mut token);
            }

            // If the initial navigation somehow committed an Edge built-in error page before install() ran,
            // immediately re-navigate now that built-in error pages are off and our handlers are attached.
            if live_src.starts_with("chrome-error://") || live_src.starts_with("edge://") {
                let _ = core.Navigate(&HSTRING::from(start_url));
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn allows_only_app_urls_and_about_blank() {
        let parse = |s: &str| Url::parse(s).unwrap();
        assert!(is_allowed_app_url_with_dev(&parse("about:blank"), false));
        assert!(is_allowed_app_url_with_dev(&parse("tauri://localhost/index.html"), false));
        assert!(is_allowed_app_url_with_dev(&parse("http://tauri.localhost/index.html"), false));
        assert!(is_allowed_app_url_with_dev(&parse("https://tauri.localhost/overlays/translate.html"), false));
        assert!(!is_allowed_app_url_with_dev(&parse("http://localhost:1420/"), false));
        assert!(is_allowed_app_url_with_dev(&parse("http://localhost:1420/"), true));
        assert!(is_allowed_app_url_with_dev(&parse("http://127.0.0.1:1420/index.html"), true));

        assert!(!is_allowed_app_url_with_dev(&parse("https://example.com/"), true));
        assert!(!is_allowed_app_url_with_dev(&parse("http://example.com/"), true));
        assert!(!is_allowed_app_url_with_dev(&parse("file:///C:/Users/test/a.html"), true));
        assert!(!is_allowed_app_url_with_dev(&parse("edge://settings"), true));
        assert!(!is_allowed_app_url_with_dev(&parse("chrome-error://chromewebdata/"), true));

        assert!(!is_reloadable_app_url("about:blank"));
        assert!(!is_reloadable_app_url("chrome-error://chromewebdata/"));
        assert!(is_reloadable_app_url("http://tauri.localhost/index.html"));
        assert!(default_url_for("main").ends_with("index.html"));
        assert!(default_url_for(blurt_capture::overlay::Kind::Island.label()).ends_with("overlays/island.html"));
    }

    #[test]
    fn window_roles_classify_app_persistent_and_transient_overlays() {
        assert_eq!(role_for_label("main"), WindowRole::AppWindow);
        assert_eq!(role_for_label("viewer-abc123"), WindowRole::AppWindow);
        assert_eq!(role_for_label(blurt_capture::overlay::Kind::Island.label()), WindowRole::PersistentOverlay);
        assert_eq!(role_for_label(blurt_capture::overlay::Kind::Picker.label()), WindowRole::TransientOverlay);
        assert_eq!(role_for_label(blurt_capture::overlay::Kind::Translate.label()), WindowRole::TransientOverlay);
        assert_eq!(role_for_label("rec-countdown"), WindowRole::TransientOverlay);
        assert_eq!(role_for_label("remote-banner"), WindowRole::TransientOverlay);
    }

    #[test]
    fn fallback_page_has_no_edge_branding_and_escapes_html() {
        let html = error_page_html_with("zh-Hans", "无法加载此页面", "请重试。", "重试");
        assert!(html.contains("无法加载此页面"));
        assert!(html.contains(RETRY_MESSAGE));
        assert!(!html.to_lowercase().contains("microsoft edge"));
        assert!(!html.to_lowercase().contains("webview2"));
        assert!(!html.contains("http://") && !html.contains("https://"));

        let escaped = error_page_html_with("en", "A <script> & \"quote\"", "D", "R");
        assert!(escaped.contains("A &lt;script&gt; &amp; &quot;quote&quot;"));
        assert!(!escaped.contains("<h1>A <script>"));

        let live = error_page_html();
        assert!(live.contains(RETRY_MESSAGE));
        assert!(!live.to_lowercase().contains("microsoft edge"));
    }

    #[test]
    fn tauri_conf_main_window_matches_shared_webview2_args() {
        let raw = include_str!("../tauri.conf.json");
        let v: serde_json::Value = serde_json::from_str(raw).expect("tauri.conf.json parses");
        let args = v["app"]["windows"][0]["additionalBrowserArgs"]
            .as_str()
            .expect("main window declares additionalBrowserArgs");
        assert_eq!(
            args,
            blurt_capture::overlay::WEBVIEW2_ARGS,
            "every WebView2 window must share identical additionalBrowserArgs to avoid ERROR_INVALID_STATE"
        );
    }
}
