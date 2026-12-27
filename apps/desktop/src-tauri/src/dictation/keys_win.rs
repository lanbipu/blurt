//! The dictation key on Windows (TODO.md §Dictation, Windows): a low-level keyboard hook (`WH_KEYBOARD_LL`) on a
//! thread of its own with a message loop, plus a hidden `HWND_MESSAGE` Raw Input HID listener on the same thread for
//! keyboards whose Fn / Globe key reaches Windows via HID (`0x000C:0x029D` Consumer AC Next Keyboard Layout Select, or
//! Apple TopCase `0x00FF/0xFF00/0xFF01:0x0003`). The key is right Ctrl (`VK_RCONTROL`, default), Fn (`vk::FN`), right
//! Alt (`VK_RMENU`), or either Alt (`record.dictation.key` and `secondary_key`, `DICTATION_KEY`). What the hook sees goes to
//! the trigger (trigger.rs) as events stamped with their own time (the hook's `time`, ms since boot), never the time we got
//! round to them. (A combination or an F-key as the key is a registered hotkey — hotkeys.rs — and never reaches the app; the
//! hook hears what goes with it.)
//!
//! * AltGr layouts send a fake left Ctrl (scan code 0x21D) before right Alt: ignored, so AltGr+key stays a shortcut.
//! * Alt pressed and let go alone opens the menu bar of the app in front, and the caret leaves the field the words are
//!   for. When an Alt dictation key was used alone its release is swallowed and sent again behind the menu mask key (VK
//!   0xE8, unassigned — AutoHotkey's `#MenuMaskKey`), so the app sees "Alt + something" and keeps its menu shut. Right
//!   Ctrl and Fn don't open menu bars and are never masked.
//! * Our own injected input (the mask, Ctrl+V, Return) is marked with `INJECT_TAG` and never read back.
//! * A second hook hears the mouse's buttons, only while a voice edit needs to know of a click (`watch_clicks`).
//! * Every other key is reported, never eaten: the trigger reads Esc, Shift and Ctrl inside a take. Esc alone is
//!   reported and kept from the app in front while a dictation listens or an edit is made (`ESC_DICTATION`) or in a
//!   voice note's first seconds (`ESC_TAKEN`). Enter and Esc over a rewrite that is shown are its buttons (`PREVIEW`).

use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::sync::mpsc::Sender;
use std::sync::OnceLock;

use windows::core::PCWSTR;
use windows::Win32::Devices::HumanInterfaceDevice::{
    HidP_GetButtonCaps, HidP_GetCaps, HidP_GetUsagesEx, HidP_Input, HidP_MaxUsageListLength,
    HIDP_BUTTON_CAPS, HIDP_CAPS, HIDP_STATUS_BUFFER_TOO_SMALL, HIDP_STATUS_SUCCESS,
    PHIDP_PREPARSED_DATA, USAGE_AND_PAGE,
};
use windows::Win32::Foundation::{HANDLE, HINSTANCE, HWND, LPARAM, LRESULT, WPARAM};
use windows::Win32::System::LibraryLoader::GetModuleHandleW;
use windows::Win32::UI::Input::KeyboardAndMouse::{
    SendInput, INPUT, INPUT_0, INPUT_KEYBOARD, KEYBDINPUT, KEYBD_EVENT_FLAGS,
    KEYEVENTF_EXTENDEDKEY, KEYEVENTF_KEYUP, VIRTUAL_KEY, VK_LCONTROL, VK_RMENU,
};
use windows::Win32::UI::Input::{
    GetRawInputData, GetRawInputDeviceInfoW, GetRawInputDeviceList, RegisterRawInputDevices,
    HRAWINPUT, RAWINPUT, RAWINPUTDEVICE, RAWINPUTDEVICELIST, RAWINPUTHEADER, RIDEV_DEVNOTIFY,
    RIDEV_INPUTSINK, RIDI_DEVICEINFO, RIDI_PREPARSEDDATA, RID_DEVICE_INFO, RID_INPUT, RIM_TYPEHID,
};

use super::edit::{Kept, PreviewKeys};
use super::trigger::{vk, AltAlone, ComboKey, KeyMask};
use windows::Win32::System::Threading::GetCurrentThreadId;
use windows::Win32::UI::WindowsAndMessaging::{
    CallNextHookEx, CreateWindowExW, DefWindowProcW, DispatchMessageW, GetAncestor, GetForegroundWindow, GetMessageW,
    GetWindowThreadProcessId, PostThreadMessageW, RegisterClassW, SetWindowsHookExW, TranslateMessage, UnhookWindowsHookEx,
    WindowFromPoint, GA_ROOT, GIDC_ARRIVAL, GIDC_REMOVAL, HHOOK, HWND_MESSAGE, KBDLLHOOKSTRUCT, LLKHF_INJECTED, MSG,
    MSLLHOOKSTRUCT, WH_KEYBOARD_LL, WH_MOUSE_LL, WINDOW_EX_STYLE, WINDOW_STYLE, WM_APP, WM_INPUT, WM_INPUT_DEVICE_CHANGE,
    WM_KEYDOWN, WM_KEYUP, WM_LBUTTONDOWN, WM_MBUTTONDOWN, WM_RBUTTONDOWN, WM_SYSKEYDOWN, WM_SYSKEYUP, WM_XBUTTONDOWN,
    WNDCLASSW,
};

