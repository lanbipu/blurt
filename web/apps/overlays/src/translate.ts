// In-place screen translation overlay (Windows & Linux, port of Mac ScreenTextOverlay.swift).
// Renders the frozen selection crop in place, shows a centered "Translating…" pill while OCR/translation run,
// paints Pass-1 safe background erasures + Pass-2 4-phase typography-fitted translated patches, supports Original,
// Compare (interleaved line/sentence original + translation), bare-Alt hold-to-peek, explicit-only Copy, and Close.
import { iconSvg } from '@blurt/icons/core';
import { parseRect } from './geom';
import { EV, connect, params, ready, t, type CssRect } from './host';
import {
  computeFillRect,
  computeSafePad,
  dockToolbar,
  intersectRect,
  scaleRect,
  toolbarOverlapBottomInset,
} from './translatecore';

export interface Patch {
  kind: 'paragraph' | 'list' | 'table' | 'preformatted';
  source_text: string;
  translated_text: string;
  box: CssRect;
  available_box: CssRect;
  line_height: number;
  first_line_indent: number;
  hanging_indent: number;
  monospaced: boolean;
  unchanged: boolean;
  is_table_cell: boolean;
  is_single_line_hint: boolean;
  bg_css: string;
  fg_css: string;
  bg_lum: number;
  is_complex_background: boolean;
}

export interface BilingualPair {
  kind: 'paragraph' | 'list' | 'table' | 'preformatted';
  original: string;
  translation: string;
  monospaced: boolean;
  unchanged: boolean;
  line_height: number;
}

export interface CompareSurface {
  bg_css: string;
  fg_css: string;
  muted_css: string;
  unchanged_css: string;
  divider_css: string;
  accent_css: string;
  is_dark: boolean;
}

type TranslateOp =
  | {
      op: 'patches';
      partial: boolean;
      patches: Patch[];
      pairs: BilingualPair[];
      surface?: CompareSurface | null;
      grabW: number;
      grabH: number;
    }
  | { op: 'still_waiting' }
  | { op: 'peek'; on: boolean };

type Mode = 'translated' | 'original' | 'compare';

const host = await connect('translate');
document.addEventListener('contextmenu', (e) => e.preventDefault());
const $ = <T extends HTMLElement>(s: string) => document.querySelector<T>(s)!;

const stage = $('.stage');
const cropImg = $<HTMLImageElement>('.crop');
const patchesRoot = $('.patches');
const patchesBg = $('.patches-bg');
const patchesFg = $('.patches-fg');
const compareRoot = $('.compare');
const compareScroll = $('.compare-scroll');
const compareFade = $('.compare-fade');
const wash = $('.wash');
const loader = $('.loader');
const loaderLabel = $('.loader-label');
const loaderClose = $<HTMLButtonElement>('.loader-close');
const borderEl = $('.border');
const toolbar = $('.toolbar');
const btnTranslated = $<HTMLButtonElement>('[data-mode="translated"]');
const btnOriginal = $<HTMLButtonElement>('[data-mode="original"]');
const btnCompare = $<HTMLButtonElement>('[data-mode="compare"]');
const btnCopy = $<HTMLButtonElement>('[data-act="copy"]');
const btnClose = $<HTMLButtonElement>('[data-act="close"]');
const measureEl = $('.measure');

const BORDER_PAD = 2;
const fallbackSel: CssRect = {
  x: Math.round(innerWidth * 0.2),
  y: Math.round(innerHeight * 0.2),
  w: Math.round(innerWidth * 0.5),
  h: Math.round(innerHeight * 0.45),
};
const sel: CssRect = parseRect(params.get('sel')) ?? fallbackSel;
const work: CssRect = parseRect(params.get('work')) ?? { x: 0, y: 0, w: innerWidth, h: innerHeight };
const outer: CssRect = {
  x: sel.x - BORDER_PAD,
  y: sel.y - BORDER_PAD,
  w: sel.w + BORDER_PAD * 2,
  h: sel.h + BORDER_PAD * 2,
};

const canPeek = params.get('peek') !== '0';
const showLoadingCancel = params.get('cancel') === '1';

