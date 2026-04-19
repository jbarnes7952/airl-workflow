// Shared 3D math, camera controller, and canvas renderer helpers.
// Pure Canvas 2D with manual perspective projection — keeps the aesthetic tight.

// ----- vec3 helpers -----
const V = {
  sub: (a, b) => [a[0]-b[0], a[1]-b[1], a[2]-b[2]],
  add: (a, b) => [a[0]+b[0], a[1]+b[1], a[2]+b[2]],
  scale: (a, s) => [a[0]*s, a[1]*s, a[2]*s],
  len: (a) => Math.hypot(a[0], a[1], a[2]),
  norm: (a) => { const l = V.len(a) || 1; return [a[0]/l, a[1]/l, a[2]/l]; },
  dot: (a, b) => a[0]*b[0] + a[1]*b[1] + a[2]*b[2],
  cross: (a, b) => [a[1]*b[2]-a[2]*b[1], a[2]*b[0]-a[0]*b[2], a[0]*b[1]-a[1]*b[0]],
};

// ----- Orbit Camera -----
class OrbitCamera {
  constructor({ yaw = 0.6, pitch = -0.25, dist = 900, target = [0,0,0], fov = 800 } = {}) {
    this.yaw = yaw;
    this.pitch = pitch;
    this.dist = dist;
    this.target = target;
    this.fov = fov; // focal length in px (determines how wide the perspective is)
    this.targetYaw = yaw;
    this.targetPitch = pitch;
    this.targetDist = dist;
    this.autoSpin = 0.0003; // subtle drift when not interacted
    this.lastInteract = 0;
  }

  update(dt) {
    // Ease toward target
    this.yaw += (this.targetYaw - this.yaw) * 0.15;
    this.pitch += (this.targetPitch - this.pitch) * 0.15;
    this.dist += (this.targetDist - this.dist) * 0.15;
    // Gentle autospin after idle
    const idleMs = performance.now() - this.lastInteract;
    if (idleMs > 2000) {
      this.targetYaw += this.autoSpin * dt;
    }
  }

  get position() {
    const cp = Math.cos(this.pitch), sp = Math.sin(this.pitch);
    const cy = Math.cos(this.yaw), sy = Math.sin(this.yaw);
    return [
      this.target[0] + this.dist * cp * sy,
      this.target[1] + this.dist * sp,
      this.target[2] + this.dist * cp * cy,
    ];
  }

  // Project world point to screen. Returns {x, y, depth, scale} or null if behind camera.
  project(p, width, height) {
    // Build view matrix manually
    const cp = Math.cos(this.pitch), sp = Math.sin(this.pitch);
    const cy = Math.cos(this.yaw), sy = Math.sin(this.yaw);
    // Translate
    const tx = p[0] - this.target[0];
    const ty = p[1] - this.target[1];
    const tz = p[2] - this.target[2];
    // Rotate yaw around Y
    const rx = tx * cy - tz * sy;
    const rz = tx * sy + tz * cy;
    // Rotate pitch around X
    const ry2 = ty * cp - rz * sp;
    const rz2 = ty * sp + rz * cp;
    // Move camera back by dist
    const camZ = rz2 - this.dist;
    const depth = -camZ;
    if (depth < 10) return null;
    const f = this.fov;
    const scale = f / depth;
    return {
      x: width / 2 + rx * scale,
      y: height / 2 - ry2 * scale,
      depth,
      scale,
    };
  }

  onDrag(dx, dy) {
    this.targetYaw += dx * 0.005;
    this.targetPitch = Math.max(-1.3, Math.min(1.3, this.targetPitch - dy * 0.005));
    this.lastInteract = performance.now();
  }

  onZoom(delta) {
    this.targetDist = Math.max(200, Math.min(3000, this.targetDist * (1 + delta * 0.0015)));
    this.lastInteract = performance.now();
  }
}

// ----- Attach pointer controls to a canvas -----
function attachCamControls(canvas, cam) {
  let dragging = false;
  let lx = 0, ly = 0;
  canvas.addEventListener('pointerdown', (e) => {
    dragging = true;
    lx = e.clientX; ly = e.clientY;
    canvas.setPointerCapture(e.pointerId);
  });
  canvas.addEventListener('pointerup', (e) => {
    dragging = false;
    try { canvas.releasePointerCapture(e.pointerId); } catch(_){}
  });
  canvas.addEventListener('pointermove', (e) => {
    if (!dragging) return;
    cam.onDrag(e.clientX - lx, e.clientY - ly);
    lx = e.clientX; ly = e.clientY;
  });
  canvas.addEventListener('wheel', (e) => {
    e.preventDefault();
    cam.onZoom(e.deltaY);
  }, { passive: false });
}

// ----- Shared glow-disc draw -----
function drawGlow(ctx, x, y, r, color, alpha = 1) {
  const grad = ctx.createRadialGradient(x, y, 0, x, y, r);
  grad.addColorStop(0, hexA(color, 0.9 * alpha));
  grad.addColorStop(0.35, hexA(color, 0.5 * alpha));
  grad.addColorStop(1, hexA(color, 0));
  ctx.fillStyle = grad;
  ctx.beginPath();
  ctx.arc(x, y, r, 0, Math.PI * 2);
  ctx.fill();
}

function drawCore(ctx, x, y, r, color, alpha = 1) {
  ctx.fillStyle = hexA(color, alpha);
  ctx.beginPath();
  ctx.arc(x, y, r, 0, Math.PI * 2);
  ctx.fill();
}

// hex -> rgba
function hexA(hex, a) {
  const h = hex.replace('#','');
  const n = parseInt(h.length === 3 ? h.split('').map(c=>c+c).join('') : h, 16);
  const r = (n >> 16) & 255, g = (n >> 8) & 255, b = n & 255;
  return `rgba(${r},${g},${b},${a})`;
}

// Catmull-Rom-ish curved edge between two 3D points, projected.
function drawCurvedEdge(ctx, p1, p2, cam, w, h, color, alpha, bowFactor = 0.25) {
  const mid = [(p1[0]+p2[0])/2, (p1[1]+p2[1])/2, (p1[2]+p2[2])/2];
  // Bow toward origin slightly (gives neural-net curve vibe)
  const d = V.sub(mid, [0,0,0]);
  const bow = [mid[0] + d[0] * bowFactor, mid[1] + d[1] * bowFactor * 0.3, mid[2] + d[2] * bowFactor];
  const a = cam.project(p1, w, h);
  const b = cam.project(bow, w, h);
  const c = cam.project(p2, w, h);
  if (!a || !b || !c) return null;
  ctx.strokeStyle = hexA(color, alpha);
  ctx.beginPath();
  ctx.moveTo(a.x, a.y);
  ctx.quadraticCurveTo(b.x, b.y, c.x, c.y);
  ctx.stroke();
  return { a, b, c };
}

// Evaluate a quadratic bezier at t, given 2D projected points a,b,c
function bezAt(a, b, c, t) {
  const u = 1 - t;
  return {
    x: u*u*a.x + 2*u*t*b.x + t*t*c.x,
    y: u*u*a.y + 2*u*t*b.y + t*t*c.y,
  };
}

window.V = V;
window.OrbitCamera = OrbitCamera;
window.attachCamControls = attachCamControls;
window.drawGlow = drawGlow;
window.drawCore = drawCore;
window.hexA = hexA;
window.drawCurvedEdge = drawCurvedEdge;
window.bezAt = bezAt;