/// dwExtraInfo of every key Blurt sends itself
pub const INJECT_TAG: usize = 0x424C_5254; // "BLRT"
/// dwExtraInfo of every key Blurt on the phone presses (crates/blurt-remote, Windows backend): never the dictation trigger's,
/// as the Mac's own key listener leaves RemoteInput's events alone — a key from the phone isn't one "joined" into push-to-talk
const PHONE_TAG: usize = 0x4252_4D54; // "BRMT"
pub(super) const VK_MASK: u16 = 0xE8;
const ALTGR_FAKE_CTRL_SCAN: u32 = 0x21D;

/// One key down or up as the hook saw it: the sided virtual-key code and the hook's tick (ms since boot). The trigger
/// (trigger.rs) reads every key: it tracks the modifiers itself and turns the tick into seconds (`event_time`).
#[derive(Clone, Copy, Debug)]
pub struct KeyEvent {
    pub code: u32,
    pub down: bool,
    pub tick_ms: u32,
    /// System-held modifiers before this event; zero entries mean released. Captured in the hook, not when the
    /// engine drains the queue, so a delayed event is never reconciled against a later keyboard state.
    /// Includes our synthetic `vk::FN` so `sync_modifiers` never clears `B_FN` while Fn is held.
    pub modifiers: [u32; 9],
}

struct Hook {
    tx: Sender<KeyEvent>,
}

static HOOK: OnceLock<Hook> = OnceLock::new();
/// a dictation key is down and nothing else was pressed with it (its release is then masked)
static ALONE: std::sync::Mutex<AltAlone> = std::sync::Mutex::new(AltAlone::new());
/// The configured dictation key mask (`KeyMask::to_u8`): decides which Alt keys (if any) are menu-masked.
pub static DICTATION_KEY: std::sync::atomic::AtomicU8 =
    std::sync::atomic::AtomicU8::new(KeyMask::RIGHT_CTRL);
/// Which input sources currently report Fn down (bit 0 = WH_KEYBOARD_LL SC163, bit 1 = Raw Input HID).
const FN_SRC_HOOK: u8 = 1 << 0;
const FN_SRC_HID: u8 = 1 << 1;
static FN_SOURCES: std::sync::atomic::AtomicU8 = std::sync::atomic::AtomicU8::new(0);

/// Known HID (UsagePage, Usage) pairs for a physical Fn / Globe key.
const HID_FN_USAGES: &[(u16, u16)] = &[
    (0x000C, 0x029D), // Consumer Control: AC Next Keyboard Layout Select (Globe / Fn)
    (0x00FF, 0x0003), // Apple Vendor Top Case: Keyboard Fn
    (0xFF00, 0x0003), // Apple Vendor Page: Keyboard Fn
    (0xFF01, 0x0003), // Apple Vendor Keyboard: Fn
];

fn emit_fn_state(src: u8, down: bool, tick_ms: u32) {
    use std::sync::atomic::Ordering::SeqCst;
    let prev = if down {
        FN_SOURCES.fetch_or(src, SeqCst)
    } else {
        FN_SOURCES.fetch_and(!src, SeqCst)
    };
    let next = if down { prev | src } else { prev & !src };
    if (prev != 0) != (next != 0) {
        let is_down = next != 0;
        let mask = KeyMask::from_u8(DICTATION_KEY.load(SeqCst));
        let _ = ALONE.lock().map(|mut a| a.key(mask, vk::FN, is_down));
        if let Some(h) = HOOK.get() {
            let _ = h.tx.send(KeyEvent {
                code: vk::FN,
                down: is_down,
                tick_ms,
                modifiers: modifiers_before_event_with_fn(prev != 0),
            });
        }
    }
}
/// Esc is Blurt's (a voice note's first seconds, voice.rs): it is reported but never reaches the app in front
pub static ESC_TAKEN: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
/// Esc is Blurt's while a dictation listens (the Mac's Esc hotkey, held from the start to the stop): it cancels the
/// take and never reaches the app in front. Once the take stops it goes back to the app, as on the Mac — Esc then
/// still cancels the take on its way, with Undo, because it was likely meant for the app. (A voice edit on its way keeps it: the
/// island's Cancel says Esc.)
pub static ESC_DICTATION: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
/// The cancel key (record.dictation.cancel_key; `ComboKey::pack`), Esc alone to start with: only that key is kept from the
/// app while a dictation listens.
pub static CANCEL: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(vk::ESCAPE);

/// Key events routed to the in-place translation overlay (Esc dismiss, bare Alt hold-to-peek) without a second hook.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OverlayKey {
    Peek(bool),
    Escape,
}

/// True while an in-place translation overlay is open (loading or showing results): plain Esc dismisses it.
pub static OVERLAY_ACTIVE: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
/// True once an in-place translation overlay has results: bare Alt temporarily reveals the original screenshot without
/// starting dictation or opening the foreground app's menu bar.
pub static OVERLAY_PEEK_READY: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);

