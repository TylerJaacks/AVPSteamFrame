'use strict';

// The connection to simcast on the Mac: receives H.264 video over a
// WebSocket, decodes it with WebCodecs, and sends input back.
//
// Messages in:  text    {t:"config", w, h, stereo, codec}
//               binary  37-byte header (flags, send time, head pose) + H.264
// Messages out: text    {t:"move"|"down"|"up"|"scroll"|"key"|"pose"|...}
//
// All page scripts share one scope and load in the order index.html lists.

let ws = null;
let decoder = null;
let cfg = null;
let gotKey = false;
let latest = null;
let dirty = false;
let decoded = 0;
let fps = 0;
let problem = '';
const framePoses = new Map(); // frame timestamp -> head pose it was rendered from
let latestPose = null;

/** Width over height of what one eye sees. */
function eyeAspect() {
  if (!cfg) return 16 / 9;
  return (cfg.stereo ? cfg.w / 2 : cfg.w) / cfg.h;
}

function send(obj) {
  if (ws && ws.readyState === WebSocket.OPEN) ws.send(JSON.stringify(obj));
}

function resetDecoder() {
  if (decoder && decoder.state !== 'closed') decoder.close();
  gotKey = false;
  decoder = new VideoDecoder({
    output(frame) {
      if (latest) latest.close();
      latest = frame;
      latestPose = framePoses.get(frame.timestamp) || null;
      for (const key of framePoses.keys()) { if (key <= frame.timestamp) framePoses.delete(key); else break; }
      dirty = true;
      decoded++;
    },
    error(e) {
      console.warn('decoder error', e);
      resetDecoder();
      send({ t: 'key' });
    },
  });
  decoder.configure({ codec: cfg.codec, optimizeForLatency: true });
}

function connect() {
  if (!('VideoDecoder' in window)) {
    problem = 'This browser cannot decode the stream on this address. Open the page as http://localhost (see README).';
    return;
  }
  ws = new WebSocket(`ws://${location.hostname}:${Number(location.port || 80) + 1}`);
  ws.binaryType = 'arraybuffer';
  ws.onopen = () => { problem = ''; };
  ws.onclose = () => {
    problem = 'Disconnected from the Mac. Retrying…';
    cfg = null;
    setTimeout(connect, 1000);
  };
  ws.onmessage = (ev) => {
    if (typeof ev.data === 'string') {
      const msg = JSON.parse(ev.data);
      if (msg.t === 'config') {
        cfg = msg;
        resetDecoder();
        buildPanel();
      }
      return;
    }
    if (!cfg || !decoder || decoder.state !== 'configured') return;
    const HEADER = 37; // flags, send time (f64 ms), pose (7 x f32)
    const head = new DataView(ev.data, 0, HEADER);
    const flags = head.getUint8(0);
    const isKey = (flags & 1) === 1;
    if (!gotKey && !isKey) return;
    if (decoder.decodeQueueSize > 4 && !isKey) {
      // Falling behind: drop to the next keyframe rather than add delay.
      gotKey = false;
      send({ t: 'key' });
      return;
    }
    gotKey = true;
    const timestamp = Math.round(head.getFloat64(1, true) * 1000);
    if (flags & 2) {
      const f = [];
      for (let i = 0; i < 7; i++) f.push(head.getFloat32(9 + i * 4, true));
      framePoses.set(timestamp, { p: f.slice(0, 3), q: f.slice(3) });
    }
    decoder.decode(new EncodedVideoChunk({
      type: isKey ? 'key' : 'delta',
      timestamp,
      data: new Uint8Array(ev.data, HEADER),
    }));
  };
}

setInterval(() => {
  fps = decoded;
  decoded = 0;
  if (problem) statusEl.textContent = problem;
  else if (!cfg) statusEl.textContent = 'Waiting for the visionOS Simulator window on the Mac…';
  else statusEl.textContent = `${cfg.w}×${cfg.h}${cfg.stereo ? ' stereo' : ''} · ${fps} fps`;
}, 1000);