let grabW = Math.max(1, Number(params.get('grabW')) || sel.w);
let grabH = Math.max(1, Number(params.get('grabH')) || sel.h);
let loading = true;
let hasPartial = false;
let mode: Mode = 'translated';
let peeking = false;
let curPatches: Patch[] = [];
let curPairs: BilingualPair[] = [];
let curSurface: CompareSurface = {
  bg_css: 'rgb(255,255,255)',
  fg_css: 'rgb(20,20,22)',
  muted_css: 'rgb(96,96,102)',
  unchanged_css: 'rgb(60,60,64)',
  divider_css: 'rgba(20,20,22,0.09)',
  accent_css: 'rgba(28,162,136,0.72)',
  is_dark: false,
};
let toolbarRect: CssRect | null = null;
let copiedTimer = 0;
let compareBuilt = false;

const px = (n: number) => `${n}px`;
const place = (el: HTMLElement, r: CssRect) =>
  Object.assign(el.style, { left: px(r.x), top: px(r.y), width: px(r.w), height: px(r.h) });

// ------------------------------------------------------------------ initial stage & loading pill

stage.setAttribute('aria-label', t('capture.text.overlay.ax'));
toolbar.setAttribute('aria-label', t('capture.text.overlay.toolbar_ax'));
place(stage, sel);
place(borderEl, outer);

function layoutLoader(text: string) {
  loaderLabel.textContent = text;
  loader.hidden = false;
  loader.classList.remove('compact');
  loader.classList.toggle('cancellable', showLoadingCancel);
  loaderClose.hidden = !showLoadingCancel;
  loader.style.width = '';
  loader.style.height = '';
  loader.style.borderRadius = '';
  const pillW = Math.ceil(loader.offsetWidth);
  const pillH = Math.ceil(loader.offsetHeight);
  if (sel.w >= pillW + 8 && sel.h >= pillH + 4) {
    loader.hidden = false;
    loader.classList.remove('compact');
    loader.removeAttribute('title');
  } else if (sel.w >= 26 && sel.h >= 24) {
    const d = Math.min(26, Math.min(sel.w - 4, sel.h - 2));
    loader.hidden = false;
    loader.classList.add('compact');
    loader.style.width = px(Math.round(d));
    loader.style.height = px(Math.round(d));
    loader.style.borderRadius = px(Math.round(d / 2));
    if (showLoadingCancel) loader.title = t('capture.text.card.close');
  } else {
    loader.hidden = true;
  }
}

if (showLoadingCancel) {
  setBtn(loaderClose, 'x', '', t('capture.text.card.close'));
  loaderClose.addEventListener('click', (e) => {
    e.stopPropagation();
    void host.emit(EV.action, { action: 'translate.close' });
  });
  loader.addEventListener('click', () => {
    if (loader.classList.contains('compact')) {
      void host.emit(EV.action, { action: 'translate.close' });
    }
  });
}

window.addEventListener('keydown', (e) => {
  if (e.key === 'Escape') {
    e.preventDefault();
    void host.emit(EV.action, { action: 'translate.close' });
  }
});

layoutLoader(t('capture.text.translating'));

// ------------------------------------------------------------------ toolbar setup & StripDock

function setBtn(btn: HTMLButtonElement, icon: 'languages' | 'eye' | 'lines' | 'copy' | 'check' | 'x', label: string, tip?: string) {
  btn.innerHTML = label
    ? `${iconSvg(icon, { size: 13, className: 'ic' })}<span>${label}</span>`
    : iconSvg(icon, { size: 13, className: 'ic' });
  if (tip) btn.title = tip;
  else btn.removeAttribute('title');
  btn.setAttribute('aria-label', label || tip || '');
}