static OVERLAY_TX: std::sync::Mutex<Option<Sender<OverlayKey>>> = std::sync::Mutex::new(None);
#[derive(Default)]
struct OverlayPeekState {
    alt_vk: Option<u32>,
    alone: bool,
    peeking: bool,
    /// Suppress forwarding Alt events to dictation until both Alts are physically released (e.g. second Alt pressed
    /// during peek, or overlay closed while Alt was held).
    suppress_until_all_up: bool,
    /// Physically held [Left Alt, Right Alt] as observed by hook_proc so an Alt held BEFORE OVERLAY_PEEK_READY flips
    /// true never gets hijacked mid-hold by auto-repeat (breaking push-to-talk dictation).
    alt_held: [bool; 2],
    /// True if Esc DOWN was swallowed for overlay dismiss so matching Esc UP is swallowed too.
    esc_swallowed: bool,
}
static OVERLAY_PEEK: std::sync::Mutex<OverlayPeekState> = std::sync::Mutex::new(OverlayPeekState {
    alt_vk: None,
    alone: false,
    peeking: false,
    suppress_until_all_up: false,
    alt_held: [false, false],
    esc_swallowed: false,
});

pub fn is_running() -> bool {
    HOOK.get().is_some()
}

pub fn set_overlay_tx(tx: Option<Sender<OverlayKey>>) {
    let clearing = tx.is_none();
    if let Ok(mut g) = OVERLAY_TX.lock() {
        *g = tx;
    }
    if let Ok(mut st) = OVERLAY_PEEK.lock() {
        // Keep alt_vk / alone / alt_held intact if an Alt is physically still held while the overlay closes, so
        // subsequent auto-repeats and Alt UP still mask lone release and never spontaneously start dictation.
        // Reconcile against live OS state on clear so a missed WM_SYSKEYUP (UAC/RDP) can never wedge alt_held.
        st.peeking = false;
        if clearing {
            st.alt_held[0] &= held(VK_LMENU_CODE as i32);
            st.alt_held[1] &= held(VK_RMENU_CODE as i32);
        }
        if !st.alt_held[0] && !st.alt_held[1] {
            st.alt_vk = None;
            st.alone = false;
            st.suppress_until_all_up = false;
        }
    }
}

fn emit_overlay(ev: OverlayKey) {
    if let Ok(g) = OVERLAY_TX.lock() {
        if let Some(tx) = g.as_ref() {
            let _ = tx.send(ev);
        }
    }
}

const VK_LMENU_CODE: u32 = 0xA4;
const VK_RMENU_CODE: u32 = 0xA5;

/// The key is down now, as the system says (GetAsyncKeyState; VK_CONTROL 0x11 / VK_SHIFT 0x10 for either side).
pub fn held(vk_code: i32) -> bool {
    if vk_code as u32 == vk::FN {
        return FN_SOURCES.load(std::sync::atomic::Ordering::SeqCst) != 0;
    }
    unsafe { (windows::Win32::UI::Input::KeyboardAndMouse::GetAsyncKeyState(vk_code) as u16 & 0x8000) != 0 }
}

fn modifiers_before_event_with_fn(fn_down: bool) -> [u32; 9] {
    // WH_KEYBOARD_LL runs before Windows updates this key's asynchronous state. The trigger reconciles the
    // snapshot first, then applies the event itself. No allocation or extra messages on the hook thread.
    [
        if held(vk::LWIN as i32) { vk::LWIN } else { 0 },
        if held(vk::RWIN as i32) { vk::RWIN } else { 0 },
        if held(vk::LSHIFT as i32) { vk::LSHIFT } else { 0 },
        if held(vk::RSHIFT as i32) { vk::RSHIFT } else { 0 },
        if held(vk::LCONTROL as i32) { vk::LCONTROL } else { 0 },
        if held(vk::RCONTROL as i32) { vk::RCONTROL } else { 0 },
        if held(vk::LMENU as i32) { vk::LMENU } else { 0 },
        if held(vk::RMENU as i32) { vk::RMENU } else { 0 },
        if fn_down { vk::FN } else { 0 },
    ]
}

fn modifiers_before_event() -> [u32; 9] {
    modifiers_before_event_with_fn(held(vk::FN as i32))
}

fn cancels_now(code: u32) -> bool {
    let k = ComboKey::unpack(CANCEL.load(std::sync::atomic::Ordering::SeqCst));
    code == k.code && k.cancels(code, [held(0x11), held(0x12), held(0x10), held(vk::LWIN as i32) || held(vk::RWIN as i32)])
}
const VK_ESC: u32 = 0x1B;

/// Install the hook on its own thread; events arrive on `tx` until the app ends. Err when Windows refused the hook.
pub fn start(tx: Sender<KeyEvent>) -> Result<(), String> {
    if HOOK.set(Hook { tx }).is_err() {
        return Ok(());
    }
    let (ready_tx, ready_rx) = std::sync::mpsc::channel::<Result<(), String>>();
    std::thread::Builder::new()
        .name("dictation-keys".into())
        .spawn(move || unsafe {
            match SetWindowsHookExW(WH_KEYBOARD_LL, Some(hook_proc), None, 0) {
                Ok(_) => {
                    let _ = ready_tx.send(Ok(()));
                }
                Err(e) => {
                    let _ = ready_tx.send(Err(e.to_string()));
                    return;
                }
            }
            let _raw_hwnd = start_hid_fn_listener();
            THREAD.store(GetCurrentThreadId(), std::sync::atomic::Ordering::SeqCst);
            let mut mouse: Option<HHOOK> = None;
            let mut msg = MSG::default();
            while GetMessageW(&mut msg, None, 0, 0).as_bool() {
                if msg.hwnd.0.is_null() && msg.message == WM_WATCH_CLICKS {
                    match (msg.wParam.0 != 0, mouse.take()) {
                        (true, None) => mouse = SetWindowsHookExW(WH_MOUSE_LL, Some(mouse_proc), None, 0).ok(),
                        (true, on) => mouse = on,
                        (false, Some(h)) => {
                            let _ = UnhookWindowsHookEx(h);
                        }
                        (false, None) => {}
                    }
                    CLICKS.store(mouse.is_some(), std::sync::atomic::Ordering::SeqCst);
                    continue;
                }
                let _ = TranslateMessage(&msg);
                DispatchMessageW(&msg);
            }
        })
        .map_err(|e| e.to_string())?;
    ready_rx
        .recv()
        .unwrap_or_else(|_| Err("hook thread ended".into()))
}

