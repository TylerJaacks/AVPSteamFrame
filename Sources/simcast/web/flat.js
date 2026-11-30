'use strict';

// The ordinary browser-tab view: the picture fitted to the window, with
// mouse, wheel and keyboard passed through. In stereo it shows the left eye.

// ---- keyboard: browser key codes to macOS virtual keys

const KEYS = {
  KeyA: 0, KeyS: 1, KeyD: 2, KeyF: 3, KeyH: 4, KeyG: 5, KeyZ: 6, KeyX: 7, KeyC: 8, KeyV: 9, KeyB: 11,
  KeyQ: 12, KeyW: 13, KeyE: 14, KeyR: 15, KeyY: 16, KeyT: 17, Digit1: 18, Digit2: 19, Digit3: 20,
  Digit4: 21, Digit6: 22, Digit5: 23, Equal: 24, Digit9: 25, Digit7: 26, Minus: 27, Digit8: 28,
  Digit0: 29, BracketRight: 30, KeyO: 31, KeyU: 32, BracketLeft: 33, KeyI: 34, KeyP: 35, Enter: 36,
  KeyL: 37, KeyJ: 38, Quote: 39, KeyK: 40, Semicolon: 41, Backslash: 42, Comma: 43, Slash: 44,
  KeyN: 45, KeyM: 46, Period: 47, Tab: 48, Space: 49, Backquote: 50, Backspace: 51, Escape: 53,
  ArrowLeft: 123, ArrowRight: 124, ArrowDown: 125, ArrowUp: 126,
};

function onKey(e, down) {
  const code = KEYS[e.code];
  if (code === undefined || session) return;
  e.preventDefault();
  send({ t: 'key', code, down, shift: e.shiftKey, ctrl: e.ctrlKey, alt: e.altKey, meta: e.metaKey });
}
canvas.addEventListener('keydown', (e) => onKey(e, true));
canvas.addEventListener('keyup', (e) => onKey(e, false));

// ---- view

function flatScale() {
  const ca = canvas.width / canvas.height;
  const va = eyeAspect();
  return va > ca ? [1, ca / va] : [va / ca, 1];
}

function flatUV(e) {
  const r = canvas.getBoundingClientRect();
  const [sx, sy] = flatScale();
  const nx = ((e.clientX - r.left) / r.width) * 2 - 1;
  const ny = ((e.clientY - r.top) / r.height) * 2 - 1;
  return { x: (nx / sx + 1) / 2, y: (ny / sy + 1) / 2 };
}

const inside = (p) => p.x >= 0 && p.x <= 1 && p.y >= 0 && p.y <= 1;

canvas.addEventListener('pointermove', (e) => {
  const p = flatUV(e);
  if (inside(p) || e.buttons) send({ t: 'move', ...p });
});
canvas.addEventListener('pointerdown', (e) => {
  canvas.focus();
  const p = flatUV(e);
  if (e.button !== 0 || !inside(p)) return;
  canvas.setPointerCapture(e.pointerId);
  send({ t: 'down', ...p });
});
canvas.addEventListener('pointerup', (e) => { if (e.button === 0) send({ t: 'up' }); });
canvas.addEventListener('wheel', (e) => {
  e.preventDefault();
  send({ t: 'scroll', dx: -e.deltaX, dy: -e.deltaY });
}, { passive: false });

function flatFrame() {
  if (!session) {
    const w = Math.round(canvas.clientWidth * devicePixelRatio);
    const h = Math.round(canvas.clientHeight * devicePixelRatio);
    if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
    gl.bindFramebuffer(gl.FRAMEBUFFER, null);
    gl.viewport(0, 0, w, h);
    gl.clearColor(0.043, 0.047, 0.059, 1);
    gl.clear(gl.COLOR_BUFFER_BIT);
    gl.useProgram(program);
    uploadFrame();
    const [sx, sy] = flatScale();
    draw(quad, [sx, 0, 0, 0, 0, sy, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1], null, cfg && cfg.stereo ? LEFT_HALF : WHOLE);
  }
  requestAnimationFrame(flatFrame);
}
