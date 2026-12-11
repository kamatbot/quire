// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 The Quire authors

// Quire reader: pagination, settings CSS, position anchors, input. Runs ONLY in the app's own content world;
// the book's scripts never run (page JavaScript is off). `window.__quireSettings` is set by a generated prefix.
(() => {
  let S = window.__quireSettings;
  // Specificity booster: (3,1,0) beats any sane publisher selector, including ones marked !important.
  const R = ':root:not(#q0):not(#q1):not(#q2)';
  const style = document.createElement('style');
  document.documentElement.appendChild(style);
  // Lay the page out at the window's width. viewport-fit=cover exposes env(safe-area-inset-bottom) (0 on Mac).
  const viewport = document.createElement('meta');
  viewport.name = 'viewport';
  viewport.content = 'width=device-width, initial-scale=1, maximum-scale=1, user-scalable=no, viewport-fit=cover';
  (document.head || document.documentElement).prepend(viewport);
  let page = 0, pages = 1, stickLast = false, nodesCache = null, lastAnchor = null; // lastAnchor: what the user last saw
  let lastCSS = ''; // what `style` holds, so an unchanged stylesheet is not re-parsed (and the page not restyled)

  const post = m => window.webkit.messageHandlers.reader.postMessage(JSON.stringify(m));
  const debounce = (f, ms) => { let t = 0; return () => { clearTimeout(t); t = setTimeout(f, ms); }; };
  const paged = () => S.mode !== 'scroll';
  const W = () => window.innerWidth;
  const se = () => document.scrollingElement || document.documentElement;
  const columns = () => S.columns === 'auto' ? (innerWidth >= 700 && innerWidth >= innerHeight * 0.85 ? 2 : 1) : +S.columns;

  // "Paper": a photographed seamless texture (1024px tile at 2x), served by the app; it brings its own bg/fg colours.
  // Paged: fixed to the viewport (columns move under it); scrolling: moves with the text.
  const textured = () => S.paper !== 'smooth';
  const paperBg = () => !textured() ? '' :
    `background-image:url("quire://paper/${S.paper}.jpg")!important;background-size:512px 512px!important;background-repeat:repeat!important;background-attachment:${paged() ? 'fixed' : 'local'}!important;`;
  // Page-stack hairlines in the outer margin(s): fixed on the root, never paginates or takes input.
  function pageEdges() {
    const ink = S.dark ? '255,240,210,.22' : '60,40,10,.2';
    const g = d => `linear-gradient(to ${d},rgba(${ink}) 0 1px,transparent 1px 2.5px,rgba(${ink}) 2.5px 3.5px,transparent 3.5px 5px,rgba(${ink}) 5px 6px,transparent 6px)`;
    return `\n${R}::before{content:'';position:fixed;inset:0;pointer-events:none;background:${g('left')} right/6px 100% no-repeat${columns() === 2 ? `,${g('right')} left/6px 100% no-repeat` : ''}}`;
  }

  function css() {
    const text = `${R} body, ${R} body *:not(svg):not(svg *):not(img):not(video)`;
    let c = `${R}:not(.quire-ready){visibility:hidden!important}
${R}{background-color:${S.bg}!important;${paperBg()}color:${S.fg}!important;font-size:${S.size}px!important;margin:0!important;padding:0!important;-webkit-text-size-adjust:none!important;-webkit-touch-callout:none!important}
${text}{color:inherit!important;background-color:transparent!important;line-height:${S.lineHeight}!important}
${R} body{font-size:1rem!important}
${R} body :is(p,li,dd,dt,blockquote){font-size:1rem!important}
${R} body a:link,${R} body a:visited{color:${S.link}!important}
${R} body p{text-align:${S.justify ? 'justify' : 'start'}!important;-webkit-hyphens:${S.hyphens ? 'auto' : 'manual'}!important;hyphens:${S.hyphens ? 'auto' : 'manual'}!important}
${R} body :is(img,svg,video){max-width:100%!important;max-height:calc(100vh - ${2 * S.my}px - env(safe-area-inset-bottom,0px))!important;object-fit:contain;break-inside:avoid}
::highlight(quire-search){background-color:rgba(255,204,0,0.42)}
`;
    if (S.indent != null) c += `${R} body p{text-indent:${S.indent}em!important}\n`;
    if (S.paraSpacing != null) c += `${R} body p{margin-top:0!important;margin-bottom:${S.paraSpacing}em!important}\n`;
    // Bundled typeface: declared under a private family name; WebKit fetches it from the app (quire://font/).
    if (S.face) for (const [style, suffix] of [['normal', ''], ['italic', '-Italic']])
      c += `@font-face{font-family:'Quire ${S.face}';src:url('quire://font/${S.face}${suffix}.ttf') format('truetype');font-weight:100 900;font-style:${style};font-display:block}\n`;
    if (S.font) c += `${R} body,${R} body *:not(svg):not(svg *):not(code):not(pre):not(kbd):not(samp):not(tt){font-family:${S.font}!important}\n`;
    // Initial letter: a 3-line drop cap on the chapter's first real paragraph (marked at load).
    if (S.dropCap) c += `${R} body p.quire-dc::first-letter{-webkit-initial-letter:3;initial-letter:3;font-weight:600!important;margin-right:.08em!important}\n`;
    if (paged()) {
      c += `${R}{overflow:hidden!important;height:100vh!important}
${R} body{box-sizing:border-box!important;margin:${S.my}px ${S.mx}px calc(${S.my}px + env(safe-area-inset-bottom,0px))!important;padding:0!important;height:calc(100vh - ${2 * S.my}px - env(safe-area-inset-bottom,0px))!important;width:auto!important;max-width:none!important;column-count:${columns()}!important;column-gap:${2 * S.mx}px!important;column-fill:auto!important;overflow:visible!important}`;
      if (textured()) c += pageEdges();
      // Book-spine shade in the gutter of a two-page spread: fixed on the root, so it never paginates or takes input.
      if (columns() === 2) {
        const g = S.dark ? 'rgba(0,0,0,.4)' : 'rgba(60,40,10,.11)';
        c += `\n${R}::after{content:'';position:fixed;top:0;bottom:0;left:calc(50% - 28px);width:56px;pointer-events:none;background:linear-gradient(to right,transparent,${g},transparent)}`;
      }
    } else {
      c += `${R}{overflow-y:auto!important;overflow-x:hidden!important;height:auto!important}
${R} body{box-sizing:border-box!important;margin:${S.my}px auto calc(${S.my}px + env(safe-area-inset-bottom,0px))!important;padding:0 ${S.mx}px!important;max-width:44em!important;height:auto!important;columns:auto!important}`;
    }
    c += `\n::highlight(quire-yellow){background-color:rgba(255,212,0,.34)}
::highlight(quire-green){background-color:rgba(76,205,105,.32)}
::highlight(quire-blue){background-color:rgba(66,153,255,.32)}
::highlight(quire-pink){background-color:rgba(255,99,146,.32)}
::highlight(quire-purple){background-color:rgba(175,110,255,.32)}`;
    return c;
  }

  // Current transform of <body>, also mid-transition, so rects convert to content coordinates consistently.
  const tx = () => { const t = getComputedStyle(document.body).transform; return t && t !== 'none' ? new DOMMatrix(t).m41 : 0; };
  const rectPos = (r, t) => paged() ? r.left - t : r.top + scrollY;

  // Text that never renders. Text hidden by the book's own CSS stays in the list (a per-node getClientRects()
  // forced layout on every node, ~14 ms on a 17k-node chapter): `firstVisible` skips nodes without rects instead.
  const NO_TEXT = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'TITLE']);
  function nodes() {
    if (nodesCache) return nodesCache;
    const out = [], w = document.createTreeWalker(document.body, NodeFilter.SHOW_TEXT, {
      acceptNode: n => /\S/.test(n.data) && n.parentElement && !NO_TEXT.has(n.parentElement.tagName) ? 1 : 3,
    });
    while (w.nextNode()) out.push(w.currentNode);
    return (nodesCache = out);
  }
  function range(n, a, b) { const r = document.createRange(); r.setStart(n, a); r.setEnd(n, b); return r; }
  // Content coordinate of the first rendered character at or after `off` (collapsed whitespace has no rect).
  function pos(n, off, t) { const rs = range(n, off, n.length).getClientRects(); return rs.length ? rectPos(rs[0], t) : NaN; }
  function endPos(n, t) { const rs = range(n, 0, n.length).getClientRects(); return rs.length ? rectPos(rs[rs.length - 1], t) : NaN; }
  const viewStart = () => paged() ? page * W() : scrollY;

  // First rendered node at or after index i, with its end position (nodes hidden by CSS have no rects).
  function rendered(ns, i, t) {
    for (; i < ns.length; i++) { const e = endPos(ns[i], t); if (!isNaN(e)) return { i, e }; }
    return null;
  }
  // First text node/offset at or after the top-left of the viewport. Binary search: positions grow in document order.
  function firstVisible() {
    const ns = nodes(); if (!ns.length || !document.body) return null;
    const t = tx(), start = viewStart() - 1;
    let lo = 0, hi = ns.length; // smallest index whose rendered node ends at or after `start`; ns.length = none
    while (lo < hi) { const m = (lo + hi) >> 1, r = rendered(ns, m, t); if (r && r.e >= start) hi = m; else lo = m + 1; }
    let r = rendered(ns, lo, t);
    if (!r) for (let i = ns.length - 1; i >= 0 && !r; i--) if (!isNaN(endPos(ns[i], t))) r = { i }; // past the end: last one
    if (!r) return null;
    const n = ns[r.i]; let a = 0, b = n.length - 1;
    while (a < b) { const m = (a + b) >> 1; if (pos(n, m, t) >= start) b = m; else a = m + 1; }
    return { node: n, offset: a };
  }
  function pathOf(node) {
    const p = [];
    for (let n = node; n && n !== document.body; n = n.parentNode) p.unshift(Array.prototype.indexOf.call(n.parentNode.childNodes, n));
    return p.join('/');
  }
  function resolve(a, end) {
    const m = /^([0-9/]*):([0-9]+)$/.exec(a || ''); if (!m) return null;
    let n = document.body;
    for (const i of m[1].split('/')) { if (i === '') continue; n = n && n.childNodes[+i]; }
    const o = +m[2];
    return n && n.nodeType === 3 && (end ? o <= n.length : o < n.length) ? { node: n, offset: o } : null;
  }
  const anchorOf = f => f ? pathOf(f.node) + ':' + f.offset : null;
  // A range boundary as a text node + offset: the first text at/after it (start) or the last before it (end).
  function textPoint(c, o, end) {
    if (c.nodeType === 3) return { node: c, offset: o };
    const r = document.createRange(); r.setStart(c, o);
    const ns = nodes();
    if (!end) { for (const n of ns) if (r.comparePoint(n, 0) >= 0) return { node: n, offset: 0 }; }
    else { for (let i = ns.length - 1; i >= 0; i--) if (r.comparePoint(ns[i], ns[i].length) <= 0) return { node: ns[i], offset: ns[i].length }; }
    return null;
  }
  // The selection's block text, ~300 characters either side, whitespace collapsed (the app cuts it to a sentence).
  function contextOf(r, text) {
    const c = r.commonAncestorContainer, el = c.nodeType === 1 ? c : c.parentElement;
    const block = (el && el.closest('p,li,blockquote,dd,dt,h1,h2,h3,h4,h5,h6,td,div')) || el || document.body;
    const all = block.textContent.replace(/\s+/g, ' '), t = text.replace(/\s+/g, ' '), i = all.indexOf(t);
    return i < 0 ? t : all.slice(Math.max(0, i - 300), i + t.length + 300);
  }
  // {text, start, end, context} of the current selection, or null. `end`'s offset may equal its node's length.
  function selection() {
    const sel = getSelection(); if (!sel || sel.isCollapsed || !sel.rangeCount) return null;
    const r = sel.getRangeAt(0), a = textPoint(r.startContainer, r.startOffset, false), b = textPoint(r.endContainer, r.endOffset, true);
    const text = String(sel).trim();
    return a && b && text ? { text, start: anchorOf(a), end: anchorOf(b), context: contextOf(r, text) } : null;
  }

  function setPage(p, animate) {
    page = Math.max(0, Math.min(p, pages - 1));
    const b = document.body.style;
    b.setProperty('transition', animate && S.slide ? 'transform .25s ease-out' : 'none', 'important');
    b.setProperty('transform', `translateX(${-page * W()}px)`, 'important');
  }
  function goPos(p) {
    if (paged()) setPage(Math.floor(p / W()));
    else se().scrollTop = Math.max(0, p - 4);
  }

  function state() {
    const f = firstVisible(), max = se().scrollHeight - innerHeight;
    const progression = paged() ? (pages > 1 ? page / (pages - 1) : 1) : (max > 0 ? Math.min(1, scrollY / max) : 1);
    lastAnchor = anchorOf(f);
    return { page, pages, progression, anchor: lastAnchor, text: f ? f.node.data.substr(f.offset, 80) : '', path: location.pathname };
  }

  // target: {a: anchor, id: element id, f: progression 0…1, p: page (-1 = last)}; tried in that order.
  function layout(target) {
    const c = css();
    if (c !== lastCSS) style.textContent = lastCSS = c;
    const b = document.body.style;
    if (paged()) {
      se().scrollTop = 0; se().scrollLeft = 0;
      pages = Math.max(1, Math.ceil((document.body.scrollWidth - 2) / W()));
    } else { b.removeProperty('transform'); b.removeProperty('transition'); pages = 1; page = 0; }
    const r = resolve(target.a), el = target.id ? document.getElementById(target.id) : null;
    stickLast = false;
    if (r) goPos(pos(r.node, r.offset, tx()));
    else if (el) goPos(rectPos(el.getBoundingClientRect(), tx()));
    else if (target.f != null && isFinite(target.f)) {
      const f = Math.max(0, Math.min(1, target.f));
      if (paged()) setPage(Math.round(f * (pages - 1))); else se().scrollTop = f * (se().scrollHeight - innerHeight);
    } else {
      stickLast = target.p < 0;
      if (paged()) setPage(stickLast ? pages - 1 : (target.p | 0)); else se().scrollTop = stickLast ? se().scrollHeight : 0;
    }
    document.documentElement.classList.add('quire-ready');
    return state();
  }
  // By the time a resize event arrives the page has already reflowed, so anchor on what was last shown, and keep
  // that anchor (not the new page's first text) so repeated relayouts don't drift backwards.
  function relayout() {
    const a = lastAnchor, s = layout(stickLast ? { p: -1 } : { a });
    if (a && !stickLast) s.anchor = lastAnchor = a;
    return s;
  }

  function next() {
    stickLast = false;
    if (paged()) { if (page >= pages - 1) return null; setPage(page + 1, true); }
    else { if (scrollY + innerHeight >= se().scrollHeight - 2) return null; se().scrollTop += innerHeight - 48; }
    return state();
  }
  function prev() {
    stickLast = false;
    if (paged()) { if (page <= 0) return null; setPage(page - 1, true); }
    else { if (scrollY <= 0) return null; se().scrollTop -= innerHeight - 48; }
    return state();
  }
  function turn(d) {
    if (S.curl && paged()) { post({ type: 'turn', dir: d }); return; } // the app snapshots and animates the turn
    const s = d > 0 ? next() : prev(); post(s ? { type: 'state', state: s } : { type: 'edge', dir: d }); }

  // Fold to case- and diacritic-insensitive text while mapping folded indices back to UTF-16 offsets in `s`.
  function fold(s) {
    let text = '';
    const map = [];
    for (let i = 0; i < s.length; ) {
      const cp = s.codePointAt(i), len = cp > 0xffff ? 2 : 1;
      const ch = cp === 0xa0 ? ' ' : s.slice(i, i + len);
      const f = ch.normalize('NFD').toLowerCase().replace(/\p{Mn}+/gu, '');
      for (let j = 0; j < f.length; j++) map.push(i);
      text += f;
      i += len;
    }
    map.push(s.length);
    return { text, map };
  }
  // ponytail: matches within a single text node only (misses queries spanning inline tags like <em>) and plain-text
  // occurrence counts can drift from DOM text; flatten text-node spans across elements if cross-tag matching matters.
  function find(query, n) {
    if (window.CSS && CSS.highlights) CSS.highlights.delete('quire-search');
    const q = fold(String(query || '').trim()).text;
    if (!q) return null;
    const target = Math.max(0, n | 0);
    let seen = 0, hit = null;
    outer: for (const node of nodes()) {
      const { text, map } = fold(node.data);
      for (let from = 0; ;) {
        const idx = text.indexOf(q, from);
        if (idx < 0) break;
        hit = { node, start: map[idx], end: map[idx + q.length] };
        if (seen++ === target) break outer;
        from = idx + q.length;
      }
    }
    if (!hit) return null;
    const p = pos(hit.node, hit.start, tx());
    stickLast = false;
    if (isFinite(p)) goPos(p);
    if (window.CSS && CSS.highlights) CSS.highlights.set('quire-search', new Highlight(range(hit.node, hit.start, hit.end)));
    return state();
  }

  const HL_COLORS = ['yellow', 'green', 'blue', 'pink', 'purple'];
  let painted = [];
  function paint(list) {
    painted = [];
    const byColor = Object.fromEntries(HL_COLORS.map(c => [c, []]));
    for (const h of list || []) {
      const a = resolve(h.start), b = resolve(h.end, true);
      if (!a || !b) continue;
      try {
        const r = document.createRange();
        r.setStart(a.node, a.offset);
        r.setEnd(b.node, b.offset);
        if (r.collapsed) continue;
        const color = HL_COLORS.includes(h.color) ? h.color : 'yellow';
        byColor[color].push(r);
        painted.push({ id: h.id, range: r });
      } catch {}
    }
    if (typeof CSS !== 'undefined' && CSS.highlights) {
      for (const c of HL_COLORS) {
        const name = 'quire-' + c;
        if (byColor[c].length) CSS.highlights.set(name, new Highlight(...byColor[c]));
        else CSS.highlights.delete(name);
      }
    }
  }
  function hitHighlight(x, y) {
    for (let i = painted.length - 1; i >= 0; i--) {
      for (const r of painted[i].range.getClientRects()) {
        if (r.width > 0 && r.height > 0 && x >= r.left && x <= r.right && y >= r.top && y <= r.bottom) return painted[i].id;
      }
    }
    return null;
  }
  function clearSelection() { const sel = getSelection(); if (sel) sel.removeAllRanges(); }

  window.Reader = {
    next, prev, state, selection, find, paint, clearSelection,
    goTo: target => layout(target),
    setSettings(s) { S = s; return relayout(); },
    isVisible(a) {
      const r = resolve(a); if (!r) return false;
      const p = pos(r.node, r.offset, tx());
      return paged() ? Math.floor(p / W()) === page : p >= scrollY - 1 && p < scrollY + innerHeight;
    },
  };

  // Input. Links never navigate the page (a navigation would let WebKit preconnect to the target before the
  // app's policy check); they go to the app, which follows book links and asks before opening web links.
  let suppressUntil = 0, down = null, acc = 0, lock = 0, pressedAt = 0;
  document.addEventListener('click', e => {
    // The click that ends a swipe does nothing, even when it lands on a link.
    if (e.timeStamp < suppressUntil) { suppressUntil = 0; e.preventDefault(); e.stopPropagation(); return; }
    const a = e.target.closest && e.target.closest('a[*|href], area[href]');
    if (a) {
      e.preventDefault(); e.stopPropagation();
      const h = typeof a.href === 'string' ? a.href : a.href.baseVal; // SVG links
      try { post({ type: 'link', href: new URL(h, location.href).href }); } catch {}
      return;
    }
    // A long press is a selection attempt, never a tap, even when WebKit still sends the click.
    if (String(getSelection()) || e.timeStamp - pressedAt > 500) return;
    const hit = hitHighlight(e.clientX, e.clientY);
    if (hit) { post({ type: 'annotation', id: hit }); return; }
    const x = e.clientX / innerWidth;
    // Tap zones: left third goes back unless the user made it forward (left-handed); middle toggles the chrome.
    if (x < 1 / 3) turn(S.tap === 'leftForward' || S.tap === 'bothForward' ? 1 : -1);
    else if (x > 2 / 3) turn(S.tap === 'leftForward' ? -1 : 1);
    else post({ type: 'tap' });
  }, true);
  addEventListener('pointerdown', e => { down = e.isPrimary && e.pointerType !== 'mouse' ? { x: e.clientX, y: e.clientY, t: e.timeStamp } : null; });
  addEventListener('pointercancel', e => { if (e.isPrimary) down = null; });
  addEventListener('pointerdown', e => { pressedAt = e.timeStamp; }, true);
  addEventListener('pointerup', e => {
    if (!down || !e.isPrimary || !paged()) return;
    const dx = e.clientX - down.x, dy = e.clientY - down.y;
    if (Math.abs(dx) > 40 && Math.abs(dx) > 2 * Math.abs(dy) && e.timeStamp - down.t < 800 && !String(getSelection())) {
      suppressUntil = e.timeStamp + 400;
      turn(dx < 0 ? 1 : -1);
    }
    down = null;
  });
  addEventListener('wheel', e => {
    if (!paged()) return;
    e.preventDefault();
    if (e.timeStamp < lock) { lock = e.timeStamp + 150; return; } // swallow trackpad momentum
    acc += Math.abs(e.deltaX) > Math.abs(e.deltaY) ? e.deltaX : e.deltaY;
    if (Math.abs(acc) > 60) { turn(acc > 0 ? 1 : -1); acc = 0; lock = e.timeStamp + 450; }
  }, { passive: false });
  addEventListener('keydown', e => {
    if (e.metaKey || e.ctrlKey || e.altKey) return;
    const k = e.key; let d = 0;
    if (k === 'ArrowRight' || k === 'PageDown' || (k === ' ' && !e.shiftKey) || (paged() && k === 'ArrowDown')) d = 1;
    else if (k === 'ArrowLeft' || k === 'PageUp' || (k === ' ' && e.shiftKey) || (paged() && k === 'ArrowUp')) d = -1;
    if (d) { e.preventDefault(); turn(d); }
  });
  addEventListener('scroll', debounce(() => { if (!paged()) post({ type: 'state', state: state() }); }, 200));
  addEventListener('resize', debounce(() => post({ type: 'state', state: relayout() }), 100));
  // A newly picked bundled font arrives after the relayout that asked for it: paginate again once it's in.
  document.fonts.addEventListener('loadingdone', debounce(() => { if (document.documentElement.classList.contains('quire-ready')) post({ type: 'state', state: relayout() }); }, 50));

  // First <p> after the leading heading, if it is body text: long, not in a quote/figure/table/list, starts with a letter.
  function markDropCap() {
    const body = document.body; if (!body) return;
    const h = body.querySelector('h1,h2,h3,h4,h5,h6');
    for (const p of body.querySelectorAll('p')) {
      if (h && !(h.compareDocumentPosition(p) & Node.DOCUMENT_POSITION_FOLLOWING)) continue;
      if (p.closest('blockquote,figure,table,ul,ol,dl,aside,nav')) continue;
      const t = p.textContent.trim();
      if (t.length >= 120 && /^["'\u2018\u201c(]?\p{L}/u.test(t)) p.classList.add('quire-dc');
      return;
    }
  }

  addEventListener('load', async () => {
    await document.fonts.ready;
    markDropCap();
    document.documentElement.appendChild(style); // last in cascade order
    const q = new URLSearchParams(location.search);
    const num = k => q.has(k) ? +q.get(k) : null;
    post({ type: 'ready', state: layout({ a: q.get('a'), id: q.get('id'), f: num('f'), p: num('p') ?? 0 }) });
  });
})();
