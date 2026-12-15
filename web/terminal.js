'use strict';
const savedFont = Number(localStorage.getItem('ubox.fontSize'));
const initialFont = Number.isFinite(savedFont) ? Math.min(24, Math.max(9, savedFont)) : 13;
const term = new Terminal({fontFamily:'Menlo, monospace',fontSize:initialFont,scrollback:5000,cursorBlink:true,
    theme:{background:'#0b1016',foreground:'#e1e7f1',cursor:'#6aebbd',selectionBackground:'#345679',green:'#59dca4'}});
const post = message => window.webkit.messageHandlers.pty.postMessage(message);
const haptic = style => post({haptic:style||'light'});
const fit = new FitAddon.FitAddon();
term.loadAddon(fit);
const screenElement = document.getElementById('screen');
term.open(screenElement);
term.textarea.setAttribute('autocorrect','off');
term.textarea.setAttribute('autocapitalize','off');
term.textarea.spellcheck=false;

const mods={Ctrl:false,Alt:false,Shift:false};
const MODES = ['nav','fn','sym'];
const SYMBOLS = ['/','~','|','-','_','>','<','{','}','[',']','\\','"',"'",'`',';',':','=','+','&','$','*'];
let modeIndex=0;
const nav=document.getElementById('keys');
const fn=document.getElementById('fn');
const settingsBtn=document.getElementById('settings');
const toBottomBtn=document.getElementById('to-bottom');

function update() {
    for (const b of nav.children) if (b.textContent in mods) b.setAttribute('aria-pressed',String(mods[b.textContent]));
}
function send(data) {
    const bytes=new TextEncoder().encode(data);
    for (let pos=0;pos<bytes.length;pos+=8192) post({input:btoa(String.fromCharCode(...bytes.subarray(pos,pos+8192)))});
    for (const m of Object.keys(mods)) mods[m]=false;
    update();
}
function render() {
    const mode = MODES[modeIndex];
    const row = mode==='fn'
        ? Array.from({length:12},(_,i)=>'F'+(i+1))
        : mode==='sym'
        ? SYMBOLS
        : ['Esc','Tab','←','↓','↑','→','Home','End','Ins','Del','PgUp','PgDn','⌫','↵'];
    nav.replaceChildren();
    for (const name of [...Object.keys(mods), ...row]) {
        const button=document.createElement('button');
        button.textContent=name;
        button.onmousedown=e=>e.preventDefault();
        button.onclick=()=>{
            haptic('light');
            if (name in mods) { mods[name]=!mods[name]; update(); }
            else if (mode==='sym') send(KeyMap.text(name,mods));
            else send(KeyMap.key(name,mods,term.modes.applicationCursorKeysMode));
            term.focus();
        };
        nav.appendChild(button);
    }
    nav.scrollLeft=0;
    fn.textContent = mode==='nav' ? 'Fn' : mode==='fn' ? 'Sym' : 'ABC';
    update();
}
fn.onmousedown=e=>e.preventDefault();
fn.onclick=()=>{haptic('light');modeIndex=(modeIndex+1)%MODES.length;render();term.focus();};
settingsBtn.onmousedown=e=>e.preventDefault();
settingsBtn.onclick=()=>{haptic('light');post({settings:true});};
render();

window.receive = encoded => term.write(Uint8Array.from(atob(encoded),c=>c.charCodeAt(0)),()=>{
    post({ack:true});
    updateScrollButton();
});
window.receivePaste = encoded => {
    const bytes = Uint8Array.from(atob(encoded), c => c.charCodeAt(0));
    term.paste(new TextDecoder().decode(bytes));
    term.focus();
};
term.onData(d=>send(KeyMap.text(d,mods)));
term.onBinary(d=>post({input:btoa(d)}));
function layout() {
    if (screenElement.clientHeight<25) return;
    fit.fit(); post({cols:term.cols,rows:term.rows});
    updateScrollButton();
}
new ResizeObserver(layout).observe(screenElement);
requestAnimationFrame(layout);

const menu = document.getElementById('menu');
const linkBtn = document.getElementById('link-btn');
const copyBtn = document.getElementById('copy-btn');
const pasteBtn = document.getElementById('paste-btn');
const fontDecBtn = document.getElementById('font-dec');
const fontIncBtn = document.getElementById('font-inc');
const clearBtn = document.getElementById('clear-btn');
const pasteBarBtn = document.getElementById('paste');
const toast = document.getElementById('toast');
let toastTimer = null;
let pendingURL = null;

