import { describe, expect, it } from 'vitest';
import {
  computeFillRect,
  computeSafePad,
  dockToolbar,
  toolbarOverlapBottomInset,
} from '../src/translatecore';

describe('in-place translation overlay geometry', () => {
  const work = { x: 0, y: 0, w: 1920, h: 1040 };
  const bar = { w: 300, h: 34 };

  it('StripDock prefers below right-aligned, then flips above, then docks inside-bottom', () => {
    // Normal mid-screen selection: below, right-aligned
    const mid = { x: 400, y: 200, w: 500, h: 300 };
    expect(dockToolbar(bar, mid, work)).toEqual({ x: 600, y: 508, w: 300, h: 34 });

    // Near bottom edge (no room below): flips above, right-aligned
    const low = { x: 400, y: 760, w: 500, h: 260 };
    expect(dockToolbar(bar, low, work)).toEqual({ x: 600, y: 718, w: 300, h: 34 });

    // Narrow selection near left edge: right-aligned overflows left, so left-align cleanly at anchor.x
    const narrowLeft = { x: 40, y: 200, w: 120, h: 60 };
    expect(dockToolbar(bar, narrowLeft, work)).toEqual({ x: 40, y: 268, w: 300, h: 34 });

    // Subpixel bar dimensions round up so hit-rects never trim right/bottom edges
    expect(dockToolbar({ w: 299.2, h: 33.4 }, mid, work)).toEqual({ x: 600, y: 508, w: 300, h: 34 });

    // Full-height selection (no room below or above): docks inside bottom-right
    const full = { x: 0, y: 0, w: 1920, h: 1040 };
    const inside = dockToolbar(bar, full, work);
    expect(inside.y + inside.h).toBeLessThanOrEqual(work.h - 8);
    expect(inside.y).toBeGreaterThan(full.h - 100);
    expect(toolbarOverlapBottomInset(inside, full)).toBeGreaterThanOrEqual(bar.h + 16);
  });

  it('toolbarOverlapBottomInset is 0 when toolbar sits cleanly outside selection', () => {
    const sel = { x: 400, y: 200, w: 500, h: 300 };
    const outer = { x: 398, y: 198, w: 504, h: 304 };
    const docked = dockToolbar(bar, outer, work);
    expect(toolbarOverlapBottomInset(docked, sel)).toBe(0);
  });

  it('computeSafePad clamps outward padding to 0.45 * gap toward tight neighbors', () => {
    const topLine = { x: 10, y: 10, w: 200, h: 20 };
    const nextLine = { x: 10, y: 32, w: 200, h: 20 }; // 2 px gap below topLine
    const pad = computeSafePad(0, topLine, [topLine, nextLine]);
    expect(pad.top).toBe(1.5);
    expect(pad.bottom).toBeCloseTo(0.9, 5); // 2 * 0.45
    expect(pad.left).toBe(2.0);
    expect(pad.right).toBe(2.0);
  });

  it('computeFillRect clamps erasure + backing inside availRect outer edges', () => {
    const orig = { x: 10, y: 10, w: 80, h: 20 };
    const avail = { x: 10, y: 10, w: 100, h: 24 };
    const draw = { x: 10, y: 10, w: 100, h: 24 };
    const pad = { top: 1.5, bottom: 1.5, left: 2.0, right: 2.0 };
    const fill = computeFillRect(orig, avail, draw, { w: 115, h: 22 }, pad, { w: 400, h: 200 });
    expect(fill.x + fill.w).toBeLessThanOrEqual(avail.x + avail.w);
    expect(fill.y + fill.h).toBeLessThanOrEqual(avail.y + avail.h);
  });
});
