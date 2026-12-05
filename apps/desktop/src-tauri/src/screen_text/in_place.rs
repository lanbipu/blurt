//! In-place display mode for Alt+Shift+T screen text translation (port of the Mac's `BlurtCore/ScreenTextInPlace.swift`):
//! 4-pass translation alignment onto `ScreenTextDocument` geometry, non-overlapping expansion bounds with table
//! gridline clamping, direct BGRA background/foreground RGB sampling with WCAG 2.1 contrast enforcement, and
//! interleaved line/sentence bilingual comparison pairs. Pure logic with zero window/UI dependencies.

use std::collections::HashMap;

use serde::{Deserialize, Serialize};

use super::grab::Grab;
use super::rules::{is_cjk, marker, BlockKind, Rect, ScreenTextBlock, ScreenTextDocument, ScreenTextSegment};

/// Normalized sRGB color (0..=1 per channel).
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct ScreenTextColor {
    pub r: f64,
    pub g: f64,
    pub b: f64,
}

impl ScreenTextColor {
    pub const DARK_INK: Self = Self { r: 20.0 / 255.0, g: 20.0 / 255.0, b: 22.0 / 255.0 };
    pub const LIGHT_INK: Self = Self { r: 244.0 / 255.0, g: 244.0 / 255.0, b: 247.0 / 255.0 };
    pub const WHITE: Self = Self { r: 1.0, g: 1.0, b: 1.0 };
    pub const BLACK: Self = Self { r: 0.0, g: 0.0, b: 0.0 };

    pub fn new(r: f64, g: f64, b: f64) -> Self {
        Self {
            r: r.clamp(0.0, 1.0),
            g: g.clamp(0.0, 1.0),
            b: b.clamp(0.0, 1.0),
        }
    }

    pub fn from_rgb8(r: i32, g: i32, b: i32) -> Self {
        Self::new(r as f64 / 255.0, g as f64 / 255.0, b as f64 / 255.0)
    }

    /// CSS `rgb(r, g, b)` string for the overlay webview.
    pub fn css_rgb(&self) -> String {
        format!(
            "rgb({},{},{})",
            (self.r * 255.0).round() as u8,
            (self.g * 255.0).round() as u8,
            (self.b * 255.0).round() as u8
        )
    }

    /// CSS `rgba(r, g, b, a)` string.
    pub fn css_rgba(&self, alpha: f64) -> String {
        format!(
            "rgba({},{},{},{:.3})",
            (self.r * 255.0).round() as u8,
            (self.g * 255.0).round() as u8,
            (self.b * 255.0).round() as u8,
            alpha.clamp(0.0, 1.0)
        )
    }

    /// WCAG 2.1 relative luminance.
    pub fn luminance(&self) -> f64 {
        fn linear(c: f64) -> f64 {
            if c <= 0.03928 { c / 12.92 } else { ((c + 0.055) / 1.055).powf(2.4) }
        }
        0.2126 * linear(self.r) + 0.7152 * linear(self.g) + 0.0722 * linear(self.b)
    }

    /// WCAG 2.1 contrast ratio (1..=21).
    pub fn contrast(&self, other: Self) -> f64 {
        let (l1, l2) = (self.luminance(), other.luminance());
        (l1.max(l2) + 0.05) / (l1.min(l2) + 0.05)
    }

    /// Linear blend toward `other` (`t = 0` → self, `t = 1` → other).
    pub fn blended(&self, other: Self, t: f64) -> Self {
        let k = t.clamp(0.0, 1.0);
        Self::new(
            self.r + (other.r - self.r) * k,
            self.g + (other.g - self.g) * k,
            self.b + (other.b - self.b) * k,
        )
    }

    /// HSV saturation (0..=1), used to distinguish colored UI buttons/badges from neutral surfaces.
    pub fn saturation(&self) -> f64 {
        let hi = self.r.max(self.g.max(self.b));
        let lo = self.r.min(self.g.min(self.b));
        if hi > 0.001 { (hi - lo) / hi } else { 0.0 }
    }
}

/// Sampled background and ink colors for one patch, with WCAG contrast already enforced.
#[derive(Clone, Copy, Debug, PartialEq, Serialize, Deserialize)]
pub struct SampledColors {
    pub background: ScreenTextColor,
    pub foreground: ScreenTextColor,
    pub is_complex_background: bool,
    pub contrast_ratio: f64,
}

impl SampledColors {
    pub fn new(background: ScreenTextColor, foreground: ScreenTextColor, is_complex_background: bool) -> Self {
        Self {
            background,
            foreground,
            is_complex_background,
            contrast_ratio: background.contrast(foreground),
        }
    }
}

/// Direct color sampler over a top-down BGRA8 [`Grab`] (no image re-decoding or copy).
pub struct PixelBuffer<'a> {
    pub width: usize,
    pub height: usize,
    bgra: &'a [u8],
}

impl<'a> PixelBuffer<'a> {
    pub fn from_grab(g: &'a Grab) -> Option<Self> {
        let (w, h) = (g.w as usize, g.h as usize);
        if w == 0 || h == 0 || g.bgra.len() < w * h * 4 {
            return None;
        }
        Some(Self { width: w, height: h, bgra: &g.bgra })
    }

    #[inline]
    fn rgb(&self, x: usize, y: usize) -> (i32, i32, i32) {
        let idx = (y * self.width + x) * 4;
        // BGRA8 → (R, G, B)
        (self.bgra[idx + 2] as i32, self.bgra[idx + 1] as i32, self.bgra[idx] as i32)
    }

