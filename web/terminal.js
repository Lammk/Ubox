'use strict';
const post = message => window.webkit.messageHandlers.pty.postMessage(message);
function openLink(event, url) {
    if (!event.isTrusted || event.button !== 0) return;
    event.preventDefault();
    post({openURL:url});
}
const term = new Terminal({fontFamily:'Menlo, monospace',fontSize:13,scrollback:5000,cursorBlink:true,
    linkHandler:{activate:openLink},
    theme:{background:'#0b1016',foreground:'#e1e7f1',cursor:'#6aebbd',selectionBackground:'#345679',green:'#59dca4'}});
const fit = new FitAddon.FitAddon();
term.loadAddon(fit);
term.loadAddon(new WebLinksAddon.WebLinksAddon(openLink));
const screenElement = document.getElementById('screen');
term.open(screenElement);
term.textarea.setAttribute('autocorrect','off');
term.textarea.setAttribute('autocapitalize','off');
term.textarea.spellcheck=false;
const mods={Ctrl:false,Alt:false,Shift:false};
let functions=false;
const nav=document.getElementById('keys');
const fn=document.getElementById('fn');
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
    const row = functions ? Array.from({length:12},(_,i)=>'F'+(i+1)) : ['Esc','Tab','←','↓','↑','→','Home','End','Ins','Del','PgUp','PgDn','⌫','↵'];
    nav.replaceChildren();
    for (const name of [...Object.keys(mods), ...row]) {
        const button=document.createElement('button');
        button.textContent=name;
        button.onmousedown=e=>e.preventDefault();
        button.onclick=()=>{
            if (name in mods) { mods[name]=!mods[name]; update(); }
            else send(KeyMap.key(name,mods,term.modes.applicationCursorKeysMode));
            term.focus();
        };
        nav.appendChild(button);
    }
    nav.scrollLeft=0;
    fn.textContent=functions?'ABC':'Fn';
    update();
}
fn.onmousedown=e=>e.preventDefault();
fn.onclick=()=>{functions=!functions;render();term.focus();};
render();
window.receive = encoded => term.write(Uint8Array.from(atob(encoded),c=>c.charCodeAt(0)),()=>post({ack:true}));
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
}
new ResizeObserver(layout).observe(screenElement);
requestAnimationFrame(layout);

const menu = document.getElementById('menu');
const copyBtn = document.getElementById('copy-btn');
const pasteBtn = document.getElementById('paste-btn');
const clearBtn = document.getElementById('clear-btn');
const pasteBarBtn = document.getElementById('paste');
const toast = document.getElementById('toast');
let toastTimer = null;
function showToast(msg) {
    toast.textContent = msg;
    toast.style.display = 'block';
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => { toast.style.display = 'none'; }, 1200);
}
function hideMenu() { menu.classList.remove('show'); }
function showMenu() {
    copyBtn.style.display = term.hasSelection() ? 'inline-block' : 'none';
    menu.classList.add('show');
}
function doCopy() {
    const text = term.getSelection();
    if (text) { post({copy:text}); showToast('Copied'); }
    term.clearSelection();
    hideMenu();
    term.focus();
}
function doPaste() {
    post({paste:true});
    hideMenu();
    term.focus();
}
for (const btn of [copyBtn, pasteBtn, clearBtn, pasteBarBtn]) {
    btn.onmousedown = e => e.preventDefault();
}
copyBtn.onclick = doCopy;
pasteBtn.onclick = doPaste;
pasteBarBtn.onclick = doPaste;
clearBtn.onclick = () => { term.clearSelection(); hideMenu(); term.focus(); };

function cellAt(touch) {
    const xtermScreen = screenElement.querySelector('.xterm-screen') || screenElement;
    const rect = xtermScreen.getBoundingClientRect();
    const cellW = Math.max(1, rect.width / Math.max(1, term.cols));
    const cellH = Math.max(1, rect.height / Math.max(1, term.rows));
    const col = Math.min(term.cols - 1, Math.max(0, Math.floor((touch.clientX - rect.left) / cellW)));
    const row = Math.min(term.rows - 1, Math.max(0, Math.floor((touch.clientY - rect.top) / cellH)));
    return { col, row: term.buffer.active.viewportY + row, cellH };
}

let touchState = null;
let wheelGesture = null;
function midpoint([a, b]) {
    return {x:(a.clientX+b.clientX)/2, y:(a.clientY+b.clientY)/2};
}
function scrollWheel(point, steps) {
    if (term.modes.mouseTrackingMode === 'none' && term.buffer.active.type === 'normal') {
        term.scrollLines(steps);
        return;
    }
    // Let xterm encode the active mouse protocol or alternate-screen keys.
    const surface = screenElement.querySelector('.xterm-screen');
    for (let i=0; i<Math.abs(steps); i++) {
        surface.dispatchEvent(new WheelEvent('wheel', {
            bubbles:true, cancelable:true, clientX:point.x, clientY:point.y,
            deltaMode:WheelEvent.DOM_DELTA_LINE, deltaY:Math.sign(steps)
        }));
    }
}
screenElement.addEventListener('touchstart', e => {
    if (e.touches.length !== 1) {
        clearTimeout(touchState?.timer);
        touchState = null;
        wheelGesture = null;
        if (e.touches.length === 2 && Array.from(e.touches).every(t => t.target.closest('.xterm'))) {
            e.preventDefault();
            e.stopPropagation();
            hideMenu();
            wheelGesture = {y:midpoint(e.touches).y, step:Math.max(16,cellAt(e.touches[0]).cellH)};
        }
        return;
    }
    if (e.target.closest('#menu')) return;
    const t = e.touches[0];
    const pos = cellAt(t);
    touchState = {
        startX: t.clientX,
        startY: t.clientY,
        lastY: t.clientY,
        accumY: 0,
        cellH: pos.cellH,
        anchorCol: pos.col,
        anchorRow: pos.row,
        selecting: false,
        moved: false,
        timer: setTimeout(() => {
            if (!touchState || touchState.moved) return;
            touchState.selecting = true;
            term.select(touchState.anchorCol, touchState.anchorRow, 1);
            showMenu();
        }, 380)
    };
}, { capture:true, passive:false });

screenElement.addEventListener('touchmove', e => {
    if (wheelGesture) {
        e.preventDefault();
        e.stopPropagation();
        if (e.touches.length !== 2) return;
        const point = midpoint(e.touches);
        const steps = Math.trunc((point.y-wheelGesture.y)/wheelGesture.step);
        if (steps) {
            wheelGesture.y += steps*wheelGesture.step;
            scrollWheel(point, steps);
        }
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
            touchState.accumY += touchState.lastY - t.clientY;
            touchState.lastY = t.clientY;
            const lines = Math.trunc(touchState.accumY / touchState.cellH);
            if (lines !== 0) {
                term.scrollLines(lines);
                touchState.accumY -= lines * touchState.cellH;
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
}, { capture:true, passive:false });

screenElement.addEventListener('touchend', e => {
    if (wheelGesture) {
        e.preventDefault();
        if (!e.touches.length) wheelGesture = null;
        return;
    }
    if (!touchState) return;
    clearTimeout(touchState.timer);
    if (touchState.selecting) {
        e.preventDefault();
        showMenu();
    } else if (!touchState.moved && !e.target.closest('#menu')) {
        if (menu.classList.contains('show')) {
            term.clearSelection();
            hideMenu();
        }
    }
    touchState = null;
}, { passive: false });

screenElement.addEventListener('touchcancel', () => {
    wheelGesture = null;
    clearTimeout(touchState?.timer);
    touchState = null;
}, { passive: true });