function showToast(msg) {
    toast.textContent = msg;
    toast.style.display = 'block';
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { toast.style.display = 'none'; }, 1200);
}
function setFontSize(size) {
    const next = Math.min(24, Math.max(9, Math.round(size)));
    if (term.options.fontSize === next) return;
    term.options.fontSize = next;
    try { localStorage.setItem('ubox.fontSize', String(next)); } catch {}
    layout();
    showToast(next + 'px');
}
function hideMenu() {
    pendingURL = null;
    linkBtn.style.display = 'none';
    menu.classList.remove('show');
}
function showMenu() {
    copyBtn.style.display = term.hasSelection() ? 'inline-block' : 'none';
    linkBtn.style.display = pendingURL ? 'inline-block' : 'none';
    menu.classList.add('show');
}
function doCopy() {
    const text = term.getSelection();
    if (text) { haptic('light'); post({copy:text}); showToast('Copied'); }
    term.clearSelection();
    hideMenu();
    term.focus();
}
function doPaste() {
    haptic('light');
    post({paste:true});
    hideMenu();
    term.focus();
}
for (const btn of [linkBtn, copyBtn, pasteBtn, fontDecBtn, fontIncBtn, clearBtn, pasteBarBtn, toBottomBtn]) {
    btn.onmousedown = e => e.preventDefault();
}
linkBtn.onclick = () => {
    if (pendingURL) { haptic('light'); post({openURL:pendingURL}); }
    hideMenu();
    term.focus();
};
copyBtn.onclick = doCopy;
pasteBtn.onclick = doPaste;
pasteBarBtn.onclick = doPaste;
fontDecBtn.onclick = () => { haptic('light'); setFontSize(term.options.fontSize - 1); };
fontIncBtn.onclick = () => { haptic('light'); setFontSize(term.options.fontSize + 1); };
clearBtn.onclick = () => { term.clearSelection(); hideMenu(); term.focus(); };

function updateScrollButton() {
    const buf = term.buffer.active;
    toBottomBtn.classList.toggle('show', buf.viewportY < buf.baseY);
}
term.onScroll(updateScrollButton);
toBottomBtn.onclick = () => {
    haptic('light');
    cancelMomentum();
    term.scrollToBottom();
    updateScrollButton();
    term.focus();
};

// OSC 52 clipboard support (vim, tmux, neovim, CLI tools)
if (term.parser && term.parser.registerOscHandler) {
    term.parser.registerOscHandler(52, data => {
        const sep = data.indexOf(';');
        if (sep < 0) return false;
        const payload = data.slice(sep + 1);
        if (!payload || payload === '?') return true;
        try {
            const bytes = Uint8Array.from(atob(payload), c => c.charCodeAt(0));
            const text = new TextDecoder().decode(bytes);
            if (text) { post({copy:text}); showToast('Copied'); }
        } catch {}
        return true;
    });
}

function cellAt(touch) {
    const xtermScreen = screenElement.querySelector('.xterm-screen') || screenElement;
    const rect = xtermScreen.getBoundingClientRect();
    const cellW = Math.max(1, rect.width / Math.max(1, term.cols));
    const cellH = Math.max(1, rect.height / Math.max(1, term.rows));
    const col = Math.min(term.cols - 1, Math.max(0, Math.floor((touch.clientX - rect.left) / cellW)));
    const row = Math.min(term.rows - 1, Math.max(0, Math.floor((touch.clientY - rect.top) / cellH)));
    return { col, row: term.buffer.active.viewportY + row, cellH };
}