    /// Samples background and foreground ink colors around and inside `box_r` (pixels, top-left origin).
    pub fn sample_colors(&self, box_r: Rect, min_contrast: f64) -> SampledColors {
        let w = self.width as i64;
        let h = self.height as i64;
        let x0 = (box_r.min_x().floor() as i64).clamp(0, w - 1) as usize;
        let y0 = (box_r.min_y().floor() as i64).clamp(0, h - 1) as usize;
        let x1 = (box_r.max_x().ceil() as i64).clamp(x0 as i64, w - 1) as usize;
        let y1 = (box_r.max_y().ceil() as i64).clamp(y0 as i64, h - 1) as usize;
        let bw = (x1 - x0 + 1).max(1);
        let bh = (y1 - y0 + 1).max(1);

        // 1. Border ring (1–3 px outside box)
        let mut ring: Vec<(i32, i32, i32)> = Vec::new();
        let ring_step_x = (bw / 48).max(1);
        let ring_step_y = (bh / 24).max(1);
        for d in [1usize, 2, 3] {
            if let Some(top_y) = y0.checked_sub(d) {
                let mut x = x0;
                while x <= x1 {
                    ring.push(self.rgb(x, top_y));
                    x += ring_step_x;
                }
            }
            let bot_y = y1 + d;
            if bot_y < self.height {
                let mut x = x0;
                while x <= x1 {
                    ring.push(self.rgb(x, bot_y));
                    x += ring_step_x;
                }
            }
            if let Some(left_x) = x0.checked_sub(d) {
                let mut y = y0;
                while y <= y1 {
                    ring.push(self.rgb(left_x, y));
                    y += ring_step_y;
                }
            }
            let right_x = x1 + d;
            if right_x < self.width {
                let mut y = y0;
                while y <= y1 {
                    ring.push(self.rgb(right_x, y));
                    y += ring_step_y;
                }
            }
        }

        // Strided interior samples (capped ~2500)
        let area = bw * bh;
        let step = ((area as f64 / 2500.0).sqrt() as usize).max(1);
        let mut interior: Vec<(i32, i32, i32)> = Vec::with_capacity(area.min(3000));
        let mut y = y0;
        while y <= y1 {
            let mut x = x0;
            while x <= x1 {
                interior.push(self.rgb(x, y));
                x += step;
            }
            y += step;
        }

        // Background color: clear interior majority wins (buttons/pills/badges/table cells); else ring + strided interior.
        let interior_mode = mode_cluster(&interior);
        let bg = if let Some((col, _share)) = interior_mode.filter(|(_, sh)| interior.len() >= 64 && *sh >= 0.45) {
            col
        } else if ring.is_empty() {
            interior_mode.map(|(c, _)| c).unwrap_or(ScreenTextColor::WHITE)
        } else {
            let stride = (interior.len() / ring.len().max(1)).max(1);
            let mut combined = ring.clone();
            let mut idx = 0;
            while idx < interior.len() {
                combined.push(interior[idx]);
                idx += stride;
            }
            mode_cluster(&combined).map(|(c, _)| c).unwrap_or(ScreenTextColor::WHITE)
        };

        // Background complexity: 85th-percentile trimmed RMS of ring vs bg; solid colored buttons have high interiorBgShare.
        let br = (bg.r * 255.0).round() as i32;
        let bg_g = (bg.g * 255.0).round() as i32;
        let bb = (bg.b * 255.0).round() as i32;
        let interior_bg_share = if interior.is_empty() {
            1.0
        } else {
            let near = interior
                .iter()
                .filter(|&&(r, g, b)| {
                    let (dr, dg, db) = (r - br, g - bg_g, b - bb);
                    dr * dr + dg * dg + db * db <= 24 * 24
                })
                .count();
            near as f64 / interior.len() as f64
        };
        let variance_src = if ring.len() >= 12 { &ring } else { &interior };
        let is_complex = if variance_src.is_empty() {
            false
        } else {
            let (bg_rf, bg_gf, bg_bf) = (bg.r * 255.0, bg.g * 255.0, bg.b * 255.0);
            let mut sq_dists: Vec<f64> = variance_src
                .iter()
                .map(|&(r, g, b)| {
                    let (dr, dg, db) = (r as f64 - bg_rf, g as f64 - bg_gf, b as f64 - bg_bf);
                    dr * dr + dg * dg + db * db
                })
                .collect();
            sq_dists.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
            let keep = ((sq_dists.len() as f64 * 0.85) as usize).max(1);
            let mean_sq = sq_dists[..keep].iter().sum::<f64>() / keep as f64;
            mean_sq.sqrt() > 22.0 && interior_bg_share < 0.62
        };

        // 2. Foreground ink: interior pixels ≥ 38 RGB units from bg; top 35% strongest stroke pixels → mode.
        let (bg_rf, bg_gf, bg_bf) = (bg.r * 255.0, bg.g * 255.0, bg.b * 255.0);
        let min_ink_sq = 38.0 * 38.0;
        let mut ink_candidates: Vec<((i32, i32, i32), f64)> = Vec::with_capacity(interior.len() / 3);
        for &p in &interior {
            let (dr, dg, db) = (p.0 as f64 - bg_rf, p.1 as f64 - bg_gf, p.2 as f64 - bg_bf);
            let sq = dr * dr + dg * dg + db * db;
            if sq >= min_ink_sq {
                ink_candidates.push((p, sq));
            }
        }
        let raw_ink = if ink_candidates.is_empty() {
            None
        } else {
            ink_candidates.sort_by(|a, b| b.1.partial_cmp(&a.1).unwrap_or(std::cmp::Ordering::Equal));
            let strong_count = ((ink_candidates.len() as f64 * 0.35).ceil() as usize).max(1);
            let strong: Vec<(i32, i32, i32)> = ink_candidates[..strong_count].iter().map(|(p, _)| *p).collect();
            mode_cluster(&strong).map(|(c, _)| c)
        };

        // Saturated colored UI buttons/badges (e.g. blue/teal buttons with crisp white text, contrast >= 3.2):
        // preserve white-on-color polarity instead of inverting white button labels into black.
        let fg = if let Some(ink) = raw_ink {
            if ink.luminance() >= 0.80
                && bg.saturation() >= 0.40
                && bg.contrast(ScreenTextColor::WHITE) >= 3.2
                && bg.contrast(ScreenTextColor::WHITE) < min_contrast
            {
                ScreenTextColor::WHITE
            } else {
                ensure_contrast(Some(ink), bg, min_contrast)
            }
        } else {
            ensure_contrast(None, bg, min_contrast)
        };

        SampledColors::new(bg, fg, is_complex)
    }

    /// Finds the first vertical divider line (e.g. a table column border) strictly between `x_start` and `x_end`.
    pub fn first_vertical_divider(
        &self,
        x_start: f64,
        x_end: f64,
        y_min: f64,
        y_max: f64,
        bg: ScreenTextColor,
    ) -> Option<f64> {
        if self.width == 0 || self.height == 0 {
            return None;
        }
        let sx_i = (x_start.ceil() as i64).max(0);
        let ex_i = (x_end.floor() as i64).min(self.width as i64 - 1);
        if sx_i > ex_i {
            return None;
        }
        let sy_i = ((y_min.floor() as i64) - 4).max(0);
        let ey_i = ((y_max.ceil() as i64) + 4).min(self.height as i64 - 1);
        if sy_i > ey_i {
            return None;
        }
        let (sx, ex, sy, ey) = (sx_i as usize, ex_i as usize, sy_i as usize, ey_i as usize);
        let span = ey - sy + 1;
        if span < 8 {
            return None;
        }
        let step_y = (span / 24).max(1);
        let (bg_r, bg_g, bg_b) = (bg.r * 255.0, bg.g * 255.0, bg.b * 255.0);
        for x in sx..=ex {
            let (mut hits, mut total) = (0usize, 0usize);
            let mut y = sy;
            while y <= ey {
                let (r, g, b) = self.rgb(x, y);
                let (dr, dg, db) = (r as f64 - bg_r, g as f64 - bg_g, b as f64 - bg_b);
                if dr * dr + dg * dg + db * db >= 18.0 * 18.0 {
                    hits += 1;
                }
                total += 1;
                y += step_y;
            }
            if total > 0 && (hits as f64 / total as f64) >= 0.70 {
                return Some(x as f64);
            }
        }
        None
    }

