// Quire reader: pagination, settings CSS, position anchors, input. Runs ONLY in the app's own content world;
// the book's scripts never run (page JavaScript is off). `window.__quireSettings` is set by a generated prefix.
(() => {
  let S = window.__quireSettings;
  // Specificity booster: (3,1,0) beats any sane publisher selector, including ones marked !important.
  const R = ':root:not(#q0):not(#q1):not(#q2)';
  const style = document.createElement('style');
  document.documentElement.appendChild(style);
  // Lay the page out at the screen's width: without this, iOS uses a 980px desktop viewport and shrinks it to fit,
  // so on iPhone the text came out ~40% size and the margins too thin to clear the footer.
  // viewport-fit=cover exposes env(safe-area-inset-bottom): the page's bottom margin grows by the home-indicator
  // strip so the last line clears the footer (0 on Mac).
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
    // Chapter label (marked `quire-ch` at load): plain leaves the publisher's heading alone. Script is Latin-only (`quire-nl`
    // marks the rest) and falls back to plain if it wraps (`quire-ch-off`, see fitChapter).
    if (S.chapter && S.chapter !== 'plain') {
      const ch = `${R} body .quire-ch.quire-ch:not(.quire-ch-off)`, ink = `color:${S.rubric}!important;`;
      // Inner <b>, <font> or <span> carry the label's text in some books: they take the label's lettering.
      c += `${ch} *{font:inherit!important;color:inherit!important;letter-spacing:inherit!important;text-transform:inherit!important}\n`;
      if (S.chapter === 'italic') c += `${ch}{${ink}font-style:italic!important;font-weight:400!important;font-size:1.3em!important;letter-spacing:normal!important}\n`;
      else if (S.chapter === 'roman') c += `${ch}{${ink}text-transform:uppercase!important;letter-spacing:.18em!important;font-size:max(.8rem,13px)!important;font-weight:600!important}\n`;
      else {
        c += `@font-face{font-family:'Quire PinyonScript';src:url('quire://font/PinyonScript-Regular.ttf') format('truetype');font-weight:400;font-style:normal;font-display:block}\n`;
        c += `${ch}.quire-caps{${ink}text-transform:uppercase!important;letter-spacing:.18em!important;font-size:max(.8rem,13px)!important;font-weight:600!important}\n`;
        c += `${ch}:not(.quire-nl):not(.quire-caps){${ink}font-family:'Quire PinyonScript',cursive!important;font-size:1.9em!important;line-height:1.18!important;font-weight:400!important;font-style:normal!important;letter-spacing:normal!important;font-synthesis:none!important}\n`;
      }
    }
    // Engraved plate above a decorated chapter label: the paper's motif in the label's ink, decoration only (a pseudo-element).
    if (S.chapter && S.chapter !== 'plain' && S.ornament) {
      const plate = svgURL(ornament(S.ornament), S.rubric);
      c += `${R} body .quire-plate::before{content:''!important;display:block!important;width:min(100%,325px)!important;aspect-ratio:332/78;margin:0 auto .5em!important;background:${plate} center/contain no-repeat!important;font-size:1rem!important}\n`;
      c += `${R} body .quire-plate.quire-left::before{margin-left:0!important}\n${R} body .quire-num,${R} body .quire-num *{color:${S.rubric}!important}\n`;
    }
    // Initial letter: a 3-line drop cap on the chapter's first real paragraph (marked at load). Italic chapters get an open
    // initial in the label's ink; Roman and Script a framed one (double rule, corner flourishes).
    if (S.dropCap) {
      c += `${R} body p.quire-dc::first-letter{-webkit-initial-letter:3;initial-letter:3;font-weight:600!important;margin-right:.08em!important}\n`;
      if (S.chapter === 'italic') c += `${R} body p.quire-dc::first-letter{color:${S.rubric}!important;font-weight:500!important}\n`;
      else if (S.chapter === 'roman' || S.chapter === 'calligraphy')
        c += `${R} body p.quire-dc::first-letter{color:${S.rubric}!important;font-weight:500!important;border:3px double ${S.rubric}!important;padding:0 .14em!important;margin-right:.14em!important;background:${svgURL(FRAME, S.rubric)} center/100% 100% no-repeat,color-mix(in srgb,${S.rubric} 6%,transparent)!important}\n`;
    }
    if (paged()) {
      // Brightness drag: keep the browser from claiming vertical pans so pointer events keep coming (pinch stays).
      if (S.brightness) c += `${R}{touch-action:pinch-zoom!important}\n`;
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
::highlight(quire-purple){background-color:rgba(175,110,255,.32)}
::highlight(quire-tts){background-color:${S.dark ? 'rgba(110,180,255,.38)' : 'rgba(92,160,255,.32)'}}
::highlight(quire-pencil-hover){background-color:rgba(255,212,0,.16)}
::highlight(quire-pencil-drag){background-color:rgba(255,212,0,.40)}`;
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
  // Only on a request for a card. Read the visible spread without changing selection or advancing narration.
  function quoteText() {
    const first = firstVisible();
    if (!first) return '';
    const ns = nodes(), t = tx(), stop = viewStart() + (paged() ? W() : innerHeight);
    let text = '', block = null, previous = null;
    for (let i = ns.indexOf(first.node); i < ns.length && text.length < 8192; i++) {
      const n = ns[i], from = n === first.node ? first.offset : 0, start = pos(n, from, t);
      if (!Number.isFinite(start)) continue;
      if (start >= stop) break;
      if (start < viewStart() - 1 || !n.parentElement.checkVisibility({ visibilityProperty: true, opacityProperty: true })) continue;
      let end = n.length;
      if (endPos(n, t) >= stop) {
        let a = from;
        while (a < end) {
          const mid = (a + end) >> 1;
          if (pos(n, mid, t) < stop) a = mid + 1; else end = mid;
        }
      }
      const parent = n.parentElement.closest('p,li,blockquote,h1,h2,h3,h4,h5,h6,div,section,body');
      if (previous && block !== parent) text += '\n';
      else if (previous && previous.nextSibling !== n) {
        // The walker omits whitespace-only nodes between inline spans.
        const gap = document.createRange();
        gap.setStartAfter(previous); gap.setEndBefore(n);
        if (/\s/.test(gap.toString())) text += ' ';
      }
      text += n.data.slice(from, Math.min(end, from + 8192)).replace(/\s+/g, ' ');
      block = parent;
      previous = n;
      if (end < n.length) break;
    }
    return text;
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
    fitChapter();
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
  // that anchor (not the new page's first text) so repeated reflows don't drift backwards.
  function reflow() {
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

  // iPad selection sheet: report a settled selection (and its collapse) once no finger is down and it has been
  // still for 350 ms. The app ignores these on Mac. ponytail: dragging a selection handle sends no DOM events, so a
  // pause of 350 ms mid-drag counts as settled; the app can't tell it from a finished drag.
  let held = false, lastSelKey = null;
  const reportSelection = debounce(() => {
    if (held) return;
    const s = selection(), key = s && s.start + '|' + s.end;
    if (key === lastSelKey) return;
    lastSelKey = key;
    if (!s) { post({ type: 'select', sel: null }); return; }
    const r = getSelection().getRangeAt(0).getBoundingClientRect();
    post({ type: 'select', sel: s, rect: { x: r.x, y: r.y, w: r.width, h: r.height } });
  }, 350);
  function clearSelection() { const sel = getSelection(); if (sel) sel.removeAllRanges(); }

  window.Reader = {
    next, prev, state, selection, find, paint, clearSelection, quoteText,
    goTo: target => layout(target),
    setSettings(s) { S = s; return reflow(); },
    isVisible(a) {
      const r = resolve(a); if (!r) return false;
      const p = pos(r.node, r.offset, tx());
      return paged() ? Math.floor(p / W()) === page : p >= scrollY - 1 && p < scrollY + innerHeight;
    },
  };

  // Read-Aloud (TTS): sentence extraction, live ::highlight(quire-tts), and auto-paging.
  let ttsRanges = [];
  const TTS_BLOCK_SEL = 'p,li,blockquote,dd,dt,h1,h2,h3,h4,h5,h6,td,th,caption,figcaption,pre,div,section,article,aside,header,footer';
  function ttsBlockOf(n) {
    return (n.parentElement && n.parentElement.closest(TTS_BLOCK_SEL)) || n.parentElement || document.body;
  }
  let ttsSegmenter = null;
  function ttsSegment(text) {
    if (ttsSegmenter) {
      const out = [];
      for (const s of ttsSegmenter.segment(text)) out.push({ start: s.index, end: s.index + s.segment.length });
      return out;
    }
    const out = [], re = /[^.!?…]+(?:[.!?…]+["'”’)\]]*|\s*$)/g;
    let m;
    while ((m = re.exec(text)) !== null) if (m[0]) out.push({ start: m.index, end: m.index + m[0].length });
    return out;
  }
  function ttsClearHighlight() {
    if (typeof CSS !== 'undefined' && CSS.highlights) CSS.highlights.delete('quire-tts');
  }
  function ttsClear() {
    ttsClearHighlight();
    ttsRanges = [];
  }
  function ttsExtract(fromVisible) {
    ttsClear();
    const lang = document.documentElement.lang || null;
    ttsSegmenter = null;
    if (typeof Intl !== 'undefined' && Intl.Segmenter) {
      // A malformed lang (e.g. "en_US") throws RangeError; fall back to the default locale.
      try { ttsSegmenter = new Intl.Segmenter(lang || undefined, { granularity: 'sentence' }); }
      catch { ttsSegmenter = new Intl.Segmenter(undefined, { granularity: 'sentence' }); }
    }
    const ns = nodes();
    if (!ns.length) return JSON.stringify({ lang, sentences: [] });
    let startIdx = 0, startOff = 0;
    if (fromVisible === true) {
      const fv = firstVisible();
      if (!fv) return JSON.stringify({ lang, sentences: [] });
      const idx = ns.indexOf(fv.node);
      if (idx >= 0) { startIdx = idx; startOff = fv.offset; }
    }
    const out = [];
    let currentBlock = null, slices = [];
    function flushBlock() {
      if (!slices.length) return;
      let cleanText = '', lastWasSpace = true;
      const charPos = [];
      for (let si = 0; si < slices.length; si++) {
        const { node, start, end } = slices[si], data = node.data;
        if (si > 0 && !lastWasSpace && node.previousSibling && node.previousSibling.nodeName === 'BR') {
          cleanText += ' '; charPos.push(null); lastWasSpace = true;
        }
        for (let j = start; j < end; j++) {
          const ch = data[j];
          if (/\s/.test(ch)) {
            if (!lastWasSpace) { cleanText += ' '; charPos.push({ node, offset: j }); lastWasSpace = true; }
          } else {
            cleanText += ch; charPos.push({ node, offset: j }); lastWasSpace = false;
          }
        }
      }
      slices = [];
      if (!cleanText.length) return;
      for (const seg of ttsSegment(cleanText)) {
        let a = seg.start, b = seg.end;
        while (a < b && /\s/.test(cleanText[a])) a++;
        while (b > a && /\s/.test(cleanText[b - 1])) b--;
        if (a >= b) continue;
        const startPos = charPos[a], endPos = charPos[b - 1];
        if (!startPos || !endPos) continue;
        try {
          const r = document.createRange();
          r.setStart(startPos.node, startPos.offset);
          r.setEnd(endPos.node, endPos.offset + 1);
          const text = cleanText.slice(a, b);
          if (!text) continue;
          const index = ttsRanges.length;
          ttsRanges.push(r);
          out.push({ index, text });
        } catch {}
      }
    }
    for (let i = startIdx; i < ns.length; i++) {
      const n = ns[i], off = i === startIdx ? startOff : 0;
      if (off >= n.length) continue;
      const blk = ttsBlockOf(n);
      if (currentBlock && blk !== currentBlock) flushBlock();
      currentBlock = blk;
      slices.push({ node: n, start: off, end: n.length });
    }
    flushBlock();
    return JSON.stringify({ lang, sentences: out });
  }
  function ttsHighlight(index) {
    ttsClearHighlight();
    const r = ttsRanges[index];
    if (!r) return null;
    if (typeof CSS !== 'undefined' && CSS.highlights) CSS.highlights.set('quire-tts', new Highlight(r));
    const rects = Array.from(r.getClientRects()).filter(rc => rc.width > 0 || rc.height > 0);
    const rc = rects[0] || r.getBoundingClientRect();
    if (rc && (rc.width > 0 || rc.height > 0)) {
      if (paged()) {
        const p = rc.left - tx();
        const targetPage = Math.max(0, Math.min(pages - 1, Math.floor((p + 0.5) / W())));
        if (targetPage !== page) {
          stickLast = false;
          setPage(targetPage, true);
          post({ type: 'state', state: state() });
        }
      } else if (rc.top < 16 || rc.bottom > innerHeight - 16) {
        stickLast = false;
        const targetTop = Math.max(0, rc.top + scrollY - Math.round(innerHeight * 0.25));
        se().scrollTo({ top: targetTop, behavior: 'smooth' }); // the scroll listener saves the position
      }
    }
    return 'ok';
  }
  window.__quireTTS = {
    extract: ttsExtract,
    highlight: ttsHighlight,
    clear: ttsClear,
  };

  // Input. Links never navigate the page (a navigation would let WebKit preconnect to the target before the
  // app's policy check); they go to the app, which follows book links and asks before opening web links.
  let suppressUntil = 0, down = null, acc = 0, lock = 0, pressedAt = 0;
  document.addEventListener('click', e => {
    // The click that ends a swipe or a brightness drag does nothing, even when it lands on a link.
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
  // Apple Pencil hover word preview + direct pen drag-to-highlight without interfering with finger gestures.
  let penDrag = null;
  // touch-action is read when a pointer goes down, so pen hover (which precedes contact) switches it off and
  // anything else restores it; finger scroll/selection/page turns never see 'none'.
  // ponytail: a finger landing while the pen still hovers stays un-scrollable until the pen leaves; fine for one-hand use.
  function penTouchAction(on) { document.documentElement.style.touchAction = on ? 'none' : ''; }
  function clearPencilHighlights() {
    penTouchAction(false);
    if (typeof CSS !== 'undefined' && CSS.highlights) {
      CSS.highlights.delete('quire-pencil-hover');
      CSS.highlights.delete('quire-pencil-drag');
    }
  }
  function caretPoint(x, y) {
    if (document.caretRangeFromPoint) {
      const r = document.caretRangeFromPoint(x, y);
      if (r && r.startContainer && r.startContainer.nodeType === 3) return { node: r.startContainer, offset: r.startOffset };
    }
    if (document.caretPositionFromPoint) {
      const p = document.caretPositionFromPoint(x, y);
      if (p && p.offsetNode && p.offsetNode.nodeType === 3) return { node: p.offsetNode, offset: p.offset };
    }
    return null;
  }
  function wordRangeAt(pt) {
    if (!pt || !pt.node || pt.node.nodeType !== 3) return null;
    const t = pt.node.data;
    if (!t || !/\S/.test(t)) return null;
    let a = Math.min(Math.max(0, pt.offset), t.length), b = a;
    while (a > 0 && /[\p{L}\p{N}'’-]/u.test(t[a - 1])) a--;
    while (b < t.length && /[\p{L}\p{N}'’-]/u.test(t[b])) b++;
    if (a >= b) return null;
    try { const r = document.createRange(); r.setStart(pt.node, a); r.setEnd(pt.node, b); return r; } catch { return null; }
  }
  function orderedRange(a, b) {
    if (!a || !b) return null;
    try {
      const r1 = document.createRange(), r2 = document.createRange();
      r1.setStart(a.node, a.offset); r1.collapse(true);
      r2.setStart(b.node, b.offset); r2.collapse(true);
      const cmp = r1.compareBoundaryPoints(Range.START_TO_START, r2);
      const out = document.createRange();
      if (cmp <= 0) { out.setStart(a.node, a.offset); out.setEnd(b.node, b.offset); }
      else { out.setStart(b.node, b.offset); out.setEnd(a.node, a.offset); }
      return out.collapsed ? null : out;
    } catch { return null; }
  }
  addEventListener('pointerout', e => { if (!e.relatedTarget && e.pointerType === 'pen') clearPencilHighlights(); });
  addEventListener('pointerdown', e => {
    if (e.pointerType !== 'pen') penTouchAction(false);
    if (e.isPrimary && e.pointerType === 'pen') {
      if (typeof CSS !== 'undefined' && CSS.highlights) CSS.highlights.delete('quire-pencil-hover');
      const pt = caretPoint(e.clientX, e.clientY);
      penDrag = pt ? { start: pt, cur: pt, x: e.clientX, y: e.clientY } : null;
      down = null;
      return;
    }
    down = e.isPrimary && e.pointerType !== 'mouse' ? { x: e.clientX, y: e.clientY, t: e.timeStamp, ly: e.clientY, axis: null } : null;
  });
  // Vertical one-finger drag on a paged page → brightness deltas (px) to the app. The axis locks after 12 px;
  // a long press (text selection) or an existing selection never counts. Drags starting in the bottom fifth never
  // count either: that's where the swipe up to Home / the app switcher starts, and it must not blast brightness.
  addEventListener('pointermove', e => {
    if (e.isPrimary && e.pointerType === 'pen') {
      penTouchAction(true);
      if (penDrag && e.cancelable) e.preventDefault();
      const pt = caretPoint(e.clientX, e.clientY);
      if (penDrag) {
        if (pt) {
          penDrag.cur = pt;
          const r = orderedRange(penDrag.start, pt);
          if (r && typeof CSS !== 'undefined' && CSS.highlights) CSS.highlights.set('quire-pencil-drag', new Highlight(r));
        }
      } else if (typeof CSS !== 'undefined' && CSS.highlights) {
        const wr = wordRangeAt(pt);
        if (wr) CSS.highlights.set('quire-pencil-hover', new Highlight(wr));
        else CSS.highlights.delete('quire-pencil-hover');
      }
      return;
    }
    if (!down || !e.isPrimary || !paged() || !S.brightness) return;
    if (!down.axis) {
      if (Math.hypot(e.clientX - down.x, e.clientY - down.y) < 12) return;
      const vertical = Math.abs(e.clientY - down.y) > Math.abs(e.clientX - down.x);
      down.axis = vertical && down.y < innerHeight * 0.8 && e.timeStamp - down.t < 500 && !String(getSelection()) ? 'y' : 'x';
    }
    if (down.axis !== 'y' || String(getSelection())) return;
    post({ type: 'brightness', dy: e.clientY - down.ly, h: innerHeight });
    down.ly = e.clientY;
  });
  addEventListener('pointercancel', e => {
    if (e.isPrimary) { down = null; penDrag = null; clearPencilHighlights(); }
  });
  document.addEventListener('selectionchange', reportSelection);
  for (const t of ['touchstart', 'pointerdown']) addEventListener(t, e => { held = true; pressedAt = e.timeStamp; }, true);
  for (const t of ['touchend', 'touchcancel', 'pointerup', 'pointercancel']) addEventListener(t, () => { held = false; reportSelection(); }, true);
  addEventListener('pointerup', e => {
    if (e.isPrimary && e.pointerType === 'pen' && penDrag) {
      const dist = Math.hypot(e.clientX - penDrag.x, e.clientY - penDrag.y);
      const r = orderedRange(penDrag.start, caretPoint(e.clientX, e.clientY) || penDrag.cur);
      penDrag = null;
      clearPencilHighlights();
      penTouchAction(true); // still hovering after lift
      if (dist >= 14 && r && !r.collapsed) {
        const text = String(r).trim();
        if (text) {
          suppressUntil = e.timeStamp + 300;
          const block = r.startContainer.parentElement && r.startContainer.parentElement.closest('p,li,blockquote,dd,dt,h1,h2,h3,h4,h5,h6,td');
          const s = {
            spineIndex: 0,
            start: anchorOf({ node: r.startContainer, offset: r.startOffset }),
            end: anchorOf({ node: r.endContainer, offset: r.endOffset }),
            text,
            context: block ? block.textContent.slice(0, 1200) : null,
          };
          post({ type: 'pencilHighlight', sel: s });
          return;
        }
      }
      return;
    }
    if (!down || !e.isPrimary || !paged()) return;
    if (down.axis === 'y') { suppressUntil = e.timeStamp + 400; down = null; return; }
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
  addEventListener('resize', debounce(() => post({ type: 'state', state: reflow() }), 100));
  // A newly picked bundled font arrives after the reflow that asked for it: paginate again once it's in.
  document.fonts.addEventListener('loadingdone', debounce(() => { if (document.documentElement.classList.contains('quire-ready')) post({ type: 'state', state: reflow() }); }, 50));

  // Engraved ornaments from the Reading Editions design (design/hold-your-place/editions/editions.js), as strings.
  const at = (x, y, k, art) => `<g transform="translate(${x} ${y}) scale(${k})">${art}</g>`;
  const rep = (n, f) => Array.from({ length: n }, (_, i) => f(i)).join('');
  const STAR = '<path fill="currentColor" stroke="none" d="M0 -6Q.6 -.9 4 0Q.6 .8 0 6Q-.6 .8 -4 0Q-.6 -.9 0 -6"/>';
  const LEAF = '<path d="M0 0Q-3 -10 -16 -11Q-12 0 0 0ZM-1 -1L-12 -9M-9 -7L-11 -7M-6 -5L-7 -8"/>';
  const BRANCH = '<path d="M0 0C-18 -9 -34 13 -69 0Q-91 -8 -110 -1M-25 2Q-44 -1 -47 -15M-34 4Q-48 14 -62 9M-68 0Q-78 -1 -81 -10M-6 -2Q-14 -4 -21 -13"/>'
    + at(-46, -11, .8, LEAF) + at(-35, -1, .7, LEAF) + at(-79, -6, .58, LEAF) + at(-18, -8, .75, LEAF)
    + '<g transform="scale(1 -1)">' + at(-46, -9, .8, LEAF) + at(-60, -9, .62, LEAF) + at(-15, 0, .75, LEAF) + at(-78, 3, .6, LEAF)
    + '</g><circle cx="-68" cy="-7" r="2"/><circle cx="-100" cy="-9" r="1.5"/><circle cx="-3" cy="0" r="2"/>';
  const WAVE = '<path d="M-49 7Q-43 3 -37 7T-25 7T-13 7T-1 7T11 7T23 7T35 7T47 7"/>';
  const ART = {
    compass: '<circle r="23"/><circle r="26"/>' + rep(32, i => `<path transform="rotate(${i * 11.25})" d="M0 -20V-23"/>`)
      + rep(8, i => `<g transform="rotate(${i * 45}) scale(${i % 2 ? .62 : 1})"><path d="M-4 -5L0 -33L4 -5L0 0Z"/><path fill="currentColor" d="M0 -5V-32L4 -5Z"/></g>`)
      + '<circle r="3.4" fill="var(--quire-paper)"/>',
    sun: '<g transform="translate(0 4)">' + rep(43, i => `<path transform="rotate(${-90 + i * 180 / 42})" d="M0 -20V-${i % 3 ? 26 : 32}"/>`)
      + '<path d="M-17 0A17 17 0 0 1 17 0M-36 0H36M-13 -10H13M-15 -7H15M-16 -4H16"/></g>' + at(0, 2, .84, WAVE) + at(0, 8, .63, WAVE) + at(0, 14, .38, WAVE),
    rose: rep(8, i => `<g transform="rotate(${i * 45})"><path d="M-4 -9C-19 -24 4 -34 5 -16Q6 -12 4 -9M-2 -12L-4 -18M1 -11L2 -21"/></g>`) + '<circle r="9"/><circle r="6"/>' + at(0, 0, .85, STAR),
    moon: '<path d="M8 -23A24 24 0 1 0 17 17A23 23 0 0 1 8 -23ZM-6 -18Q-34 4 -5 21M-7 -13Q-23 3 -7 18"/>' + at(10, -4, 1.45, STAR) + at(22, -15, .68, STAR) + at(0, 5, .5, STAR),
    sprig: '<path d="M0 25Q-4 0 0 -30Q10 -22 0 -12Q-6 -19 0 -30M-2 6Q-10 -10 -27 -9Q-24 7 -2 6ZM-3 5L-24 -7M0 -1Q7 -19 23 -17Q16 -2 0 -1ZM1 -2L20 -15M0 16Q18 -4 28 6Q17 21 0 16ZM1 16L25 7M-1 22Q-3 14 -19 13Q-15 25 -1 22Z"/><circle cx="-13" cy="-12" r="3"/><circle cx="-21" cy="-20" r="2"/>',
  };
  // The plate: the motif between two arms (ruled for sun and moon, a leafy branch otherwise), 332 × 78.
  function ornament(name) {
    const arms = name === 'sun' || name === 'moon' ? '<path d="M-10 0H-110M-20 -4H-82M-36 4H-68"/>' + at(-5, 0, 1, STAR) + at(-116, 0, .75, STAR) : BRANCH;
    const left = `<g transform="translate(-41 0)">${arms}</g>`;
    return `<svg xmlns="http://www.w3.org/2000/svg" viewBox="-166 -39 332 78" stroke="currentColor" stroke-width="1.12" stroke-linecap="round" stroke-linejoin="round" fill="none">${left}<g transform="scale(-1 1)">${left}</g>${ART[name] || ART.compass}${at(-39, -22, .67, STAR)}${at(39, -22, .67, STAR)}${at(-35, 19, .55, STAR)}${at(35, 19, .55, STAR)}</svg>`;
  }
  // Corner flourishes for the framed initial, stretched to the letter's box.
  const FRAME = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 112" preserveAspectRatio="none" stroke="currentColor" stroke-width="1.4" fill="none">${rep(4, i => `<g transform="translate(${i % 2 ? 100 : 0} ${i > 1 ? 112 : 0}) scale(${i % 2 ? -1 : 1} ${i > 1 ? -1 : 1})"><path d="M6 29Q10 10 29 6M9 9Q22 8 9 19ZM10 43Q23 27 10 23Q17 32 10 43Z"/>${at(13, 52, .78, STAR)}</g>`)}</svg>`;
  // As a CSS url(): the ink replaces currentColor, the paper ground fills the compass hub.
  const svgURL = (svg, ink) => `url("data:image/svg+xml,${encodeURIComponent(svg.replaceAll('currentColor', ink).replaceAll('var(--quire-paper)', S.bg || 'none'))}")`;

  // First <p> after the leading heading, if it is body text: long, not in a quote/figure/table/list, starts with a letter.
  function markDropCap() {
    const body = document.body; if (!body) return;
    const h = body.querySelector('h1,h2,h3,h4,h5,h6') ?? body.querySelector('.quire-ch');
    let short = 0;
    for (const p of body.querySelectorAll('p')) {
      if (h && !(h.compareDocumentPosition(p) & Node.DOCUMENT_POSITION_FOLLOWING)) continue;
      if (p.closest('blockquote,figure,table,ul,ol,dl,aside,nav')) continue;
      const t = p.textContent.trim();
      if (t.length <= 40 && ++short <= 2) continue; // "FIVE YEARS AGO"
      if (t.length >= 120 && /^["'\u2018\u201c(]?\p{L}/u.test(t)) p.classList.add('quire-dc');
      return;
    }
  }

  // The chapter label: the first h1-h3 before the first long paragraph, if it is a short plain-text title in horizontal text.
  // Only a class is added: the heading's text and structure are never touched.
  function markChapter() {
    const body = document.body; if (!body) return;
    const el = taggedLabel(body) ?? untaggedLabel(body);
    if (!el) return;
    {
      const t = el.textContent.trim();
      el.classList.add('quire-ch');
      // The plate crowns the opening: above a bare chapter number set just before the label, else above the label.
      const num = numberAbove(el), plate = num ?? el;
      num?.classList.add('quire-num');
      plate.classList.add('quire-plate');
      if (/^(left|start|justify)$/.test(getComputedStyle(plate).textAlign)) plate.classList.add('quire-left');
      if (!/^[\p{Script=Latin}\p{N}\s.,;:'"\u2018\u2019\u201c\u201d!?&()\-\u2013\u2014]+$/u.test(t)) el.classList.add('quire-nl');
      // All capitals (in the text or by the publisher's CSS): a script set in capitals is unreadable, so Script uses Roman.
      if (/\p{Lu}/u.test(t) && (t === t.toUpperCase() || getComputedStyle(el).textTransform === 'uppercase')) el.classList.add('quire-caps');
      return;
    }
  }
  // Plain text short enough for a label, in horizontal writing (WebKit may report horizontal as 'lr-tb').
  const labelText = el => {
    const t = el.textContent.trim();
    return t && t.length <= 40 && !el.querySelector('img,svg,ruby,math') && !/^(vertical|tb)/.test(getComputedStyle(el).writingMode) ? t : null;
  };
  // The first h1-h3 before the first long paragraph.
  function taggedLabel(body) {
    for (const el of body.querySelectorAll('h1,h2,h3,p')) {
      if (el.tagName === 'P') { if (el.textContent.trim().length >= 120) return null; continue; }
      return labelText(el) ? el : null;
    }
    return null;
  }
  // No heading tags (books converted from other formats): the first short block before the first long paragraph that is
  // set bold or larger than the text, and has a letter (a bare "1" stays as it is).
  function untaggedLabel(body) {
    const first = [...body.querySelectorAll('p,div')].find(p => p.textContent.trim().length >= 120 && !p.querySelector('p,div'));
    if (!first) return null;
    const size = parseFloat(getComputedStyle(first).fontSize);
    for (const el of body.querySelectorAll('p,div,blockquote,center')) {
      if (!(el.compareDocumentPosition(first) & Node.DOCUMENT_POSITION_FOLLOWING)) return null;
      if (el.querySelector('p,div,blockquote,center')) continue; // the innermost block holds the label
      const t = labelText(el);
      if (!t || !/\p{L}/u.test(t)) continue;
      const parts = [el, ...el.querySelectorAll('*')].filter(e => e.textContent.trim() === t).map(e => getComputedStyle(e));
      if (parts.some(cs => parseInt(cs.fontWeight) >= 600 || parseFloat(cs.fontSize) >= size * 1.15)) return el;
    }
    return null;
  }
  // The block just before the label, if it holds only a number ("1", "17", "IV").
  function numberAbove(el) {
    const blocks = [...document.body.querySelectorAll('p,div,blockquote,center,h1,h2,h3,h4,h5,h6')]
      .filter(b => !b.querySelector('p,div,blockquote,center,h1,h2,h3,h4,h5,h6') && b.textContent.trim() && el.compareDocumentPosition(b) & Node.DOCUMENT_POSITION_PRECEDING);
    const prev = blocks.at(-1);
    return prev && !prev.contains(el) && /^([0-9]{1,3}|[IVXLC]{1,7})\.?$/.test(prev.textContent.trim()) ? prev : null;
  }
  // A script label that wraps goes back to the publisher's heading. Re-measured on every layout, after the stylesheet.
  function fitChapter() {
    for (const el of document.querySelectorAll('.quire-ch')) {
      el.classList.remove('quire-ch-off');
      if (S.chapter !== 'calligraphy' || el.classList.contains('quire-nl') || el.classList.contains('quire-caps')) continue;
      const lh = parseFloat(getComputedStyle(el).lineHeight);
      const text = document.createRange(); text.selectNodeContents(el); // the text alone, not the plate above it
      if (lh > 0 && text.getBoundingClientRect().height > lh * 1.5) el.classList.add('quire-ch-off');
    }
  }

  addEventListener('load', async () => {
    await document.fonts.ready;
    markChapter();
    markDropCap(); // after markChapter: a book without heading tags anchors on its label
    document.documentElement.appendChild(style); // last in cascade order
    const q = new URLSearchParams(location.search);
    const num = k => q.has(k) ? +q.get(k) : null;
    post({ type: 'ready', state: layout({ a: q.get('a'), id: q.get('id'), f: num('f'), p: num('p') ?? 0 }) });
  });
})();