unsafe extern "system" fn hook_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code >= 0 {
        let k = &*(lparam.0 as *const KBDLLHOOKSTRUCT);
        let injected = (k.flags.0 & LLKHF_INJECTED.0) != 0;
        if !(injected && (k.dwExtraInfo == INJECT_TAG || k.dwExtraInfo == PHONE_TAG))
            && !(k.vkCode == VK_LCONTROL.0 as u32 && k.scanCode == ALTGR_FAKE_CTRL_SCAN)
        {
            let msg = wparam.0 as u32;
            let down = msg == WM_KEYDOWN || msg == WM_SYSKEYDOWN;
            let up = msg == WM_KEYUP || msg == WM_SYSKEYUP;
            if down || up {
                use std::sync::atomic::Ordering::SeqCst;
                if preview_key(k, down) {
                    return LRESULT(1);
                }
                let dictation_active = ESC_DICTATION.load(SeqCst) || ESC_TAKEN.load(SeqCst);
                let overlay_active = OVERLAY_ACTIVE.load(SeqCst);
                // In-place translation overlay coordination (zero second hook):
                // 1. Plain Esc while overlay is active (and dictation/voice-note isn't) dismisses it cleanly and
                //    swallows both Esc DOWN and matching UP.
                if k.vkCode == VK_ESC {
                    if down
                        && !dictation_active
                        && overlay_active
                        && !held(0x11)
                        && !held(0x10)
                        && !held(0x12)
                        && !held(0x5B)
                        && !held(0x5C)
                    {
                        if let Ok(mut st) = OVERLAY_PEEK.lock() {
                            st.esc_swallowed = true;
                        }
                        emit_overlay(OverlayKey::Escape);
                        return LRESULT(1);
                    }
                    if up {
                        let swallow_up = OVERLAY_PEEK
                            .lock()
                            .map(|mut st| std::mem::take(&mut st.esc_swallowed))
                            .unwrap_or(false);
                        if swallow_up {
                            return LRESULT(1);
                        }
                    }
                }
                // 2. Bare Left/Right Alt hold-to-peek while overlay is active with results (never interrupts dictation):
                let is_alt = k.vkCode == VK_LMENU_CODE || k.vkCode == VK_RMENU_CODE;
                let alt_idx = if k.vkCode == VK_LMENU_CODE { 0 } else { 1 };
                let peek_live = overlay_active && OVERLAY_PEEK_READY.load(SeqCst);
                let mut swallow_for_peek = false;
                let mut mask_release = false;
                let mut send_peek: Option<bool> = None;
                if let Ok(mut st) = OVERLAY_PEEK.lock() {
                    let was_this_alt_held = is_alt && st.alt_held[alt_idx];
                    let other_alt_held = is_alt && st.alt_held[1 - alt_idx];
                    if is_alt {
                        st.alt_held[alt_idx] = down;
                    }
                    let tracking = st.alt_vk.is_some() || st.suppress_until_all_up;
                    if tracking || (!dictation_active && peek_live) {
                        if is_alt && down {
                            if st.alt_vk == Some(k.vkCode) || st.suppress_until_all_up {
                                // Auto-repeat of the peeking Alt or suppressed second Alt: never forward to dictation.
                                swallow_for_peek = true;
                            } else if st.alt_vk.is_some() {
                                // Opposite Alt pressed while peeking: cancel peek and suppress dictation until both up.
                                st.alone = false;
                                st.suppress_until_all_up = true;
                                if st.peeking {
                                    st.peeking = false;
                                    send_peek = Some(false);
                                }
                                swallow_for_peek = true;
                            } else if !was_this_alt_held
                                && !other_alt_held
                                && !dictation_active
                                && peek_live
                                && !held(0x11)
                                && !held(0x10)
                                && !held(0x5B)
                                && !held(0x5C)
                            {
                                st.alt_vk = Some(k.vkCode);
                                st.alone = true;
                                st.peeking = true;
                                send_peek = Some(true);
                                swallow_for_peek = true;
                            }
                        } else if is_alt && up {
                            if st.alt_vk == Some(k.vkCode) {
                                let was_alone = st.alone;
                                let was_peeking = st.peeking;
                                st.alt_vk = None;
                                st.alone = false;
                                st.peeking = false;
                                if was_peeking {
                                    send_peek = Some(false);
                                }
                                if was_alone {
                                    mask_release = true;
                                }
                                // Always suppress matching Alt UP (even after Alt+Tab) since Alt DOWN was swallowed.
                                swallow_for_peek = true;
                            } else if st.suppress_until_all_up {
                                swallow_for_peek = true;
                            }
                            if !st.alt_held[0] && !st.alt_held[1] {
                                st.suppress_until_all_up = false;
                            }
                        } else if !is_alt && down && st.alt_vk.is_some() {
                            // Another key joined Alt (e.g. Alt+Tab / Alt+Shift+T): cancel peek and let shortcut pass.
                            st.alone = false;
                            if st.peeking {
                                st.peeking = false;
                                send_peek = Some(false);
                            }
                        }
                    }
                }
                if let Some(on) = send_peek {
                    emit_overlay(OverlayKey::Peek(on));
                }
                if mask_release {
                    send_keys(&[
                        (VK_MASK, false, false),
                        (VK_MASK, true, false),
                        (k.vkCode as u16, true, k.vkCode == VK_RMENU.0 as u32),
                    ]);
                    return LRESULT(1);
                }
                if swallow_for_peek {
                    // Still let Alt reach OS state (so Alt+Tab works if Tab follows), just don't forward to dictation!
                    return CallNextHookEx(None, code, wparam, lparam);
                }
                // Some Windows keyboards (e.g. ThinkPad/Surface/BootCamp remaps) emit Fn as unmapped VK 0xFF with
                // scanCode 0x63 (SC163). Translate only that scan code to our synthetic vk::FN so unrelated OEM 0xFF
                // keys (brightness/media) never masquerade as Fn.
                if k.vkCode == 0xFF && k.scanCode == 0x63 {
                    emit_fn_state(FN_SRC_HOOK, down, k.time);
                    return CallNextHookEx(None, code, wparam, lparam);
                }
                let mask = KeyMask::from_u8(DICTATION_KEY.load(SeqCst));
                let lone_release = ALONE.lock().map(|mut a| a.key(mask, k.vkCode, down)).unwrap_or(false);
                if let Some(h) = HOOK.get() {
                    let _ = h.tx.send(KeyEvent {
                        code: k.vkCode,
                        down,
                        tick_ms: k.time,
                        modifiers: modifiers_before_event(),
                    });
                }
                if lone_release {
                    // swallow this release and send mask + release again, so no menu bar opens (right Alt is an extended
                    // key, left Alt is not)
                    send_keys(&[
                        (VK_MASK, false, false),
                        (VK_MASK, true, false),
                        (k.vkCode as u16, true, k.vkCode == VK_RMENU.0 as u32),
                    ]);
                    return LRESULT(1);
                }
                if k.vkCode == VK_ESC && ESC_TAKEN.load(SeqCst) || ESC_DICTATION.load(SeqCst) && cancels_now(k.vkCode) {
                    return LRESULT(1);
                }
            }
        }
    }
    CallNextHookEx(None, code, wparam, lparam)
}