    /// Finds the first horizontal divider line (e.g. a table row border) strictly between `y_start` and `y_end`.
    pub fn first_horizontal_divider(
        &self,
        y_start: f64,
        y_end: f64,
        x_min: f64,
        x_max: f64,
        bg: ScreenTextColor,
    ) -> Option<f64> {
        if self.width == 0 || self.height == 0 {
            return None;
        }
        let sy_i = (y_start.ceil() as i64).max(0);
        let ey_i = (y_end.floor() as i64).min(self.height as i64 - 1);
        if sy_i > ey_i {
            return None;
        }
        let sx_i = (x_min.floor() as i64).max(0);
        let ex_i = (x_max.ceil() as i64).min(self.width as i64 - 1);
        if sx_i > ex_i {
            return None;
        }
        let (sy, ey, sx, ex) = (sy_i as usize, ey_i as usize, sx_i as usize, ex_i as usize);
        let span = ex - sx + 1;
        if span < 16 {
            return None;
        }
        let step_x = (span / 32).max(1);
        let (bg_r, bg_g, bg_b) = (bg.r * 255.0, bg.g * 255.0, bg.b * 255.0);
        for y in sy..=ey {
            let (mut hits, mut total) = (0usize, 0usize);
            let mut x = sx;
            while x <= ex {
                let (r, g, b) = self.rgb(x, y);
                let (dr, dg, db) = (r as f64 - bg_r, g as f64 - bg_g, b as f64 - bg_b);
                if dr * dr + dg * dg + db * db >= 18.0 * 18.0 {
                    hits += 1;
                }
                total += 1;
                x += step_x;
            }
            if total > 0 && (hits as f64 / total as f64) >= 0.70 {
                return Some(y as f64);
            }
        }
        None
    }
}

fn mode_cluster(samples: &[(i32, i32, i32)]) -> Option<(ScreenTextColor, f64)> {
    if samples.is_empty() {
        return None;
    }
    let mut counts: HashMap<i32, usize> = HashMap::new();
    let (mut best_bin, mut best_count) = (0i32, 0usize);
    for &(r, g, b) in samples {
        let key = ((r >> 3) << 10) | ((g >> 3) << 5) | (b >> 3);
        let c = counts.entry(key).and_modify(|v| *v += 1).or_insert(1);
        if *c > best_count {
            best_count = *c;
            best_bin = key;
        }
    }
    let cr = ((best_bin >> 10) & 31) * 8 + 4;
    let cg = ((best_bin >> 5) & 31) * 8 + 4;
    let cb = (best_bin & 31) * 8 + 4;
    let (mut sr, mut sg, mut sb, mut n) = (0i64, 0i64, 0i64, 0i64);
    for &(r, g, b) in samples {
        let (dr, dg, db) = (r - cr, g - cg, b - cb);
        if dr * dr + dg * dg + db * db <= 24 * 24 {
            sr += r as i64;
            sg += g as i64;
            sb += b as i64;
            n += 1;
        }
    }
    let color = if n > 0 {
        ScreenTextColor::from_rgb8((sr / n) as i32, (sg / n) as i32, (sb / n) as i32)
    } else {
        ScreenTextColor::from_rgb8(cr, cg, cb)
    };
    Some((color, n as f64 / samples.len() as f64))
}

/// Guarantees `contrast(fg, bg) >= min_contrast` while preserving original ink hue & polarity when possible.
pub fn ensure_contrast(ink: Option<ScreenTextColor>, bg: ScreenTextColor, min_contrast: f64) -> ScreenTextColor {
    let dark_c = bg.contrast(ScreenTextColor::DARK_INK);
    let light_c = bg.contrast(ScreenTextColor::LIGHT_INK);
    let best_neutral = if dark_c.max(light_c) >= min_contrast {
        if dark_c >= light_c { ScreenTextColor::DARK_INK } else { ScreenTextColor::LIGHT_INK }
    } else if bg.contrast(ScreenTextColor::BLACK) >= bg.contrast(ScreenTextColor::WHITE) {
        ScreenTextColor::BLACK
    } else {
        ScreenTextColor::WHITE
    };
    let Some(ink) = ink else { return best_neutral };
    if bg.contrast(ink) >= min_contrast {
        return ink;
    }
    let target = if ink.luminance() > bg.luminance() {
        if bg.contrast(ScreenTextColor::LIGHT_INK) >= min_contrast {
            ScreenTextColor::LIGHT_INK
        } else if bg.contrast(ScreenTextColor::WHITE) >= min_contrast {
            ScreenTextColor::WHITE
        } else {
            best_neutral
        }
    } else if bg.contrast(ScreenTextColor::DARK_INK) >= min_contrast {
        ScreenTextColor::DARK_INK
    } else if bg.contrast(ScreenTextColor::BLACK) >= min_contrast {
        ScreenTextColor::BLACK
    } else {
        best_neutral
    };
    let (mut lo, mut hi) = (0.0f64, 1.0f64);
    for _ in 0..10 {
        let mid = (lo + hi) * 0.5;
        if bg.contrast(ink.blended(target, mid)) >= min_contrast {
            hi = mid;
        } else {
            lo = mid;
        }
    }
    ink.blended(target, hi)
}

/// Softer secondary ink color for original lines in Compare mode, preserving WCAG contrast floor.
pub fn muted_ink(fg: ScreenTextColor, bg: ScreenTextColor, blend: f64, min_contrast: f64) -> ScreenTextColor {
    let softened = fg.blended(bg, blend);
    ensure_contrast(Some(softened), bg, min_contrast)
}

/// Intermediate pure alignment output before image color sampling.
#[derive(Clone, Debug, PartialEq)]
pub struct AlignedItem {
    pub kind: BlockKind,
    pub source_text: String,
    pub translated_text: String,
    pub r#box: Rect,
    pub block_box: Rect,
    pub line_height: f64,
    pub first_line_indent: f64,
    pub hanging_indent: f64,
    pub monospaced: bool,
    pub unchanged: bool,
    pub is_table_cell: bool,
    pub row_group_id: i32,
    pub column_index: usize,
    pub is_single_line_hint: bool,
}

