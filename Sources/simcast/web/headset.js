'use strict';

// The WebXR headset view.
//
// Panel mode:    the picture on a curved panel fixed in the room.
// Tracking mode: your head drives the simulator's camera (needs the hook),
//                and the picture fills a 90-degree window that follows it.
// With a stereo stream, each eye is shown its own half of the picture.

const RADIUS = 1.5;   // metres from the viewer to the curved panel
const ARC_WIDTH = 2.6; // metres of panel measured along the curve
let panel = null;
let panelArc = ARC_WIDTH / RADIUS;
let panelHeight = 1.6;

function buildPanel() {
  const aspect = eyeAspect();
  panelArc = ARC_WIDTH / RADIUS;
  panelHeight = ARC_WIDTH / aspect;
  const steps = 48;
  const data = [];
  for (let i = 0; i <= steps; i++) {
    const u = i / steps;
    const a = (u - 0.5) * panelArc;
    const x = RADIUS * Math.sin(a), z = -RADIUS * Math.cos(a);
    data.push(x, -panelHeight / 2, z, u, 1, x, panelHeight / 2, z, u, 0);
  }
  panel = mesh(data);
}
buildPanel();

let session = null;
let refSpace = null;
let xrMode = null;
let anchor = null;       // { pos: [x,y,z], yaw } where the panel is centred
let recenter = true;
let activeSource = null;
let lastSent = { x: -1, y: -1 };
let tracking = false;   // head tracking: your head drives the simulator's camera
let trackButtonWas = false;
let trackRef = null;      // head position and yaw when tracking was switched on
let poseHistory = [];     // recent head matrices, to place the picture where it was rendered from

// The simulator renders a 90-degree-wide view; the picture is drawn to fill
// exactly that much of your vision so the simulated world holds still.
const VIEW_DISTANCE = 2;
const TAN_HALF_FOV_X = 1;
// Rough delay between a head pose leaving and its picture arriving (ms).
const LAG_MS = Number(new URLSearchParams(location.search).get('lag') || 80);

function setTracking(on, headMatrix) {
  if (tracking === on) return;
  tracking = on;
  send({ t: 'up' });
  if (on) {
    trackRef = { pos: [headMatrix[12], headMatrix[13], headMatrix[14]], yaw: Math.atan2(headMatrix[8], headMatrix[10]) };
    poseHistory = [];
  } else {
    recenter = true;
  }
}

function quatFromMatrix(m) {
  const tr = m[0] + m[5] + m[10];
  let x, y, z, w;
  if (tr > 0) {
    const s = Math.sqrt(tr + 1) * 2;
    w = s / 4; x = (m[6] - m[9]) / s; y = (m[8] - m[2]) / s; z = (m[1] - m[4]) / s;
  } else if (m[0] > m[5] && m[0] > m[10]) {
    const s = Math.sqrt(1 + m[0] - m[5] - m[10]) * 2;
    w = (m[6] - m[9]) / s; x = s / 4; y = (m[1] + m[4]) / s; z = (m[8] + m[2]) / s;
  } else if (m[5] > m[10]) {
    const s = Math.sqrt(1 + m[5] - m[0] - m[10]) * 2;
    w = (m[8] - m[2]) / s; x = (m[1] + m[4]) / s; y = s / 4; z = (m[6] + m[9]) / s;
  } else {
    const s = Math.sqrt(1 + m[10] - m[0] - m[5]) * 2;
    w = (m[1] - m[4]) / s; x = (m[8] + m[2]) / s; y = (m[6] + m[9]) / s; z = s / 4;
  }
  return [x, y, z, w];
}

/** Head pose relative to where tracking started, in the simulator's axes. */
function sendHeadPose(m) {
  const half = -trackRef.yaw / 2;
  const cy = Math.cos(half), sy = Math.sin(half);       // inverse of the starting yaw
  const [x, y, z, w] = quatFromMatrix(m);
  const q = [cy * x + sy * z, cy * y + sy * w, cy * z - sy * x, cy * w - sy * y];
  const c = Math.cos(-trackRef.yaw), sn = Math.sin(-trackRef.yaw);
  const dx = m[12] - trackRef.pos[0], dy = m[13] - trackRef.pos[1], dz = m[14] - trackRef.pos[2];
  send({ t: 'pose', p: [c * dx + sn * dz, dy, -sn * dx + c * dz], q });
}