// ------------------------------------------------------------------ Raw Input HID Fn / Globe listener

#[derive(Clone, Copy)]
struct FnTarget {
    report_id: u8,
    usage_page: u16,
    usage: u16,
    down: bool,
}

struct HidDeviceSpec {
    /// Aligned buffer holding the device's HID preparsed data (`PHIDP_PREPARSED_DATA`).
    preparsed: Vec<u64>,
    targets: Vec<FnTarget>,
    max_usages: usize,
}

#[derive(Default)]
struct HidState {
    devices: HashMap<isize, HidDeviceSpec>,
    registered_tlcs: HashSet<(u16, u16)>,
}

thread_local! {
    static HID_STATE: RefCell<HidState> = RefCell::new(HidState::default());
}

unsafe fn start_hid_fn_listener() -> Option<HWND> {
    let class_name: Vec<u16> = "BlurtDictationRawInput\0".encode_utf16().collect();
    let hmod = GetModuleHandleW(PCWSTR::null()).ok()?;
    let hinst = HINSTANCE(hmod.0);
    let wc = WNDCLASSW {
        lpfnWndProc: Some(raw_wnd_proc),
        hInstance: hinst,
        lpszClassName: PCWSTR(class_name.as_ptr()),
        ..Default::default()
    };
    let _ = RegisterClassW(&wc);
    let hwnd = CreateWindowExW(
        WINDOW_EX_STYLE(0),
        PCWSTR(class_name.as_ptr()),
        PCWSTR::null(),
        WINDOW_STYLE(0),
        0,
        0,
        0,
        0,
        Some(HWND_MESSAGE),
        None,
        Some(hinst),
        None,
    )
    .ok()?;
    // Register standard Consumer Control (Globe/Fn 0x0C:0x029D) and common Apple vendor TLCs up front, plus scan any
    // connected HID devices whose input button caps advertise a known Fn/Globe usage.
    register_tlc(hwnd, 0x000C, 0x0001);
    register_tlc(hwnd, 0x00FF, 0x0003);
    register_tlc(hwnd, 0x00FF, 0x0001);
    register_tlc(hwnd, 0xFF00, 0x0001);
    register_tlc(hwnd, 0xFF01, 0x0001);
    scan_hid_devices(hwnd);
    Some(hwnd)
}