function initToolbar() {
  setBtn(btnTranslated, 'languages', t('capture.text.overlay.translated'), t('capture.text.overlay.translated_tip'));
  setBtn(
    btnOriginal,
    'eye',
    t('capture.text.overlay.original'),
    t(canPeek ? 'capture.text.overlay.original_tip' : 'capture.text.overlay.original_tip_plain'),
  );
  setBtn(btnCompare, 'lines', t('capture.text.overlay.compare'), t('capture.text.overlay.compare_tip'));
  setBtn(btnClose, 'x', '', t('capture.text.card.close'));

  // Lock Copy button width to max(copy, copied) so clicking Copy never shifts the toolbar horizontally.
  toolbar.hidden = false;
  toolbar.style.visibility = 'hidden';
  setBtn(btnCopy, 'copy', t('capture.text.overlay.copy'));
  btnCopy.style.width = '';
  const wCopy = Math.ceil(btnCopy.getBoundingClientRect().width);
  setBtn(btnCopy, 'check', t('capture.text.card.copied'));
  const wCopied = Math.ceil(btnCopy.getBoundingClientRect().width);
  setBtn(btnCopy, 'copy', t('capture.text.overlay.copy'));
  btnCopy.style.width = px(Math.max(52, wCopy, wCopied));
  toolbar.hidden = true;
  toolbar.style.visibility = '';
}

initToolbar();

function emitHitRects(): Promise<void> {
  const rects: CssRect[] = [outer];
  if (!toolbar.hidden && toolbarRect) rects.push(toolbarRect);
  return host.emit(EV.hitRects, { rects });
}

function showToolbar() {
  toolbar.hidden = false;
  const r = toolbar.getBoundingClientRect();
  toolbarRect = dockToolbar({ w: r.width, h: r.height }, outer, work, 8, 8);
  Object.assign(toolbar.style, { left: px(toolbarRect.x), top: px(toolbarRect.y) });
  requestAnimationFrame(() => toolbar.classList.add('shown'));
  updateActiveButtons();
  emitHitRects();
}

function effectiveMode(): Mode {
  return mode !== 'original' && peeking ? 'original' : mode;
}

function updateActiveButtons() {
  const active = effectiveMode();
  btnTranslated.classList.toggle('active', active === 'translated');
  btnOriginal.classList.toggle('active', active === 'original');
  btnCompare.classList.toggle('active', active === 'compare');
  btnTranslated.setAttribute('aria-pressed', String(active === 'translated'));
  btnOriginal.setAttribute('aria-pressed', String(active === 'original'));
  btnCompare.setAttribute('aria-pressed', String(active === 'compare'));
}

// ------------------------------------------------------------------ 4-phase typography fitter

const MONO_FAMILY = "'Cascadia Mono', 'Consolas', ui-monospace, 'SFMono-Regular', monospace";
const measureRange = document.createRange();
const fitCache = new Map<string, Fitted>();

interface Fitted {
  size: number;
  lineSpacingRatio: number;
  drawRect: CssRect;
  usedW: number;
  usedH: number;
  truncate: boolean;
  maxLines: number;
  singleLine: boolean;
}

function measureText(
  text: string,
  size: number,
  lineSpacingRatio: number,
  width: number,
  monospaced: boolean,
  firstIndent: number,
  hangIndent: number,
  singleLine: boolean,
): { w: number; h: number } {
  const s = measureEl.style;
  s.fontSize = px(size);
  s.lineHeight = px(size * (1 + lineSpacingRatio));
  s.fontFamily = monospaced ? MONO_FAMILY : '';
  s.paddingLeft = hangIndent > 0 ? px(hangIndent) : '0px';
  s.textIndent = hangIndent > 0 ? px(firstIndent - hangIndent) : firstIndent > 0 ? px(firstIndent) : '0px';
  if (singleLine) {
    s.width = 'auto';
    s.whiteSpace = 'pre';
    s.overflowWrap = 'normal';
    s.wordBreak = 'normal';
  } else {
    s.width = px(width);
    s.whiteSpace = 'pre-wrap';
    s.overflowWrap = 'break-word';
    s.wordBreak = 'break-word';
  }
  measureEl.textContent = text;
  const box = measureEl.getBoundingClientRect();
  if (singleLine || !measureEl.firstChild) {
    return { w: box.width, h: box.height };
  }
  // Measure tight rendered glyph extent via Range so short wrapped patches never erase unrelated UI to the right.
  measureRange.selectNodeContents(measureEl);
  let maxRight = 0;
  for (const rect of Array.from(measureRange.getClientRects())) {
    if (rect.width > 0 || rect.height > 0) {
      maxRight = Math.max(maxRight, rect.right - box.left);
    }
  }
  const tightW = maxRight > 0 ? Math.min(width, maxRight) : box.width;
  return { w: tightW, h: box.height };
}

