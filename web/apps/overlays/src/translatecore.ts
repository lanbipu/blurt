// Pure geometry helpers for the in-place translation overlay (port of Mac StripDock + ScreenTextPatchesView padding).
import type { CssRect } from './host';

export interface PatchRects {
  orig: CssRect;
  avail: CssRect;
}

export function intersectRect(a: CssRect, b: CssRect): CssRect | null {
  const x0 = Math.max(a.x, b.x);
  const y0 = Math.max(a.y, b.y);
  const x1 = Math.min(a.x + a.w, b.x + b.w);
  const y1 = Math.min(a.y + a.h, b.y + b.h);
  if (x1 <= x0 || y1 <= y0) return null;
  return { x: x0, y: y0, w: x1 - x0, h: y1 - y0 };
}

export function unionRect(a: CssRect, b: CssRect): CssRect {
  const x0 = Math.min(a.x, b.x);
  const y0 = Math.min(a.y, b.y);
  const x1 = Math.max(a.x + a.w, b.x + b.w);
  const y1 = Math.max(a.y + a.h, b.y + b.h);
  return { x: x0, y: y0, w: x1 - x0, h: y1 - y0 };
}

export function scaleRect(r: CssRect, sx: number, sy: number): CssRect {
  return { x: r.x * sx, y: r.y * sy, w: r.w * sx, h: r.h * sy };
}

/**
 * Docks the floating toolbar outside `anchor` (the selection's 2 px outer frame) within `work` (CSS px, y down),
 * matching Mac `StripDock.place`:
 *   1. Below, right-aligned
 *   2. Below, left-aligned
 *   3. Above, right-aligned
 *   4. Above, left-aligned
 *   5. Inside-bottom fallback (when the selection fills the screen vertically)
 */
export function dockToolbar(
  bar: { w: number; h: number },
  anchor: CssRect,
  work: CssRect,
  gap = 8,
  margin = 8,
): CssRect {
  const w = Math.ceil(bar.w);
  const h = Math.ceil(bar.h);
  const minX = work.x + margin;
  const maxX = Math.max(minX, work.x + work.w - margin - w);
  const minY = work.y + margin;
  const maxY = work.y + work.h - margin;
  const clampX = (x: number) => Math.round(Math.min(Math.max(x, minX), maxX));

  const below = Math.round(anchor.y + anchor.h + gap);
  const above = Math.round(anchor.y - gap - h);
  const rightAligned = Math.round(anchor.x + anchor.w - w);
  const leftAligned = Math.round(anchor.x);

  // Try exact (unclamped) placements matching Mac StripDock: below-right -> below-left -> above-right -> above-left
  const exactCandidates = [
    { x: rightAligned, y: below },
    { x: leftAligned, y: below },
    { x: rightAligned, y: above },
    { x: leftAligned, y: above },
  ];
  for (const c of exactCandidates) {
    if (c.x >= minX && c.x <= maxX && c.y >= minY && c.y + h <= maxY) {
      return { x: c.x, y: c.y, w, h };
    }
  }
  // If none fit without clamping X (e.g. narrow selection near an edge), fall back to clamped-X below/above
  if (below >= minY && below + h <= maxY) {
    return { x: clampX(rightAligned), y: below, w, h };
  }
  if (above >= minY && above + h <= maxY) {
    return { x: clampX(rightAligned), y: above, w, h };
  }
  // Inside-bottom fallback: dock near the bottom-right inside the selection, staying clear of the taskbar.
  const y = Math.round(Math.max(minY, Math.min(maxY - h, anchor.y + anchor.h - gap - h)));
  return { x: clampX(anchor.x + anchor.w - w - gap), y, w, h };
}

/** Extra bottom scroll padding for Compare mode when a near-full-screen selection docks the toolbar inside it. */
export function toolbarOverlapBottomInset(bar: CssRect | null, sel: CssRect): number {
  if (!bar) return 0;
  if (!intersectRect(bar, sel)) return 0;
  return Math.max(0, sel.y + sel.h - bar.y + 8);
}

export interface SafePad {
  top: number;
  bottom: number;
  left: number;
  right: number;
}

/**
 * Computes outward erasure padding around `orig` (`<= 1.5` top/bottom, `<= 2.0` left/right), clamped to `0.45 * gap`
 * toward every neighboring patch (including unchanged patches) so erasures never clip adjacent text.
 */
export function computeSafePad(idx: number, orig: CssRect, allCoreRects: CssRect[]): SafePad {
  let top = 1.5;
  let bottom = 1.5;
  let left = 2.0;
  let right = 2.0;
  const oMaxX = orig.x + orig.w;
  const oMaxY = orig.y + orig.h;
  for (let j = 0; j < allCoreRects.length; j++) {
    if (j === idx) continue;
    const other = allCoreRects[j];
    const tMaxX = other.x + other.w;
    const tMaxY = other.y + other.h;
    if (other.x < oMaxX + 2 && tMaxX > orig.x - 2) {
      if (tMaxY <= orig.y + 1) {
        top = Math.min(top, Math.max(0, (orig.y - tMaxY) * 0.45));
      } else if (other.y >= oMaxY - 1) {
        bottom = Math.min(bottom, Math.max(0, (other.y - oMaxY) * 0.45));
      }
    }
    if (other.y < oMaxY + 1 && tMaxY > orig.y - 1) {
      if (tMaxX <= orig.x + 1) {
        left = Math.min(left, Math.max(0, (orig.x - tMaxX) * 0.45));
      } else if (other.x >= oMaxX - 1) {
        right = Math.min(right, Math.max(0, (other.x - oMaxX) * 0.45));
      }
    }
  }
  return { top, bottom, left, right };
}

/** Computes the clamped background erasure box combining the original text erasure and fitted translated text backing. */
export function computeFillRect(
  orig: CssRect,
  avail: CssRect,
  draw: CssRect,
  used: { w: number; h: number },
  pad: SafePad,
  bounds: { w: number; h: number },
): CssRect {
  const eraseX0 = Math.max(0, orig.x - pad.left);
  const eraseY0 = Math.max(0, orig.y - pad.top);
  const erase: CssRect = {
    x: eraseX0,
    y: eraseY0,
    w: Math.max(0, Math.min(bounds.w, orig.x + orig.w + pad.right) - eraseX0),
    h: Math.max(0, Math.min(bounds.h, orig.y + orig.h + pad.bottom) - eraseY0),
  };

  const backX0 = Math.max(0, draw.x - Math.min(pad.left, 1.5));
  const backY0 = Math.max(0, draw.y - Math.min(pad.top, 1.0));
  const backing: CssRect = {
    x: backX0,
    y: backY0,
    w: Math.max(0, Math.min(bounds.w, draw.x + used.w + Math.min(pad.right, 2.0)) - backX0),
    h: Math.max(0, Math.min(bounds.h, draw.y + used.h + Math.min(pad.bottom, 1.5)) - backY0),
  };

  const maxFillX = Math.min(bounds.w, Math.max(orig.x + orig.w + pad.right, avail.x + avail.w));
  const maxFillY = Math.min(bounds.h, Math.max(orig.y + orig.h + pad.bottom, avail.y + avail.h));
  const raw = unionRect(erase, backing);
  const x0 = Math.max(0, raw.x);
  const y0 = Math.max(0, raw.y);
  return {
    x: x0,
    y: y0,
    w: Math.max(1, Math.min(maxFillX, raw.x + raw.w) - x0),
    h: Math.max(1, Math.min(maxFillY, raw.y + raw.h) - y0),
  };
}