unsafe fn register_tlc(hwnd: HWND, usage_page: u16, usage: u16) {
    let already = HID_STATE.with(|s| s.borrow().registered_tlcs.contains(&(usage_page, usage)));
    if already {
        return;
    }
    let rid = [RAWINPUTDEVICE {
        usUsagePage: usage_page,
        usUsage: usage,
        dwFlags: RIDEV_INPUTSINK | RIDEV_DEVNOTIFY,
        hwndTarget: hwnd,
    }];
    if RegisterRawInputDevices(&rid, std::mem::size_of::<RAWINPUTDEVICE>() as u32).is_ok() {
        HID_STATE.with(|s| {
            s.borrow_mut().registered_tlcs.insert((usage_page, usage));
        });
    }
}

unsafe fn inspect_hid_device(hdevice: HANDLE) -> Option<HidDeviceSpec> {
    let mut size: u32 = 0;
    if GetRawInputDeviceInfoW(Some(hdevice), RIDI_PREPARSEDDATA, None, &mut size) == u32::MAX || size == 0 {
        return None;
    }
    let mut preparsed = vec![0u64; (size as usize).div_ceil(8)];
    if GetRawInputDeviceInfoW(
        Some(hdevice),
        RIDI_PREPARSEDDATA,
        Some(preparsed.as_mut_ptr().cast()),
        &mut size,
    ) == u32::MAX
    {
        return None;
    }
    let ppd = PHIDP_PREPARSED_DATA(preparsed.as_ptr() as isize);
    let mut caps = HIDP_CAPS::default();
    if HidP_GetCaps(ppd, &mut caps) != HIDP_STATUS_SUCCESS || caps.NumberInputButtonCaps == 0 {
        return None;
    }
    let mut cap_len = caps.NumberInputButtonCaps;
    let mut bcaps = vec![HIDP_BUTTON_CAPS::default(); cap_len as usize];
    if HidP_GetButtonCaps(HidP_Input, bcaps.as_mut_ptr(), &mut cap_len, ppd) != HIDP_STATUS_SUCCESS {
        return None;
    }
    let mut targets = Vec::new();
    for cap in &bcaps[..cap_len as usize] {
        for &(page, usage) in HID_FN_USAGES {
            if cap.UsagePage != page {
                continue;
            }
            let hit = if cap.IsRange {
                let r = cap.Anonymous.Range;
                usage >= r.UsageMin && usage <= r.UsageMax
            } else {
                cap.Anonymous.NotRange.Usage == usage
            };
            if hit && !targets.iter().any(|t: &FnTarget| t.report_id == cap.ReportID && t.usage_page == page && t.usage == usage) {
                targets.push(FnTarget {
                    report_id: cap.ReportID,
                    usage_page: page,
                    usage,
                    down: false,
                });
            }
        }
    }
    if targets.is_empty() {
        return Some(HidDeviceSpec {
            preparsed: Vec::new(),
            targets,
            max_usages: 32,
        });
    }
    let max_usages = (HidP_MaxUsageListLength(HidP_Input, None, ppd) as usize).clamp(32, 4096);
    Some(HidDeviceSpec { preparsed, targets, max_usages })
}

unsafe fn scan_hid_devices(hwnd: HWND) {
    let mut count: u32 = 0;
    let item_size = std::mem::size_of::<RAWINPUTDEVICELIST>() as u32;
    if GetRawInputDeviceList(None, &mut count, item_size) == u32::MAX || count == 0 {
        return;
    }
    let mut list = vec![RAWINPUTDEVICELIST::default(); count as usize];
    let n = GetRawInputDeviceList(Some(list.as_mut_ptr()), &mut count, item_size);
    if n == u32::MAX {
        return;
    }
    let debug = std::env::var_os("BLURT_DEBUG_KEYS").is_some();
    for dev in &list[..n as usize] {
        if dev.dwType != RIM_TYPEHID {
            continue;
        }
        let key_id = dev.hDevice.0 as isize;
        if HID_STATE.with(|s| s.borrow().devices.contains_key(&key_id)) {
            continue;
        }
        let mut info = RID_DEVICE_INFO {
            cbSize: std::mem::size_of::<RID_DEVICE_INFO>() as u32,
            ..Default::default()
        };
        let mut info_size = info.cbSize;
        if GetRawInputDeviceInfoW(
            Some(dev.hDevice),
            RIDI_DEVICEINFO,
            Some((&mut info as *mut RID_DEVICE_INFO).cast()),
            &mut info_size,
        ) == u32::MAX
            || info.dwType != RIM_TYPEHID
        {
            continue;
        }
        let Some(spec) = inspect_hid_device(dev.hDevice) else {
            continue;
        };
        if !spec.targets.is_empty() {
            let hid = info.Anonymous.hid;
            if debug {
                eprintln!(
                    "dictation: hid fn device vid={:#06x} pid={:#06x} tlc=({:#06x},{:#06x}) targets={}",
                    hid.dwVendorId,
                    hid.dwProductId,
                    hid.usUsagePage,
                    hid.usUsage,
                    spec.targets.len()
                );
            }
            register_tlc(hwnd, hid.usUsagePage, hid.usUsage);
        }
        HID_STATE.with(|s| {
            s.borrow_mut().devices.entry(key_id).or_insert(spec);
        });
    }
}