function fitText(
  text: string,
  orig: CssRect,
  avail: CssRect,
  baseSize: number,
  monospaced: boolean,
  singleLineHint: boolean,
  firstIndent: number,
  hangIndent: number,
): Fitted {
  const cacheKey = [
    text,
    orig.x.toFixed(1),
    orig.y.toFixed(1),
    orig.w.toFixed(1),
    orig.h.toFixed(1),
    avail.x.toFixed(1),
    avail.y.toFixed(1),
    avail.w.toFixed(1),
    avail.h.toFixed(1),
    baseSize.toFixed(2),
    monospaced ? 1 : 0,
    singleLineHint ? 1 : 0,
    firstIndent.toFixed(1),
    hangIndent.toFixed(1),
  ].join('\0');
  const cached = fitCache.get(cacheKey);
  if (cached) return cached;

  const minReadable = Math.min(baseSize, Math.max(9.5, baseSize * 0.72));
  const emergencyMin = Math.min(minReadable, 8.5);
  const origAllowanceH = orig.h + Math.max(2.5, baseSize * 0.22);
  const availW = Math.max(12, avail.w);
  const availH = Math.max(orig.h, avail.h);
  const scales = [1.0, 0.94, 0.88, 0.82, 0.76, 0.72];

  const finish = (
    size: number,
    lineSpacingRatio: number,
    used: { w: number; h: number },
    width: number,
    centerVertically: boolean,
    truncate: boolean,
    singleLine: boolean,
  ): Fitted => {
    const y = centerVertically && used.h < orig.h ? orig.y + (orig.h - used.h) / 2 : orig.y;
    const h = truncate ? availH : Math.min(availH, Math.max(used.h + 1, orig.h));
    const drawW = Number.isFinite(width) ? width : Math.min(availW, Math.ceil(used.w) + 1);
    const lh = size * (1 + lineSpacingRatio);
    const maxLines = Math.max(1, Math.floor(availH / Math.max(1, lh)));
    const result: Fitted = {
      size,
      lineSpacingRatio,
      drawRect: { x: orig.x, y, w: drawW, h },
      usedW: Math.min(drawW, used.w),
      usedH: Math.min(h, used.h),
      truncate,
      maxLines,
      singleLine,
    };
    if (fitCache.size > 400) fitCache.clear();
    fitCache.set(cacheKey, result);
    return result;
  };

  // Phase 0: single-line cells and code lines — try staying on one crisp baseline first.
  if (singleLineHint && !text.includes('\n')) {
    let lastSz = -1;
    for (const factor of scales) {
      const sz = Math.max(minReadable, baseSize * factor);
      if (Math.abs(sz - lastSz) < 0.05) continue;
      lastSz = sz;
      const used = measureText(text, sz, 0.08, availW, monospaced, firstIndent, hangIndent, true);
      if (used.w <= availW && used.h <= origAllowanceH) {
        return finish(sz, 0.08, used, Number.POSITIVE_INFINITY, true, false, true);
      }
    }
  }

  // Phase 1: fit within the original segment height at readable font sizes.
  let lastSz1 = -1;
  let lastSp1 = -1;
  for (let i = 0; i < scales.length; i++) {
    const sz = Math.max(minReadable, baseSize * scales[i]);
    const spacing = i === 0 ? 0.14 : 0.08;
    if (Math.abs(sz - lastSz1) < 0.05 && Math.abs(spacing - lastSp1) < 0.001) continue;
    lastSz1 = sz;
    lastSp1 = spacing;
    const used = measureText(text, sz, spacing, availW, monospaced, firstIndent, hangIndent, false);
    if (used.h <= origAllowanceH) {
      return finish(sz, spacing, used, availW, singleLineHint && used.h <= orig.h, false, false);
    }
  }

  // Phase 2: expand into available empty space below (never invading the next block).
  if (availH > origAllowanceH + 2) {
    let lastSz2 = -1;
    for (const factor of scales) {
      const sz = Math.max(minReadable, baseSize * factor);
      if (Math.abs(sz - lastSz2) < 0.05) continue;
      lastSz2 = sz;
      const used = measureText(text, sz, 0.08, availW, monospaced, firstIndent, hangIndent, false);
      if (used.h <= availH) {
        return finish(sz, 0.08, used, availW, false, false, false);
      }
    }
  }

  // Phase 3: dense expansion down to emergency floor, then clean tail ellipsis inside availH.
  let lastSz3 = -1;
  for (const factor of [0.66, 0.60]) {
    const sz = Math.max(emergencyMin, baseSize * factor);
    if (Math.abs(sz - lastSz3) < 0.05) continue;
    lastSz3 = sz;
    const used = measureText(text, sz, 0.05, availW, monospaced, firstIndent, hangIndent, false);
    if (used.h <= availH) {
      return finish(sz, 0.05, used, availW, false, false, false);
    }
  }
  const clipped = measureText(text, emergencyMin, 0.04, availW, monospaced, firstIndent, hangIndent, false);
  return finish(emergencyMin, 0.04, clipped, availW, false, true, false);
}