/** The head matrix a frame was rendered from, rebuilt from the pose that came with it. */
function matrixFromFramePose(pose) {
  const [x, y, z, w] = pose.q;
  const r = [1 - 2 * (y * y + z * z), 2 * (x * y + z * w), 2 * (x * z - y * w),
             2 * (x * y - z * w), 1 - 2 * (x * x + z * z), 2 * (y * z + x * w),
             2 * (x * z + y * w), 2 * (y * z - x * w), 1 - 2 * (x * x + y * y)];
  const c = Math.cos(trackRef.yaw), s = Math.sin(trackRef.yaw);
  const turn = (vx, vy, vz) => [c * vx + s * vz, vy, -s * vx + c * vz]; // back out of the tracking start frame
  const a = turn(r[0], r[1], r[2]), b = turn(r[3], r[4], r[5]), d = turn(r[6], r[7], r[8]);
  const t = turn(pose.p[0], pose.p[1], pose.p[2]);
  return new Float32Array([a[0], a[1], a[2], 0, b[0], b[1], b[2], 0, d[0], d[1], d[2], 0,
    t[0] + trackRef.pos[0], t[1] + trackRef.pos[1], t[2] + trackRef.pos[2], 1]);
}

function anchorMatrix() {
  const c = Math.cos(anchor.yaw), s = Math.sin(anchor.yaw);
  return new Float32Array([c, 0, -s, 0, 0, 1, 0, 0, s, 0, c, 0, anchor.pos[0], anchor.pos[1], anchor.pos[2], 1]);
}

let surface = null; // matrix placing the picture this frame (panel anchor, or delayed head pose)

/** A ray in the picture's own space: origin and direction. */
function localRay(m) {
  const s = surface;
  const inv = (x, y, z) => [s[0] * x + s[1] * y + s[2] * z, s[4] * x + s[5] * y + s[6] * z, s[8] * x + s[9] * y + s[10] * z];
  return { o: inv(m[12] - s[12], m[13] - s[13], m[14] - s[14]), d: inv(-m[8], -m[9], -m[10]) };
}

/** Where a ray meets the picture: picture coordinates plus a matrix for the cursor dot. */
function hitPanel(transform) {
  if (!surface) return null;
  const { o, d } = localRay(transform.matrix);
  if (tracking) {
    if (d[2] > -1e-6) return null;
    const t = (-VIEW_DISTANCE - o[2]) / d[2];
    if (t <= 0) return null;
    const px = o[0] + t * d[0], py = o[1] + t * d[1];
    const halfW = VIEW_DISTANCE * TAN_HALF_FOV_X, halfH = halfW / eyeAspect();
    const x = px / (2 * halfW) + 0.5, y = 0.5 - py / (2 * halfH);
    if (x < 0 || x > 1 || y < 0 || y > 1) return null;
    const k = 0.012;
    return { x, y, dot: [k, 0, 0, 0, 0, k, 0, 0, 0, 0, k, 0, px, py, -VIEW_DISTANCE + 0.01, 1] };
  }
  const A = d[0] * d[0] + d[2] * d[2];
  if (A < 1e-9) return null;
  const B = 2 * (o[0] * d[0] + o[2] * d[2]);
  const C = o[0] * o[0] + o[2] * o[2] - RADIUS * RADIUS;
  const disc = B * B - 4 * A * C;
  if (disc < 0) return null;
  const t = (-B + Math.sqrt(disc)) / (2 * A);
  if (t <= 0) return null;
  const p = [o[0] + t * d[0], o[1] + t * d[1], o[2] + t * d[2]];
  const angle = Math.atan2(p[0], -p[2]);
  const x = angle / panelArc + 0.5, y = 0.5 - p[1] / panelHeight;
  if (x < 0 || x > 1 || y < 0 || y > 1) return null;
  const r = RADIUS - 0.01, ca = Math.cos(angle), sa = Math.sin(angle), k = 0.009;
  return { x, y, dot: [ca * k, 0, sa * k, 0, 0, k, 0, 0, 0, 0, k, 0, r * sa, p[1], -r * ca, 1] };
}

function pointerSource() {
  const sources = [...session.inputSources];
  if (activeSource && sources.includes(activeSource)) return activeSource;
  // Prefer an eye-gaze source when the browser offers one, then a controller.
  return sources.find((s) => s.targetRayMode === 'gaze' || s.targetRayMode === 'transient-pointer')
    || sources.find((s) => s.targetRayMode === 'tracked-pointer') || null;
}

function pointerHit(frame, viewerPose) {
  const src = pointerSource();
  if (src) {
    const pose = frame.getPose(src.targetRaySpace, refSpace);
    return pose ? hitPanel(pose.transform) : null;
  }
  return hitPanel(viewerPose.transform); // no controllers: aim with the head
}