unsafe extern "system" fn raw_wnd_proc(hwnd: HWND, msg: u32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    match msg {
        WM_INPUT => {
            handle_raw_input(HRAWINPUT(lparam.0 as _));
            DefWindowProcW(hwnd, msg, wparam, lparam)
        }
        WM_INPUT_DEVICE_CHANGE => {
            let hdev = lparam.0;
            if wparam.0 as u32 == GIDC_REMOVAL {
                let any_down = HID_STATE.with(|s| {
                    let mut st = s.borrow_mut();
                    st.devices.remove(&hdev);
                    st.devices.values().any(|d| d.targets.iter().any(|t| t.down))
                });
                emit_fn_state(
                    FN_SRC_HID,
                    any_down,
                    windows::Win32::System::SystemInformation::GetTickCount(),
                );
            } else if wparam.0 as u32 == GIDC_ARRIVAL {
                scan_hid_devices(hwnd);
            }
            LRESULT(0)
        }
        _ => DefWindowProcW(hwnd, msg, wparam, lparam),
    }
}

unsafe fn handle_raw_input(hraw: HRAWINPUT) {
    let header_size = std::mem::size_of::<RAWINPUTHEADER>() as u32;
    let mut size: u32 = 0;
    if GetRawInputData(hraw, RID_INPUT, None, &mut size, header_size) == u32::MAX || size < header_size {
        return;
    }
    let mut words = vec![0u64; (size as usize).div_ceil(8)];
    let got = GetRawInputData(hraw, RID_INPUT, Some(words.as_mut_ptr().cast()), &mut size, header_size);
    if got == u32::MAX || got < header_size {
        return;
    }
    let raw = &*(words.as_ptr() as *const RAWINPUT);
    if raw.header.dwType != RIM_TYPEHID.0 {
        return;
    }
    let hdev = raw.header.hDevice;
    let key_id = hdev.0 as isize;
    let hid = &raw.data.hid;
    let rep_len = hid.dwSizeHid as usize;
    let rep_count = hid.dwCount as usize;
    if rep_len == 0 || rep_count == 0 {
        return;
    }
    let base = words.as_ptr() as *const u8;
    let data_ptr = hid.bRawData.as_ptr();
    let offset = data_ptr as usize - base as usize;
    let total = match rep_len.checked_mul(rep_count).and_then(|n| offset.checked_add(n)) {
        Some(end) if end <= got as usize => rep_len * rep_count,
        _ => return,
    };
    let reports = std::slice::from_raw_parts(data_ptr, total);

    let transitions: Vec<bool> = HID_STATE.with(|s| {
        let mut st = s.borrow_mut();
        if !st.devices.contains_key(&key_id) {
            let spec = inspect_hid_device(hdev).unwrap_or(HidDeviceSpec {
                preparsed: Vec::new(),
                targets: Vec::new(),
                max_usages: 32,
            });
            st.devices.insert(key_id, spec);
        }
        let others_down = st
            .devices
            .iter()
            .any(|(&id, d)| id != key_id && d.targets.iter().any(|t| t.down));
        let Some(spec) = st.devices.get_mut(&key_id) else {
            return Vec::new();
        };
        if spec.targets.is_empty() {
            return Vec::new();
        }
        let mut prev_any = others_down || spec.targets.iter().any(|t| t.down);
        let mut out = Vec::new();
        let ppd = PHIDP_PREPARSED_DATA(spec.preparsed.as_ptr() as isize);
        let mut usages = vec![USAGE_AND_PAGE::default(); spec.max_usages.max(32)];
        for report in reports.chunks_exact(rep_len) {
            let rep_id = report[0];
            if !spec.targets.iter().any(|t| t.report_id == 0 || t.report_id == rep_id) {
                continue;
            }
            let mut len = usages.len() as u32;
            let mut status = HidP_GetUsagesEx(HidP_Input, None, usages.as_mut_ptr(), &mut len, ppd, report);
            if status == HIDP_STATUS_BUFFER_TOO_SMALL && (len as usize) > usages.len() && (len as usize) <= 4096 {
                usages.resize(len as usize, USAGE_AND_PAGE::default());
                status = HidP_GetUsagesEx(HidP_Input, None, usages.as_mut_ptr(), &mut len, ppd, report);
            }
            if status != HIDP_STATUS_SUCCESS {
                continue;
            }
            let active = &usages[..(len as usize).min(usages.len())];
            let mut changed = false;
            for t in &mut spec.targets {
                if t.report_id != 0 && t.report_id != rep_id {
                    continue;
                }
                let now_down = active.iter().any(|u| u.UsagePage == t.usage_page && u.Usage == t.usage);
                if now_down != t.down {
                    t.down = now_down;
                    changed = true;
                }
            }
            if changed {
                let now_any = others_down || spec.targets.iter().any(|t| t.down);
                if now_any != prev_any {
                    prev_any = now_any;
                    out.push(now_any);
                }
            }
        }
        out
    });
    if !transitions.is_empty() {
        let tick = windows::Win32::System::SystemInformation::GetTickCount();
        for down in transitions {
            emit_fn_state(FN_SRC_HID, down, tick);
        }
    }
}

/// Enter and Esc while a voice edit's rewrite is shown (edit.rs `PreviewKeys`).
static PREVIEW: std::sync::Mutex<PreviewKeys> = std::sync::Mutex::new(PreviewKeys::new());