// ------------------------------------------------------------------ 2-pass patch rendering

function renderPatches(patches: Patch[]): number {
  patchesBg.textContent = '';
  patchesFg.textContent = '';
  if (!patches.length || sel.w <= 0 || sel.h <= 0 || grabW <= 0 || grabH <= 0) return 0;

  const sx = sel.w / grabW;
  const sy = sel.h / grabH;
  const stageBounds: CssRect = { x: 0, y: 0, w: sel.w, h: sel.h };
  const coreRects = patches.map((p) => scaleRect(p.box, sx, sy));

  const bgFrag = document.createDocumentFragment();
  const fgFrag = document.createDocumentFragment();
  let painted = 0;

  for (let idx = 0; idx < patches.length; idx++) {
    const patch = patches[idx];
    if (patch.unchanged) continue;
    const text = patch.translated_text.trim();
    if (!text) continue;

    const avail = intersectRect(scaleRect(patch.available_box, sx, sy), stageBounds);
    if (!avail || avail.w < 4 || avail.h < 4) continue;
    const orig = intersectRect(coreRects[idx], stageBounds) ?? avail;

    const lineHeightPt = Math.max(9, patch.line_height * sy);
    const baseSize = Math.min(64, Math.max(10, lineHeightPt * 0.82));
    const firstIndent =
      !patch.is_table_cell && !patch.monospaced && patch.first_line_indent > 2
        ? Math.min(avail.w * 0.35, patch.first_line_indent * sx)
        : 0;
    const hangIndent =
      patch.kind === 'list' && patch.hanging_indent > 2
        ? Math.min(avail.w * 0.35, patch.hanging_indent * sx)
        : 0;

    const fit = fitText(
      text,
      orig,
      avail,
      baseSize,
      patch.monospaced,
      patch.is_single_line_hint,
      firstIndent,
      hangIndent,
    );
    const pad = computeSafePad(idx, orig, coreRects);
    const fillRect = computeFillRect(
      orig,
      avail,
      fit.drawRect,
      { w: fit.usedW, h: fit.usedH },
      pad,
      { w: sel.w, h: sel.h },
    );
    const radius = patch.is_complex_background ? 4 : 1.5;

    // Pass 1: background erasure rect
    const bgEl = document.createElement('div');
    bgEl.className = 'patch-bg';
    place(bgEl, fillRect);
    bgEl.style.background = patch.bg_css;
    bgEl.style.borderRadius = px(radius);
    bgFrag.appendChild(bgEl);

    // Pass 2: foreground text clipped strictly inside fillRect
    const clipEl = document.createElement('div');
    clipEl.className = 'patch-clip';
    place(clipEl, fillRect);
    clipEl.style.borderRadius = px(radius);

    const textEl = document.createElement('div');
    textEl.className = 'patch-text';
    if (patch.monospaced) textEl.classList.add('mono');
    if (fit.truncate) {
      textEl.classList.add('clamp');
      textEl.style.webkitLineClamp = String(fit.maxLines);
    }
    textEl.textContent = text;
    Object.assign(textEl.style, {
      left: px(fit.drawRect.x - fillRect.x),
      top: px(fit.drawRect.y - fillRect.y),
      width: px(fit.drawRect.w),
      height: 'auto',
      maxHeight: fit.truncate ? px(fit.drawRect.h) : '',
      whiteSpace: fit.singleLine ? 'pre' : 'pre-wrap',
      overflowWrap: fit.singleLine ? 'normal' : 'break-word',
      wordBreak: fit.singleLine ? 'normal' : 'break-word',
      fontSize: px(fit.size),
      lineHeight: px(fit.size * (1 + fit.lineSpacingRatio)),
      color: patch.fg_css,
      paddingLeft: hangIndent > 0 ? px(hangIndent) : '0px',
      textIndent: hangIndent > 0 ? px(firstIndent - hangIndent) : firstIndent > 0 ? px(firstIndent) : '0px',
    });
    clipEl.appendChild(textEl);
    fgFrag.appendChild(clipEl);
    painted++;
  }

  measureEl.textContent = '';
  patchesBg.appendChild(bgFrag);
  patchesFg.appendChild(fgFrag);
  return painted;
}