/// Render-ready patch sent to `translate.html` (coordinates in grab pixels; frontend scales via `sel / grab`).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct Patch {
    pub kind: BlockKind,
    pub source_text: String,
    pub translated_text: String,
    pub r#box: Rect,
    pub available_box: Rect,
    pub line_height: f64,
    pub first_line_indent: f64,
    pub hanging_indent: f64,
    pub monospaced: bool,
    pub unchanged: bool,
    pub is_table_cell: bool,
    pub is_single_line_hint: bool,
    pub bg_css: String,
    pub fg_css: String,
    pub bg_lum: f64,
    pub is_complex_background: bool,
    #[serde(skip)]
    pub colors: Option<SampledColors>,
}

/// Interleaved `(original, translation)` unit rendered inside Compare mode.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct BilingualPair {
    pub kind: BlockKind,
    pub original: String,
    pub translation: String,
    pub monospaced: bool,
    pub unchanged: bool,
    pub line_height: f64,
}

/// Dominant reading surface for Compare mode (area-weighted median luminance patch background).
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
pub struct CompareSurface {
    pub bg_css: String,
    pub fg_css: String,
    pub muted_css: String,
    pub unchanged_css: String,
    pub divider_css: String,
    pub accent_css: String,
    pub is_dark: bool,
}