fn front_window() -> isize {
    unsafe { GetForegroundWindow() }.0 as isize
}

/// Enter applies and Esc discards from now on, until something else is typed or clicked or another window comes to the front.
/// `touches`: when the window in front and its text were last known to be the edit's.
pub fn hold_preview(touches: u64) -> bool {
    PREVIEW.lock().map(|mut p| p.hold(front_window(), touches)).is_ok()
}

/// Esc while a take is only recognized: it reaches the app too, there is nothing to hold (keys_linux.rs has to).
pub fn hold_escape(_app: &tauri::AppHandle, _who: &'static str, _on: bool) {}

pub fn preview_held() -> bool {
    PREVIEW.lock().is_ok_and(|p| p.holds(front_window(), super::edit::touches()))
}

pub fn release_preview() {
    if let Ok(mut p) = PREVIEW.lock() {
        p.release();
    }
}

/// The key is the preview's: it doesn't reach the app, nor the trigger.
fn preview_key(k: &KBDLLHOOKSTRUCT, down: bool) -> bool {
    let alone = || ![0x10, 0x11, 0x12, vk::LWIN as i32, vk::RWIN as i32].into_iter().any(held);
    let Ok(mut p) = PREVIEW.lock() else { return false };
    match p.key(k.vkCode, down, alone(), k.time, front_window(), super::edit::touches()) {
        Kept::No => false,
        Kept::Yes => true,
        Kept::Apply => super::engine::preview_key(true),
        Kept::Discard => super::engine::preview_key(false),
    }
}

/// The hook's thread, for `watch_clicks`, and whether clicks are heard now.
static THREAD: std::sync::atomic::AtomicU32 = std::sync::atomic::AtomicU32::new(0);
static CLICKS: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
const WM_WATCH_CLICKS: u32 = WM_APP + 1;

/// Hear the mouse's buttons too, or stop: only while a voice edit could take back what is at the cursor (a click moves it). A
/// mouse hook sees every move of the pointer, so it isn't left standing.
pub fn watch_clicks(on: bool) {
    static ASKED: std::sync::atomic::AtomicBool = std::sync::atomic::AtomicBool::new(false);
    use std::sync::atomic::Ordering::SeqCst;
    let thread = THREAD.load(SeqCst);
    if thread == 0 || ASKED.swap(on, SeqCst) == on {
        return;
    }
    if unsafe { PostThreadMessageW(thread, WM_WATCH_CLICKS, WPARAM(on as usize), LPARAM(0)) }.is_err() {
        ASKED.store(!on, SeqCst);
    }
}

pub fn hears_clicks() -> bool {
    CLICKS.load(std::sync::atomic::Ordering::SeqCst)
}

unsafe extern "system" fn mouse_proc(code: i32, wparam: WPARAM, lparam: LPARAM) -> LRESULT {
    if code >= 0 && matches!(wparam.0 as u32, WM_LBUTTONDOWN | WM_RBUTTONDOWN | WM_MBUTTONDOWN | WM_XBUTTONDOWN) {
        let m = &*(lparam.0 as *const MSLLHOOKSTRUCT);
        // a button on the island isn't a click into the app (the window under it is the web view's: its root is ours)
        let mut pid = 0u32;
        GetWindowThreadProcessId(GetAncestor(WindowFromPoint(m.pt), GA_ROOT), Some(&mut pid));
        if pid != std::process::id() {
            super::edit::click();
        }
    }
    CallNextHookEx(None, code, wparam, lparam)
}

/// A shortcut's key (hotkeys.rs) as the hook reports it.
pub use super::trigger::vk::of as code_of;

/// Send (vk, key_up, extended) presses, tagged so the hook skips them.
pub fn send_keys(keys: &[(u16, bool, bool)]) -> bool {
    let inputs: Vec<INPUT> = keys
        .iter()
        .map(|&(vk, up, ext)| {
            let mut flags = KEYBD_EVENT_FLAGS(0);
            if up {
                flags |= KEYEVENTF_KEYUP;
            }
            if ext {
                flags |= KEYEVENTF_EXTENDEDKEY;
            }
            INPUT {
                r#type: INPUT_KEYBOARD,
                Anonymous: INPUT_0 {
                    ki: KEYBDINPUT {
                        wVk: VIRTUAL_KEY(vk),
                        wScan: 0,
                        dwFlags: flags,
                        time: 0,
                        dwExtraInfo: INJECT_TAG,
                    },
                },
            }
        })
        .collect();
    let n = unsafe { SendInput(&inputs, std::mem::size_of::<INPUT>() as i32) };
    n as usize == inputs.len()
}

/// The double-tap window: the system's double-click time, 0.3–0.5 s (as on the Mac).
pub fn double_tap_window() -> f64 {
    let ms = unsafe { windows::Win32::UI::Input::KeyboardAndMouse::GetDoubleClickTime() };
    (ms as f64 / 1000.0).clamp(0.3, 0.5)
}

/// Seconds since boot, the hook's clock (for events the app makes itself, e.g. a timer).
pub fn now() -> f64 {
    // GetTickCount, not ...64: the hook's `time` is the same 32-bit clock
    unsafe { windows::Win32::System::SystemInformation::GetTickCount() as f64 / 1000.0 }
}