// ------------------------------------------------------------------ interleaved Compare mode

function buildCompare() {
  compareScroll.textContent = '';
  compareRoot.style.background = curSurface.bg_css;
  compareRoot.classList.toggle('dark', curSurface.is_dark);

  const sy = grabH > 0 ? sel.h / grabH : 0.5;
  const padX = Math.min(10, Math.max(4, Math.round(sel.w * 0.06)));
  const padY = sel.h < 52 ? 4 : 8;
  const innerGap = sel.h < 52 ? 1.5 : 2.5;
  const pairGap = sel.h < 52 ? 7 : 10;
  const contentW = Math.max(12, sel.w - padX * 2);
  const bottomInset = toolbarOverlapBottomInset(toolbarRect, sel);

  compareScroll.style.padding = `${padY}px ${padX}px ${padY + bottomInset}px ${padX}px`;

  const hs = curPairs
    .map((p) => p.line_height * sy)
    .filter((h) => h > 0)
    .sort((a, b) => a - b);
  const medianLinePt = hs.length ? hs[Math.floor(hs.length / 2)] : 16;
  const baseFontSize = Math.min(15.5, Math.max(11.5, medianLinePt * 0.78));
  const origSize = Math.max(10.5, baseFontSize - 0.5);
  const origLH = origSize + Math.max(1.5, origSize * 0.16);
  const transLH = baseFontSize + Math.max(1.5, baseFontSize * 0.16);
  const showAccent = contentW >= 40;

  const frag = document.createDocumentFragment();
  curPairs.forEach((pair, idx) => {
    const item = document.createElement('div');
    item.className = 'cmp-item';

    if (pair.unchanged) {
      const orig = document.createElement('div');
      orig.className = pair.monospaced ? 'cmp-orig cmp-mono' : 'cmp-orig';
      orig.textContent = pair.original;
      Object.assign(orig.style, {
        fontSize: px(origSize),
        lineHeight: px(origLH),
        color: curSurface.unchanged_css,
      });
      item.appendChild(orig);
    } else {
      const orig = document.createElement('div');
      orig.className = pair.monospaced ? 'cmp-orig cmp-mono' : 'cmp-orig';
      orig.textContent = pair.original;
      Object.assign(orig.style, {
        fontSize: px(origSize),
        lineHeight: px(origLH),
        color: curSurface.muted_css,
        marginBottom: px(innerGap),
      });
      item.appendChild(orig);

      const row = document.createElement('div');
      row.className = showAccent ? 'cmp-trans-row accent' : 'cmp-trans-row';
      if (showAccent) {
        const bar = document.createElement('span');
        bar.className = 'cmp-accent';
        bar.style.background = curSurface.accent_css;
        row.appendChild(bar);
      }
      const trans = document.createElement('div');
      trans.className = pair.monospaced ? 'cmp-trans cmp-mono' : 'cmp-trans';
      trans.textContent = pair.translation;
      Object.assign(trans.style, {
        fontSize: px(baseFontSize),
        lineHeight: px(transLH),
        color: curSurface.fg_css,
      });
      row.appendChild(trans);
      item.appendChild(row);
    }

    if (idx + 1 < curPairs.length) {
      const div = document.createElement('div');
      div.className = 'cmp-div';
      div.style.background = curSurface.divider_css;
      div.style.margin = `${pairGap * 0.5}px 0`;
      item.appendChild(div);
    }
    frag.appendChild(item);
  });

  compareScroll.appendChild(frag);
  compareScroll.scrollTop = 0;

  const fh = Math.min(18, sel.h * 0.35);
  compareFade.style.height = px(fh);
  compareFade.style.background = `linear-gradient(to bottom, color-mix(in srgb, ${curSurface.bg_css} 0%, transparent), ${curSurface.bg_css} 95%)`;
  compareBuilt = true;
  requestAnimationFrame(updateCompareFade);
}