function xrFrame(time, frame) {
  session.requestAnimationFrame(xrFrame);
  const pose = frame.getViewerPose(refSpace);
  if (!pose) return;
  const head = pose.transform.matrix;

  if (recenter) {
    recenter = false;
    anchor = { pos: [head[12], head[13], head[14]], yaw: Math.atan2(head[8], head[10]) };
  }

  // A / X on either controller switches head tracking on and off.
  const trackButton = [...session.inputSources].some(
    (s) => s.gamepad && s.gamepad.buttons[4] && s.gamepad.buttons[4].pressed);
  if (trackButton && !trackButtonWas) setTracking(!tracking, head);
  trackButtonWas = trackButton;

  if (tracking) {
    sendHeadPose(head);
    // Draw the picture where your head was when that picture was rendered,
    // so turning your head does not drag the simulated world along with it.
    poseHistory.push({ time, m: new Float32Array(head) });
    while (poseHistory.length > 2 && poseHistory[1].time <= time - LAG_MS) poseHistory.shift();
    // Best: the exact pose that came with the picture. Otherwise an estimate from the usual delay.
    surface = latestPose ? matrixFromFramePose(latestPose) : poseHistory[0].m;
  } else {
    surface = anchorMatrix();
  }

  const hit = pointerHit(frame, pose);
  if (hit && (Math.abs(hit.x - lastSent.x) > 0.0005 || Math.abs(hit.y - lastSent.y) > 0.0005)) {
    lastSent = { x: hit.x, y: hit.y };
    send({ t: 'move', x: hit.x, y: hit.y });
  }
  const src = pointerSource();
  const axes = src && src.gamepad ? src.gamepad.axes : null;
  if (axes && axes.length >= 4 && (Math.abs(axes[2]) > 0.15 || Math.abs(axes[3]) > 0.15)) {
    send({ t: 'scroll', dx: -axes[2] * 25, dy: -axes[3] * 25 });
  }

  const layer = session.renderState.baseLayer;
  gl.bindFramebuffer(gl.FRAMEBUFFER, layer.framebuffer);
  const opaque = session.environmentBlendMode === 'opaque' || !session.environmentBlendMode;
  gl.clearColor(opaque ? 0.04 : 0, opaque ? 0.045 : 0, opaque ? 0.06 : 0, opaque ? 1 : 0);
  gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT);
  gl.useProgram(program);
  uploadFrame();

  const stereo = !!(cfg && cfg.stereo);
  const halfW = VIEW_DISTANCE * TAN_HALF_FOV_X, halfH = halfW / eyeAspect();
  const viewQuad = [halfW, 0, 0, 0, 0, halfH, 0, 0, 0, 0, 1, 0, 0, 0, -VIEW_DISTANCE, 1];
  const dot = hit ? mul(surface, hit.dot) : null;
  for (const view of pose.views) {
    const vp = layer.getViewport(view);
    gl.viewport(vp.x, vp.y, vp.width, vp.height);
    const viewProj = mul(view.projectionMatrix, view.transform.inverse.matrix);
    const crop = !stereo ? WHOLE : view.eye === 'right' ? RIGHT_HALF : LEFT_HALF;
    if (tracking) {
      // Each eye's picture is centred on that eye, so far-away things in the
      // simulator look far away rather than stuck to a screen two metres off.
      const place = new Float32Array(surface);
      if (stereo) {
        const e = view.transform.matrix;
        place[12] += e[12] - head[12]; place[13] += e[13] - head[13]; place[14] += e[14] - head[14];
      }
      draw(quad, mul(viewProj, mul(place, viewQuad)), null, crop);
    } else {
      draw(panel, mul(viewProj, surface), null, crop);
    }
    if (dot) draw(quad, mul(viewProj, dot), [1, 1, 1, 0.95]);
  }
}

function hitFromEvent(e) {
  const pose = e.frame.getPose(e.inputSource.targetRaySpace, refSpace);
  return pose ? hitPanel(pose.transform) : null;
}

async function enterXR() {
  try {
    session = await navigator.xr.requestSession(xrMode, { optionalFeatures: ['local-floor'] });
    await gl.makeXRCompatible();
    session.updateRenderState({ baseLayer: new XRWebGLLayer(session, gl) });
    refSpace = await session.requestReferenceSpace('local');
  } catch (err) {
    problem = `Could not start the headset view: ${err.message}`;
    if (session) session.end().catch(() => {});
    session = null;
    return;
  }
  recenter = true;
  activeSource = null;
  session.addEventListener('selectstart', (e) => {
    activeSource = e.inputSource;
    const hit = hitFromEvent(e);
    if (hit) send({ t: 'down', x: hit.x, y: hit.y });
  });
  session.addEventListener('selectend', () => send({ t: 'up' }));
  session.addEventListener('squeezestart', () => { if (!tracking) recenter = true; }); // grip: bring the panel in front of you
  session.addEventListener('end', () => { tracking = false; send({ t: 'up' }); session = null; });
  session.requestAnimationFrame(xrFrame);
}

async function initXR() {
  if (!navigator.xr) {
    enterBtn.textContent = 'Headset view unavailable in this browser';
    return;
  }
  const ar = await navigator.xr.isSessionSupported('immersive-ar').catch(() => false);
  const vr = ar ? false : await navigator.xr.isSessionSupported('immersive-vr').catch(() => false);
  xrMode = ar ? 'immersive-ar' : vr ? 'immersive-vr' : null;
  if (!xrMode) {
    enterBtn.textContent = 'Headset view unavailable in this browser';
    return;
  }
  enterBtn.textContent = ar ? 'Enter headset view (passthrough)' : 'Enter headset view';
  enterBtn.disabled = false;
  enterBtn.addEventListener('click', enterXR);
}