function urlAtCell(col, bufferRow) {
    const line = term.buffer.active.getLine(bufferRow);
    if (!line) return null;
    const text = line.translateToString(true);
    const re = /https?:\/\/[^\s<>"'`)\]]+/g;
    let m;
    while ((m = re.exec(text)) !== null) {
        let url = m[0].replace(/[.,;:!?]+$/, '');
        if (col >= m.index && col < m.index + url.length) return url;
    }
    return null;
}

let momentumRaf = 0;
function cancelMomentum() {
    if (momentumRaf) { cancelAnimationFrame(momentumRaf); momentumRaf = 0; }
}
function startMomentum(velocityPxPerFrame, cellH) {
    cancelMomentum();
    let v = velocityPxPerFrame;
    let accum = 0;
    function step() {
        v *= 0.90;
        if (Math.abs(v) < 0.6) { momentumRaf = 0; return; }
        accum += v;
        const lines = Math.trunc(accum / cellH);
        if (lines !== 0) {
            term.scrollLines(lines);
            accum -= lines * cellH;
            updateScrollButton();
        }
        momentumRaf = requestAnimationFrame(step);
    }
    momentumRaf = requestAnimationFrame(step);
}

let touchState = null;
let pinchState = null;
screenElement.addEventListener('touchstart', e => {
    if (e.target.closest('#menu') || e.target.closest('#to-bottom')) return;
    cancelMomentum();
    if (e.touches.length === 2) {
        clearTimeout(touchState?.timer);
        touchState = null;
        const [a, b] = e.touches;
        pinchState = {
            dist: Math.hypot(a.clientX - b.clientX, a.clientY - b.clientY),
            baseFont: term.options.fontSize
        };
        return;
    }
    if (e.touches.length !== 1) {
        clearTimeout(touchState?.timer);
        touchState = null;
        pinchState = null;
        return;
    }
    pinchState = null;
    const t = e.touches[0];
    const pos = cellAt(t);
    touchState = {
        startX: t.clientX,
        startY: t.clientY,
        lastY: t.clientY,
        lastTime: performance.now(),
        velocity: 0,
        accumY: 0,
        cellH: pos.cellH,
        anchorCol: pos.col,
        anchorRow: pos.row,
        selecting: false,
        moved: false,
        timer: setTimeout(() => {
            if (!touchState || touchState.moved) return;
            touchState.selecting = true;
            haptic('medium');
            term.select(touchState.anchorCol, touchState.anchorRow, 1);
            showMenu();
        }, 380)
    };
}, { passive: true });

screenElement.addEventListener('touchmove', e => {
    if (pinchState && e.touches.length === 2) {
        e.preventDefault();
        const [a, b] = e.touches;
        const dist = Math.hypot(a.clientX - b.clientX, a.clientY - b.clientY);
        if (pinchState.dist > 10) setFontSize(pinchState.baseFont * (dist / pinchState.dist));
        return;
    }
    if (!touchState || e.touches.length !== 1) return;
    const t = e.touches[0];
    const dx = t.clientX - touchState.startX;
    const dy = t.clientY - touchState.startY;
    if (!touchState.selecting) {
        if (Math.hypot(dx, dy) > 10) {
            touchState.moved = true;
            clearTimeout(touchState.timer);
            hideMenu();
        }
        if (touchState.moved) {
            e.preventDefault();
            const now = performance.now();
            const stepY = touchState.lastY - t.clientY;
            const dt = Math.max(1, now - touchState.lastTime);
            touchState.velocity = touchState.velocity * 0.6 + (stepY / dt * 16.6) * 0.4;
            touchState.lastTime = now;
            touchState.accumY += stepY;
            touchState.lastY = t.clientY;
            const lines = Math.trunc(touchState.accumY / touchState.cellH);
            if (lines !== 0) {
                term.scrollLines(lines);
                touchState.accumY -= lines * touchState.cellH;
                updateScrollButton();
            }
        }
        return;
    }
    e.preventDefault();
    const cur = cellAt(t);
    const a = touchState.anchorRow * term.cols + touchState.anchorCol;
    const b = cur.row * term.cols + cur.col;
    const from = Math.min(a, b);
    const to = Math.max(a, b);
    term.select(from % term.cols, Math.floor(from / term.cols), to - from + 1);
}, { passive: false });

screenElement.addEventListener('touchend', e => {
    if (pinchState && e.touches.length < 2) {
        pinchState = null;
        return;
    }
    if (!touchState) return;
    clearTimeout(touchState.timer);
    if (touchState.selecting) {
        showMenu();
    } else if (touchState.moved) {
        if (Math.abs(touchState.velocity) > 3) startMomentum(touchState.velocity, touchState.cellH);
    } else if (!e.target.closest('#menu') && !e.target.closest('#to-bottom')) {
        const hitURL = urlAtCell(touchState.anchorCol, touchState.anchorRow);
        if (hitURL) {
            pendingURL = hitURL;
            showMenu();
        } else if (menu.classList.contains('show')) {
            term.clearSelection();
            hideMenu();
        }
    }
    touchState = null;
}, { passive: true });

screenElement.addEventListener('touchcancel', () => {
    clearTimeout(touchState?.timer);
    touchState = null;
    pinchState = null;
}, { passive: true });