function updateCompareFade() {
  if (compareRoot.hidden) {
    compareFade.hidden = true;
    return;
  }
  const overflows = compareScroll.scrollHeight > compareScroll.clientHeight + 1;
  const below = compareScroll.scrollHeight - compareScroll.scrollTop - compareScroll.clientHeight;
  compareFade.hidden = !(overflows && below > 2 && sel.h >= 28);
}

compareScroll.addEventListener('scroll', updateCompareFade);

// ------------------------------------------------------------------ mode switching & toolbar actions

function setMode(next: Mode) {
  if (loading) return;
  peeking = false;
  stage.classList.remove('peeking');
  mode = next;
  if (next === 'translated') {
    compareRoot.hidden = true;
    patchesRoot.hidden = false;
    patchesRoot.classList.remove('fade-in');
  } else if (next === 'original') {
    compareRoot.hidden = true;
    patchesRoot.hidden = true;
  } else {
    patchesRoot.hidden = true;
    if (!compareBuilt) buildCompare();
    compareRoot.hidden = false;
    requestAnimationFrame(updateCompareFade);
  }
  updateActiveButtons();
}

function handleModeClick(clicked: Mode) {
  if (!peeking && clicked === mode && clicked !== 'translated') {
    setMode('translated');
  } else {
    setMode(clicked);
  }
}

btnTranslated.addEventListener('click', () => handleModeClick('translated'));
btnOriginal.addEventListener('click', () => handleModeClick('original'));
btnCompare.addEventListener('click', () => handleModeClick('compare'));

btnCopy.addEventListener('click', () => {
  if (loading) return;
  void host.emit(EV.action, { action: 'translate.copy' });
  setBtn(btnCopy, 'check', t('capture.text.card.copied'));
  btnCopy.classList.add('copied');
  clearTimeout(copiedTimer);
  copiedTimer = window.setTimeout(() => {
    setBtn(btnCopy, 'copy', t('capture.text.overlay.copy'));
    btnCopy.classList.remove('copied');
  }, 1600);
});

btnClose.addEventListener('click', () => {
  void host.emit(EV.action, { action: 'translate.close' });
});

// ------------------------------------------------------------------ host events

type PatchesMsg = Extract<TranslateOp, { op: 'patches' }>;
let pendingPartialMsg: PatchesMsg | null = null;
let partialRaf = 0;

function applyPartial(msg: PatchesMsg) {
  if (!loading) return;
  grabW = Math.max(1, msg.grabW || grabW);
  grabH = Math.max(1, msg.grabH || grabH);
  curPatches = msg.patches ?? [];
  curPairs = msg.pairs ?? [];
  if (msg.surface) curSurface = msg.surface;
  compareBuilt = false;

  const painted = renderPatches(curPatches);
  if (painted > 0) {
    hasPartial = true;
    wash.hidden = true;
    loader.hidden = true;
    patchesRoot.hidden = false;
    patchesRoot.classList.remove('fade-in');
  }
}