pub fn dominant_surface(patches: &[Patch]) -> CompareSurface {
    let mut weighted: Vec<(f64, f64, ScreenTextColor)> = patches
        .iter()
        .filter_map(|p| {
            let c = p.colors?.background;
            let area = (p.r#box.w * p.r#box.h).max(1.0);
            Some((c.luminance(), area, c))
        })
        .collect();
    let bg = if weighted.is_empty() {
        ScreenTextColor::WHITE
    } else {
        weighted.sort_by(|a, b| a.0.partial_cmp(&b.0).unwrap_or(std::cmp::Ordering::Equal));
        let half = weighted.iter().map(|w| w.1).sum::<f64>() * 0.5;
        let mut acc = 0.0;
        let mut picked = weighted[weighted.len() / 2].2;
        for (_, area, c) in &weighted {
            acc += *area;
            if acc >= half {
                picked = *c;
                break;
            }
        }
        picked
    };
    let is_dark = bg.luminance() < 0.35;
    let fg = ensure_contrast(
        Some(if is_dark { ScreenTextColor::LIGHT_INK } else { ScreenTextColor::DARK_INK }),
        bg,
        4.5,
    );
    let muted = muted_ink(fg, bg, 0.38, 4.5);
    let unchanged = muted_ink(fg, bg, 0.18, 4.5);
    let accent = if is_dark {
        ScreenTextColor::from_rgb8(0x61, 0xdb, 0xbd).css_rgba(0.72)
    } else {
        ScreenTextColor::from_rgb8(0x1c, 0xa2, 0x88).css_rgba(0.72)
    };
    CompareSurface {
        bg_css: bg.css_rgb(),
        fg_css: fg.css_rgb(),
        muted_css: muted.css_rgb(),
        unchanged_css: unchanged.css_rgb(),
        divider_css: fg.css_rgba(0.09),
        accent_css: accent,
        is_dark,
    }
}

/// 4-pass alignment ladder mapping `translated` back onto `document` blocks, segments, and table cells.
pub fn align(document: &ScreenTextDocument, translated: &str) -> Vec<AlignedItem> {
    let normalized = normalize_newlines(translated);
    let trimmed = normalized.trim();
    if document.blocks.is_empty() || trimmed.is_empty() {
        return vec![];
    }

    let dst_blocks = split_blocks(trimmed);
    let mut next_row_group = 0i32;

    // Pass 1: exact block count match
    if dst_blocks.len() == document.blocks.len() {
        let mut items = Vec::new();
        for (src_b, dst_b) in document.blocks.iter().zip(&dst_blocks) {
            items.extend(align_block(src_b, dst_b, &mut next_row_group));
        }
        return items;
    }

    // Pass 2: block counts differ, check flat non-empty line match
    let all_segs: Vec<(&ScreenTextBlock, &ScreenTextSegment)> = document
        .blocks
        .iter()
        .flat_map(|b| b.segments.iter().map(move |s| (b, s)))
        .collect();
    let mut flat_lines: Vec<String> = trimmed
        .split('\n')
        .map(String::from)
        .filter(|l| !l.trim().is_empty())
        .collect();
    if flat_lines.len() > all_segs.len() && document.blocks.iter().any(|b| b.kind == BlockKind::List) {
        let regrouped = regroup_list_lines(&flat_lines);
        if regrouped.len() == all_segs.len() {
            flat_lines = regrouped;
        }
    }
    if flat_lines.len() == all_segs.len() {
        let mut items = Vec::new();
        for ((block, seg), dst_line) in all_segs.into_iter().zip(&flat_lines) {
            items.extend(align_segment(seg, block, dst_line, &mut next_row_group));
        }
        return items;
    }

    // Pass 3: single-block document
    if document.blocks.len() == 1 {
        return align_block(&document.blocks[0], trimmed, &mut next_row_group);
    }

    // Pass 4: document-wide fallback onto union_box so nothing is ever lost
    let fallback_h = median_line_height_doc(document);
    let union = document.union_box();
    let same = is_unchanged(&document.text, trimmed);
    vec![AlignedItem {
        kind: BlockKind::Paragraph,
        source_text: document.text.clone(),
        translated_text: trimmed.to_string(),
        r#box: union,
        block_box: union,
        line_height: fallback_h,
        first_line_indent: 0.0,
        hanging_indent: 0.0,
        monospaced: false,
        unchanged: same,
        is_table_cell: false,
        row_group_id: -1,
        column_index: 0,
        is_single_line_hint: false,
    }]
}

/// Computes non-overlapping safe expansion bounds (`available_box`) for each aligned item in grab pixel coordinates.
pub fn compute_available_boxes(items: &[AlignedItem], img_w: f64, img_h: f64) -> Vec<Rect> {
    if items.is_empty() {
        return vec![];
    }
    let gutter_x = 6.0;
    let gutter_y = 2.0;

    items
        .iter()
        .enumerate()
        .map(|(i, item)| {
            let b = item.r#box;
            let min_x = b.min_x().max(0.0);
            let min_y = b.min_y().max(0.0);

            let mut right_limit = (img_w - 4.0).max(min_x + 1.0);
            for (j, other) in items.iter().enumerate() {
                if j == i {
                    continue;
                }
                let same_row = item.is_table_cell
                    && other.is_table_cell
                    && other.row_group_id == item.row_group_id
                    && other.column_index > item.column_index;
                let overlaps_y = other.r#box.min_y() < b.max_y() - 1.0 && other.r#box.max_y() > b.min_y() + 1.0;
                if (same_row || overlaps_y) && other.r#box.min_x() >= b.max_x() - 2.0 {
                    right_limit = right_limit.min(other.r#box.min_x() - gutter_x);
                }
            }
            let wide_block = item.block_box.w >= img_w * 0.55;
            let mut max_x = if item.is_table_cell
                || item.kind == BlockKind::Preformatted
                || (item.is_single_line_hint && !wide_block)
            {
                b.max_x().max(right_limit)
            } else {
                let preferred = if !wide_block {
                    right_limit
                } else {
                    right_limit.min(item.block_box.max_x().max(b.max_x()))
                };
                b.max_x().max(preferred)
            };
            max_x = max_x.max(min_x + 1.0).min(img_w);

            let mut max_y = img_h;
            for (j, other) in items.iter().enumerate() {
                if j == i {
                    continue;
                }
                if other.r#box.min_y() < b.max_y() - (b.h * 0.25).min(4.0) {
                    continue;
                }
                let overlaps_x = other.r#box.min_x() < max_x - 1.0 && other.r#box.max_x() > min_x + 1.0;
                if !overlaps_x {
                    continue;
                }
                max_y = max_y.min(b.max_y().max(other.r#box.min_y() - gutter_y));
            }
            max_y = max_y.max(b.max_y()).min(img_h);
            Rect::new(min_x, min_y, (max_x - min_x).max(1.0), (max_y - min_y).max(1.0))
        })
        .collect()
}

/// Cache of sampled colors & divider-clamped available boxes across progressive partial updates of one capture,
/// avoiding redundant BGRA pixel loops and divider scans every 120 ms when geometry has not changed.
#[derive(Default)]
pub struct ColorCache {
    map: HashMap<ColorCacheKey, (SampledColors, Rect)>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
struct ColorCacheKey {
    bx: u64,
    by: u64,
    bw: u64,
    bh: u64,
    ax: u64,
    ay: u64,
    aw: u64,
    ah: u64,
    table_cell: bool,
}

impl ColorCacheKey {
    #[inline]
    fn bits(v: f64) -> u64 {
        if v == 0.0 { 0.0f64.to_bits() } else { v.to_bits() }
    }

    fn new(box_r: Rect, avail: Rect, table_cell: bool) -> Self {
        Self {
            bx: Self::bits(box_r.x),
            by: Self::bits(box_r.y),
            bw: Self::bits(box_r.w),
            bh: Self::bits(box_r.h),
            ax: Self::bits(avail.x),
            ay: Self::bits(avail.y),
            aw: Self::bits(avail.w),
            ah: Self::bits(avail.h),
            table_cell,
        }
    }
}

/// Builds render-ready patches from pre-aligned items and the captured BGRA [`Grab`].
pub fn build_patches(items: &[AlignedItem], grab: &Grab) -> Vec<Patch> {
    let mut cache = ColorCache::default();
    build_patches_cached(items, grab, &mut cache)
}

/// Builds render-ready patches reusing cached pixel-color sampling and divider clamps across partial updates.
pub fn build_patches_cached(items: &[AlignedItem], grab: &Grab, cache: &mut ColorCache) -> Vec<Patch> {
    if items.is_empty() {
        return vec![];
    }
    let buf = PixelBuffer::from_grab(grab);
    let avail_boxes = compute_available_boxes(items, grab.w as f64, grab.h as f64);
    items
        .iter()
        .zip(avail_boxes)
        .map(|(item, raw_avail)| {
            let key = ColorCacheKey::new(item.r#box, raw_avail, item.is_table_cell);
            let (colors, avail) = if let Some(&cached) = cache.map.get(&key) {
                cached
            } else {
                let mut avail = raw_avail;
                let colors = buf
                    .as_ref()
                    .map(|b| b.sample_colors(item.r#box, 4.5))
                    .unwrap_or_else(|| SampledColors::new(ScreenTextColor::WHITE, ScreenTextColor::DARK_INK, false));
                if item.is_table_cell {
                    if let Some(b) = buf.as_ref() {
                        if avail.max_x() > item.r#box.max_x() + 4.0 {
                            if let Some(vx) = b.first_vertical_divider(
                                item.r#box.max_x() + 2.0,
                                avail.max_x(),
                                item.r#box.min_y(),
                                item.r#box.max_y(),
                                colors.background,
                            ) {
                                let clamped = item.r#box.max_x().max(vx - 4.0);
                                avail.w = (clamped - avail.min_x()).max(1.0);
                            }
                        }
                        if avail.max_y() > item.r#box.max_y() + 4.0 {
                            if let Some(hy) = b.first_horizontal_divider(
                                item.r#box.max_y() + 2.0,
                                avail.max_y(),
                                item.r#box.min_x(),
                                avail.max_x().min(item.r#box.max_x().max(item.r#box.min_x() + 80.0)),
                                colors.background,
                            ) {
                                let clamped = item.r#box.max_y().max(hy - 4.0);
                                avail.h = (clamped - avail.min_y()).max(1.0);
                            }
                        }
                    }
                }
                if cache.map.len() < 512 {
                    cache.map.insert(key, (colors, avail));
                }
                (colors, avail)
            };
            Patch {
                kind: item.kind,
                source_text: item.source_text.clone(),
                translated_text: item.translated_text.clone(),
                r#box: item.r#box,
                available_box: avail,
                line_height: item.line_height,
                first_line_indent: item.first_line_indent,
                hanging_indent: item.hanging_indent,
                monospaced: item.monospaced,
                unchanged: item.unchanged,
                is_table_cell: item.is_table_cell,
                is_single_line_hint: item.is_single_line_hint,
                bg_css: if colors.is_complex_background {
                    colors.background.css_rgba(0.94)
                } else {
                    colors.background.css_rgb()
                },
                fg_css: colors.foreground.css_rgb(),
                bg_lum: colors.background.luminance(),
                is_complex_background: colors.is_complex_background,
                colors: Some(colors),
            }
        })
        .collect()
}

/// Builds interleaved `(original, translation)` pairs from aligned items for Compare mode.
pub fn bilingual_pairs(items: &[AlignedItem]) -> Vec<BilingualPair> {
    let mut out = Vec::new();
    let mut i = 0;
    while i < items.len() {
        let item = &items[i];
        if item.is_table_cell && item.row_group_id >= 0 {
            let gid = item.row_group_id;
            let mut group = vec![item];
            i += 1;
            while i < items.len() && items[i].is_table_cell && items[i].row_group_id == gid {
                group.push(&items[i]);
                i += 1;
            }
            let orig_row = group
                .iter()
                .map(|g| g.source_text.trim())
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join("  |  ");
            let trans_row = group
                .iter()
                .map(|g| g.translated_text.trim())
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
                .join("  |  ");
            if !orig_row.is_empty() || !trans_row.is_empty() {
                let same = group.iter().all(|g| g.unchanged) || is_unchanged(&orig_row, &trans_row);
                out.push(BilingualPair {
                    kind: item.kind,
                    original: orig_row.clone(),
                    translation: if trans_row.is_empty() { orig_row } else { trans_row },
                    monospaced: item.monospaced,
                    unchanged: same,
                    line_height: item.line_height,
                });
            }
            continue;
        }

        let orig = item.source_text.trim();
        let trans = item.translated_text.trim();
        if !orig.is_empty() || !trans.is_empty() {
            let orig_lines: Vec<&str> = orig.split('\n').map(str::trim).filter(|s| !s.is_empty()).collect();
            let trans_lines: Vec<&str> = trans.split('\n').map(str::trim).filter(|s| !s.is_empty()).collect();
            if orig_lines.len() > 1 && orig_lines.len() == trans_lines.len() {
                for (ol, tl) in orig_lines.into_iter().zip(trans_lines) {
                    out.push(BilingualPair {
                        kind: item.kind,
                        original: ol.replace('\t', "  |  "),
                        translation: tl.replace('\t', "  |  "),
                        monospaced: item.monospaced,
                        unchanged: is_unchanged(ol, tl),
                        line_height: item.line_height,
                    });
                }
            } else {
                let orig_sents = if item.kind == BlockKind::Paragraph && !item.unchanged && !orig.is_empty() && !trans.is_empty() {
                    split_sentences(orig)
                } else {
                    vec![]
                };
                let trans_sents = if orig_sents.len() > 1 {
                    split_sentences(trans)
                } else {
                    vec![]
                };
                if orig_sents.len() > 1 && orig_sents.len() == trans_sents.len() {
                    for (os, ts) in orig_sents.into_iter().zip(trans_sents) {
                        let same = is_unchanged(&os, &ts);
                        out.push(BilingualPair {
                            kind: item.kind,
                            original: os.replace('\t', "  |  "),
                            translation: ts.replace('\t', "  |  "),
                            monospaced: item.monospaced,
                            unchanged: same,
                            line_height: item.line_height,
                        });
                    }
                } else {
                    out.push(BilingualPair {
                        kind: item.kind,
                        original: orig.replace('\t', "  |  "),
                        translation: if trans.is_empty() { orig } else { trans }.replace('\t', "  |  "),
                        monospaced: item.monospaced,
                        unchanged: item.unchanged || is_unchanged(orig, trans),
                        line_height: item.line_height,
                    });
                }
            }
        }
        i += 1;
    }
    out
}

// MARK: - Block & segment alignment helpers

fn align_block(block: &ScreenTextBlock, translated_block: &str, next_row_group: &mut i32) -> Vec<AlignedItem> {
    let mut dst_lines: Vec<String> = translated_block
        .split('\n')
        .map(String::from)
        .filter(|l| !l.trim().is_empty())
        .collect();

    if dst_lines.len() != block.segments.len()
        && block.kind == BlockKind::List
        && dst_lines.len() > block.segments.len()
    {
        dst_lines = regroup_list_lines(&dst_lines);
    }

    if dst_lines.len() == block.segments.len() {
        let mut items = Vec::new();
        for (seg, dst_line) in block.segments.iter().zip(&dst_lines) {
            items.extend(align_segment(seg, block, dst_line, next_row_group));
        }
        return items;
    }

    if block.segments.len() == 1 {
        let seg = &block.segments[0];
        if seg.cells.len() > 1
            && dst_lines.len() == seg.cells.len()
            && dst_lines.iter().all(|l| !l.contains('\t'))
        {
            return align_segment(seg, block, &dst_lines.join("\t"), next_row_group);
        }
        let display = strip_synthetic_indent(translated_block, seg.synthetic_indent_spaces);
        let same = is_unchanged(&seg.text, translated_block);
        return vec![AlignedItem {
            kind: block.kind,
            source_text: seg.text.clone(),
            translated_text: display,
            r#box: seg.r#box,
            block_box: block.r#box,
            line_height: seg.line_height,
            first_line_indent: seg.first_line_indent,
            hanging_indent: seg.hanging_indent,
            monospaced: seg.monospaced,
            unchanged: same,
            is_table_cell: false,
            row_group_id: -1,
            column_index: 0,
            is_single_line_hint: false,
        }];
    }

    let btext = block.text();
    let median_h = median_line_height(&block.segments);
    let same = is_unchanged(&btext, translated_block);
    vec![AlignedItem {
        kind: block.kind,
        source_text: btext,
        translated_text: translated_block.to_string(),
        r#box: block.r#box,
        block_box: block.r#box,
        line_height: median_h,
        first_line_indent: 0.0,
        hanging_indent: 0.0,
        monospaced: block.kind == BlockKind::Preformatted,
        unchanged: same,
        is_table_cell: false,
        row_group_id: -1,
        column_index: 0,
        is_single_line_hint: false,
    }]
}

fn align_segment(
    seg: &ScreenTextSegment,
    block: &ScreenTextBlock,
    translated_line: &str,
    next_row_group: &mut i32,
) -> Vec<AlignedItem> {
    if seg.cells.len() > 1 {
        let row_id = *next_row_group;
        *next_row_group += 1;
        let dst_cells = split_table_cells(translated_line, seg.cells.len());
        if dst_cells.len() == seg.cells.len() {
            return seg
                .cells
                .iter()
                .enumerate()
                .zip(dst_cells)
                .map(|((col_idx, src_cell), dst_cell)| {
                    let trimmed = dst_cell.trim();
                    let same = trimmed.is_empty() || is_unchanged(&src_cell.text, trimmed);
                    AlignedItem {
                        kind: block.kind,
                        source_text: src_cell.text.clone(),
                        translated_text: if trimmed.is_empty() {
                            src_cell.text.clone()
                        } else {
                            trimmed.to_string()
                        },
                        r#box: src_cell.r#box,
                        block_box: block.r#box,
                        line_height: seg.line_height,
                        first_line_indent: 0.0,
                        hanging_indent: 0.0,
                        monospaced: seg.monospaced,
                        unchanged: same,
                        is_table_cell: true,
                        row_group_id: row_id,
                        column_index: col_idx,
                        is_single_line_hint: true,
                    }
                })
                .collect();
        }
        let row_text = translated_line.replace('\t', "   ").trim().to_string();
        let same = is_unchanged(&seg.text, translated_line);
        return vec![AlignedItem {
            kind: block.kind,
            source_text: seg.text.clone(),
            translated_text: row_text,
            r#box: seg.r#box,
            block_box: block.r#box,
            line_height: seg.line_height,
            first_line_indent: 0.0,
            hanging_indent: 0.0,
            monospaced: seg.monospaced,
            unchanged: same,
            is_table_cell: false,
            row_group_id: -1,
            column_index: 0,
            is_single_line_hint: true,
        }];
    }

    let display = strip_synthetic_indent(translated_line, seg.synthetic_indent_spaces);
    let same = is_unchanged(&seg.text, translated_line);
    let single_hint = block.kind == BlockKind::Preformatted || seg.row_count == 1;
    vec![AlignedItem {
        kind: block.kind,
        source_text: seg.text.clone(),
        translated_text: display,
        r#box: seg.r#box,
        block_box: block.r#box,
        line_height: seg.line_height,
        first_line_indent: seg.first_line_indent,
        hanging_indent: seg.hanging_indent,
        monospaced: seg.monospaced,
        unchanged: same,
        is_table_cell: false,
        row_group_id: -1,
        column_index: 0,
        is_single_line_hint: single_hint,
    }]
}

fn normalize_newlines(s: &str) -> String {
    s.replace("\r\n", "\n").replace('\r', "\n")
}

fn split_blocks(s: &str) -> Vec<String> {
    let mut blocks = Vec::new();
    let mut current: Vec<&str> = Vec::new();
    for line in s.split('\n') {
        if line.trim().is_empty() {
            if !current.is_empty() {
                blocks.push(current.join("\n"));
                current.clear();
            }
        } else {
            current.push(line);
        }
    }
    if !current.is_empty() {
        blocks.push(current.join("\n"));
    }
    blocks
}

fn split_table_cells(line: &str, expected: usize) -> Vec<String> {
    let by_tab: Vec<String> = line.split('\t').map(String::from).collect();
    if by_tab.len() == expected {
        return by_tab;
    }
    let trimmed = line.trim();
    if by_tab.len() == 1 && !trimmed.is_empty() {
        let mut parts: Vec<String> = Vec::new();
        let bytes = trimmed.as_bytes();
        let mut start = 0usize;
        let mut i = 0usize;
        while i < bytes.len() {
            if bytes[i] == b' ' {
                let run_start = i;
                while i < bytes.len() && bytes[i] == b' ' {
                    i += 1;
                }
                if i - run_start >= 2 {
                    parts.push(trimmed[start..run_start].to_string());
                    start = i;
                }
            } else {
                i += 1;
            }
        }
        parts.push(trimmed[start..].to_string());
        if parts.len() == expected {
            return parts;
        }
    }
    by_tab
}

fn regroup_list_lines(lines: &[String]) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut last_is_list = false;
    for line in lines {
        let trimmed = line.trim();
        let starts_item = marker(trimmed).is_some();
        if let Some(last) = out.last_mut() {
            if last_is_list && !starts_item {
                let sep = match (last.chars().last(), trimmed.chars().next()) {
                    (Some(a), Some(b)) if is_cjk(a) && is_cjk(b) => "",
                    _ => " ",
                };
                last.push_str(sep);
                last.push_str(trimmed);
                continue;
            }
        }
        out.push(line.clone());
        last_is_list = starts_item;
    }
    out
}

fn strip_synthetic_indent(text: &str, spaces: usize) -> String {
    if spaces == 0 {
        return text.trim().to_string();
    }
    let mut removed = 0;
    let mut idx = 0;
    for (i, ch) in text.char_indices() {
        if removed < spaces && (ch == ' ' || ch == '\t') {
            removed += 1;
            idx = i + ch.len_utf8();
        } else {
            break;
        }
    }
    text[idx..].trim().to_string()
}

fn is_unchanged(source: &str, translated: &str) -> bool {
    let squash = |s: &str| s.split_whitespace().collect::<Vec<_>>().join(" ");
    let a = squash(source);
    let b = squash(translated);
    !a.is_empty() && a == b
}

fn median_line_height(segments: &[ScreenTextSegment]) -> f64 {
    let mut hs: Vec<f64> = segments.iter().map(|s| s.line_height).filter(|&h| h > 0.0).collect();
    if hs.is_empty() {
        return 24.0;
    }
    hs.sort_by(|a, b| a.partial_cmp(b).unwrap_or(std::cmp::Ordering::Equal));
    hs[hs.len() / 2]
}

fn median_line_height_doc(doc: &ScreenTextDocument) -> f64 {
    let segs: Vec<ScreenTextSegment> = doc.blocks.iter().flat_map(|b| b.segments.iter().cloned()).collect();
    median_line_height(&segs)
}

const SENTENCE_ABBREVS: &[&str] = &[
    "mr.", "mrs.", "ms.", "dr.", "prof.", "sr.", "jr.", "st.",
    "vs.", "etc.", "fig.", "no.", "vol.", "ch.", "p.", "pp.", "e.g.", "i.e.",
];

/// Sentence splitter for bilingual Compare mode (matching Mac `NLTokenizer(.sentence)` + English abbreviation guard).
pub fn split_sentences(text: &str) -> Vec<String> {
    let lines: Vec<&str> = text.split('\n').map(str::trim).filter(|s| !s.is_empty()).collect();
    if lines.is_empty() {
        return vec![];
    }
    let mut cleaned = lines[0].to_string();
    for next in &lines[1..] {
        let sep = match (cleaned.chars().last(), next.chars().next()) {
            (Some(a), Some(b)) if is_cjk(a) && is_cjk(b) => "",
            _ => " ",
        };
        cleaned.push_str(sep);
        cleaned.push_str(next);
    }

    let chars: Vec<(usize, char)> = cleaned.char_indices().collect();
    let mut raw: Vec<String> = Vec::new();
    let mut start = 0usize;
    let mut idx = 0usize;
    while idx < chars.len() {
        let (_, ch) = chars[idx];
        let is_cjk_end = matches!(ch, '。' | '！' | '？');
        let is_ascii_end = matches!(ch, '.' | '!' | '?');
        if is_cjk_end || is_ascii_end {
            // Skip consecutive terminal marks / closing quotes/brackets
            let mut end_idx = idx + 1;
            while end_idx < chars.len()
                && matches!(chars[end_idx].1, '.' | '!' | '?' | '。' | '！' | '？' | '"' | '\'' | '”' | '’' | ')' | '）' | '」' | '』' | '》')
            {
                end_idx += 1;
            }
            let at_end = end_idx >= chars.len();
            let boundary = if is_cjk_end {
                true
            } else if at_end {
                true
            } else {
                // ASCII `.`/`!`/`?`: require whitespace after closing punctuation (prevents splitting 1.2.3, foo.bar, e.g.com)
                chars[end_idx].1.is_whitespace()
            };
            if boundary {
                let end_byte = if at_end { cleaned.len() } else { chars[end_idx].0 };
                let piece = cleaned[start..end_byte].trim();
                if !piece.is_empty() {
                    raw.push(piece.to_string());
                }
                while end_idx < chars.len() && chars[end_idx].1.is_whitespace() {
                    end_idx += 1;
                }
                start = if end_idx < chars.len() { chars[end_idx].0 } else { cleaned.len() };
                idx = end_idx;
                continue;
            }
        }
        idx += 1;
    }
    if start < cleaned.len() {
        let tail = cleaned[start..].trim();
        if !tail.is_empty() {
            raw.push(tail.to_string());
        }
    }
    if raw.len() <= 1 {
        return raw;
    }
    let mut merged: Vec<String> = Vec::new();
    for piece in raw {
        if let Some(prev) = merged.last_mut() {
            let last_word = prev.split_whitespace().last().unwrap_or("").to_ascii_lowercase();
            if SENTENCE_ABBREVS.contains(&last_word.as_str()) {
                prev.push(' ');
                prev.push_str(&piece);
                continue;
            }
        }
        merged.push(piece);
    }
    merged
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::screen_text::rules::{ScreenTextCell, ScreenTextSegment};

    fn seg(text: &str, r: Rect) -> ScreenTextSegment {
        ScreenTextSegment {
            text: text.into(),
            r#box: r,
            line_height: r.h,
            first_line_indent: 0.0,
            hanging_indent: 0.0,
            synthetic_indent_spaces: 0,
            monospaced: false,
            cells: vec![],
            row_count: 1,
        }
    }

    #[test]
    fn alignment_passes_and_table_recovery() {
        // Table cell alignment + 2-space fallback
        let c1 = ScreenTextCell { text: "Name".into(), r#box: Rect::new(10.0, 10.0, 60.0, 20.0) };
        let c2 = ScreenTextCell { text: "Status".into(), r#box: Rect::new(120.0, 10.0, 70.0, 20.0) };
        let mut s = seg("Name\tStatus", Rect::new(10.0, 10.0, 180.0, 20.0));
        s.cells = vec![c1, c2];
        let doc = ScreenTextDocument {
            image_w: 300.0,
            image_h: 100.0,
            text: "Name\tStatus".into(),
            blocks: vec![ScreenTextBlock {
                kind: BlockKind::Table,
                r#box: Rect::new(10.0, 10.0, 180.0, 20.0),
                segments: vec![s],
            }],
        };
        let items = align(&doc, "名称  状态");
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].translated_text, "名称");
        assert_eq!(items[1].translated_text, "状态");
        assert!(items[0].is_table_cell && items[1].is_table_cell);

        // Single-row newline recovery (model replaced tab with newline)
        let items2 = align(&doc, "名称\n状态");
        assert_eq!(items2.len(), 2);
        assert_eq!(items2[1].translated_text, "状态");
    }

    #[test]
    fn list_regroup_and_unchanged_skip() {
        let doc = ScreenTextDocument {
            image_w: 400.0,
            image_h: 120.0,
            text: "- First\n- v1.2.2".into(),
            blocks: vec![ScreenTextBlock {
                kind: BlockKind::List,
                r#box: Rect::new(10.0, 10.0, 300.0, 60.0),
                segments: vec![
                    seg("- First", Rect::new(10.0, 10.0, 200.0, 22.0)),
                    seg("- v1.2.2", Rect::new(10.0, 40.0, 200.0, 22.0)),
                ],
            }],
        };
        let items = align(&doc, "- 第一项\n续行内容\n- v1.2.2");
        assert_eq!(items.len(), 2);
        assert_eq!(items[0].translated_text, "- 第一项续行内容");
        assert!(!items[0].unchanged);
        assert!(items[1].unchanged);
    }

    #[test]
    fn color_sampling_preserves_white_ink_on_colored_button_and_clamps_dividers() {
        // 200x60 white canvas with a blue (#007AFF) button at (10..110, 10..44) and white text pixels inside,
        // plus a vertical dark divider line at x = 140.
        let (w, h) = (200usize, 60usize);
        let mut bgra = vec![255u8; w * h * 4];
        for y in 10..44 {
            for x in 10..110 {
                let i = (y * w + x) * 4;
                bgra[i] = 0xFF;     // B
                bgra[i + 1] = 0x7A; // G
                bgra[i + 2] = 0x00; // R
                bgra[i + 3] = 0xFF;
            }
        }
        // White glyph strokes inside button (~12% area)
        for y in 18..36 {
            for x in (20..95).step_by(6) {
                let i = (y * w + x) * 4;
                bgra[i] = 255;
                bgra[i + 1] = 255;
                bgra[i + 2] = 255;
            }
        }
        // Vertical dark divider at x = 140
        for y in 0..h {
            let i = (y * w + 140) * 4;
            bgra[i] = 80;
            bgra[i + 1] = 80;
            bgra[i + 2] = 80;
        }
        let grab = Grab { w: w as u32, h: h as u32, bgra };
        let pb = PixelBuffer::from_grab(&grab).unwrap();
        let sc = pb.sample_colors(Rect::new(16.0, 14.0, 86.0, 24.0), 4.5);
        // White text on #007AFF blue button must stay white (not flip to black)
        assert!(sc.foreground.luminance() > 0.9, "fg={:?}", sc.foreground);
        assert!(!sc.is_complex_background);
        let div = pb.first_vertical_divider(112.0, 190.0, 14.0, 38.0, ScreenTextColor::WHITE);
        assert_eq!(div, Some(140.0));

        // Cached patch build matches uncached output identically across repeated partial frames
        let item = AlignedItem {
            kind: BlockKind::Table,
            source_text: "Save".into(),
            translated_text: "保存".into(),
            r#box: Rect::new(16.0, 14.0, 86.0, 24.0),
            block_box: Rect::new(16.0, 14.0, 170.0, 24.0),
            line_height: 24.0,
            first_line_indent: 0.0,
            hanging_indent: 0.0,
            monospaced: false,
            unchanged: false,
            is_table_cell: true,
            row_group_id: 0,
            column_index: 0,
            is_single_line_hint: true,
        };
        let mut cache = ColorCache::default();
        let first = build_patches_cached(&[item.clone()], &grab, &mut cache);
        assert_eq!(cache.map.len(), 1);
        let second = build_patches_cached(&[item], &grab, &mut cache);
        assert_eq!(first, second);
        assert!(first[0].available_box.max_x() <= 136.5);
    }

    #[test]
    fn bilingual_sentence_splitting_respects_abbreviations() {
        let sents = split_sentences("Dr. Smith wrote v1.2.2. It works great!");
        assert_eq!(sents, vec!["Dr. Smith wrote v1.2.2.", "It works great!"]);
        let zh = split_sentences("第一句话。第二句话！");
        assert_eq!(zh, vec!["第一句话。", "第二句话！"]);
    }
}