await host.on<TranslateOp>(EV.translate, (msg) => {
  if (msg.op === 'still_waiting') {
    if (loading && !hasPartial) layoutLoader(t('capture.text.still_translating'));
    return;
  }
  if (msg.op === 'peek') {
    if (loading || mode === 'original') return;
    peeking = msg.on;
    stage.classList.toggle('peeking', peeking);
    updateActiveButtons();
    return;
  }
  if (msg.op === 'patches') {
    if (msg.partial) {
      if (!loading) return;
      pendingPartialMsg = msg;
      if (!partialRaf) {
        partialRaf = requestAnimationFrame(() => {
          partialRaf = 0;
          const next = pendingPartialMsg;
          pendingPartialMsg = null;
          if (next) applyPartial(next);
        });
      }
      return;
    }

    // Final result: cancel any queued partial frame and apply immediately
    if (partialRaf) {
      cancelAnimationFrame(partialRaf);
      partialRaf = 0;
    }
    pendingPartialMsg = null;

    grabW = Math.max(1, msg.grabW || grabW);
    grabH = Math.max(1, msg.grabH || grabH);
    curPatches = msg.patches ?? [];
    curPairs = msg.pairs ?? [];
    if (msg.surface) curSurface = msg.surface;
    compareBuilt = false;

    renderPatches(curPatches);

    const hadPartial = hasPartial;
    loading = false;
    hasPartial = false;
    mode = 'translated';
    peeking = false;
    stage.classList.remove('peeking');
    compareRoot.hidden = true;
    patchesRoot.hidden = false;
    if (!hadPartial) {
      patchesRoot.classList.add('fade-in');
      requestAnimationFrame(() => {
        wash.classList.add('gone');
        loader.classList.add('gone');
        patchesRoot.classList.remove('fade-in');
      });
      window.setTimeout(() => {
        wash.hidden = true;
        loader.hidden = true;
      }, 150);
    } else {
      wash.hidden = true;
      loader.hidden = true;
      patchesRoot.classList.remove('fade-in');
    }
    showToolbar();
  }
});

// Wait for the frozen crop image to decode and present (capped at 120 ms) before emitting READY so Rust destroys
// the held picker only after translate.html has painted the exact crop + 10% wash + 2 px rim (zero flicker).
async function waitCropReady(): Promise<void> {
  const src = params.get('crop');
  if (!src) {
    cropImg.hidden = true;
    return;
  }
  await new Promise<void>((resolve) => {
    let settled = false;
    const done = () => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      resolve();
    };
    const timer = window.setTimeout(done, 120);
    const finishDecode = () => {
      if (typeof cropImg.decode === 'function') {
        void cropImg.decode().then(done, done);
      } else {
        done();
      }
    };
    cropImg.onload = finishDecode;
    cropImg.onerror = () => {
      cropImg.hidden = true;
      done();
    };
    cropImg.src = src;
    if (cropImg.complete) {
      if (cropImg.naturalWidth === 0) cropImg.hidden = true;
      finishDecode();
    }
  });
  await new Promise<void>((resolve) => requestAnimationFrame(() => requestAnimationFrame(() => resolve())));
}

await waitCropReady();
await emitHitRects();

await ready(host, 'translate', (push) => {
  // ?demo=1 browser preview
  const samplePatches: Patch[] = [
    {
      kind: 'paragraph',
      source_text: 'In-place screen translation',
      translated_text: '屏幕原位翻译',
      box: { x: 24, y: 24, w: 320, h: 30 },
      available_box: { x: 24, y: 24, w: 460, h: 40 },
      line_height: 28,
      first_line_indent: 0,
      hanging_indent: 0,
      monospaced: false,
      unchanged: false,
      is_table_cell: false,
      is_single_line_hint: true,
      bg_css: 'rgb(255,255,255)',
      fg_css: 'rgb(20,20,22)',
      bg_lum: 1,
      is_complex_background: false,
    },
    {
      kind: 'paragraph',
      source_text: 'Shows the translation over the selected area without touching the clipboard.',
      translated_text: '在选区原位置覆盖译文，不改动剪贴板，也不保存历史。',
      box: { x: 24, y: 70, w: 440, h: 48 },
      available_box: { x: 24, y: 70, w: 460, h: 90 },
      line_height: 22,
      first_line_indent: 0,
      hanging_indent: 0,
      monospaced: false,
      unchanged: false,
      is_table_cell: false,
      is_single_line_hint: false,
      bg_css: 'rgb(255,255,255)',
      fg_css: 'rgb(40,40,46)',
      bg_lum: 1,
      is_complex_background: false,
    },
  ];
  const samplePairs: BilingualPair[] = samplePatches.map((p) => ({
    kind: p.kind,
    original: p.source_text,
    translation: p.translated_text,
    monospaced: p.monospaced,
    unchanged: p.unchanged,
    line_height: p.line_height,
  }));
  window.setTimeout(() => {
    push(EV.translate, {
      op: 'patches',
      partial: false,
      patches: samplePatches,
      pairs: samplePairs,
      surface: curSurface,
      grabW: 520,
      grabH: 220,
    });
  }, 500);
});
