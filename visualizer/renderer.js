// Generic 3D scene renderer. Given a Canvas 2D ctx, camera, theme,
// a node position map, and a list of edges, draws the whole scene with
// proper depth sorting, glow, and animated message packets on edges.

// Build edges from parent_identity relations.
function buildEdges(positions) {
  const edges = [];
  for (const [id, node] of positions.entries()) {
    if (node.parent_identity && positions.has(node.parent_identity)) {
      const parent = positions.get(node.parent_identity);
      edges.push({
        from: parent,
        to: node,
        id: `${parent.identity}->${id}`,
      });
    }
  }
  return edges;
}

// Build "synaptic" edges for the neural variation: every agent also links to
// a few same-layer same-project peers (non-hierarchical lateral connections)
function buildSynapticEdges(positions) {
  const edges = buildEdges(positions);
  const byLayer = {};
  for (const n of positions.values()) {
    const k = `${n.role}|${n.project || '_'}`;
    (byLayer[k] ||= []).push(n);
  }
  for (const group of Object.values(byLayer)) {
    for (let i = 0; i < group.length; i++) {
      // connect to the next 1-2 neighbors in group
      for (let j = 1; j <= 2 && i + j < group.length; j++) {
        edges.push({ from: group[i], to: group[i+j], id: `syn-${group[i].identity}-${group[i+j].identity}`, synaptic: true });
      }
    }
  }
  return edges;
}

// Main draw. opts:
//   style: 'neural' | 'swarm' | 'constellation'
//   showLabels: bool
//   hoveredId, selectedId
//   time: ms
//   theme: THEMES[...]
function renderScene(ctx, w, h, cam, theme, positions, edges, opts) {
  const { style, showLabels, hoveredId, selectedId, time } = opts;

  // ---- background ----
  const bgGrad = ctx.createRadialGradient(w/2, h/2, 0, w/2, h/2, Math.max(w,h)*0.7);
  bgGrad.addColorStop(0, theme.bg2);
  bgGrad.addColorStop(1, theme.bg);
  ctx.fillStyle = bgGrad;
  ctx.fillRect(0, 0, w, h);

  // Starfield (cheap): deterministic dots
  drawStars(ctx, w, h, theme, time);

  // Style-specific background flourish
  if (style === 'neural') drawNeuralGrid(ctx, w, h, cam, theme);
  if (style === 'constellation') drawOrbitRings(ctx, w, h, cam, theme);

  // ---- project all nodes ----
  const projected = [];
  for (const node of positions.values()) {
    const p = cam.project(node.pos, w, h);
    if (!p) continue;
    projected.push({ node, p });
  }
  // Depth sort far->near
  projected.sort((a, b) => b.p.depth - a.p.depth);

  // ---- project edges (with their midpoints) ----
  const projEdges = [];
  for (const e of edges) {
    const a = cam.project(e.from.pos, w, h);
    const c = cam.project(e.to.pos, w, h);
    if (!a || !c) continue;
    // Midpoint bow - pull toward center for neural style
    let mid;
    if (style === 'neural') {
      mid = [(e.from.pos[0]+e.to.pos[0])/2, (e.from.pos[1]+e.to.pos[1])/2 + 30, (e.from.pos[2]+e.to.pos[2])/2];
    } else if (style === 'constellation') {
      // Curve inward toward center
      const m = [(e.from.pos[0]+e.to.pos[0])/2*0.6, (e.from.pos[1]+e.to.pos[1])/2, (e.from.pos[2]+e.to.pos[2])/2*0.6];
      mid = m;
    } else {
      // Swarm: slight organic droop
      const m = [(e.from.pos[0]+e.to.pos[0])/2, (e.from.pos[1]+e.to.pos[1])/2 - 20, (e.from.pos[2]+e.to.pos[2])/2];
      mid = m;
    }
    const b = cam.project(mid, w, h);
    if (!b) continue;
    const avgDepth = (a.depth + c.depth) / 2;
    projEdges.push({ e, a, b, c, depth: avgDepth });
  }
  projEdges.sort((x, y) => y.depth - x.depth);

  // ---- draw edges ----
  for (const pe of projEdges) {
    drawEdge(ctx, pe, theme, opts);
  }

  // ---- draw message packets on active edges ----
  drawPackets(ctx, projEdges, theme, time, style);

  // ---- draw nodes ----
  const nodeHits = [];
  for (const { node, p } of projected) {
    const isSel = node.identity === selectedId;
    const isHover = node.identity === hoveredId;
    const drawn = drawNode(ctx, p, node, theme, time, { isSel, isHover, style });
    nodeHits.push({ node, p, r: drawn.hitR });
  }

  // ---- labels pass (always on top) ----
  if (showLabels) {
    ctx.font = '10px ui-monospace, "SF Mono", Menlo, monospace';
    ctx.textAlign = 'center';
    ctx.textBaseline = 'top';
    // Sort: selected > hovered > senior roles > depth (closer first), so important labels win collision
    const roleRank = { overseer: 0, director: 1, supervisor: 2, worker: 3, 'test-enforcer': 3, researcher: 3, deployer: 3 };
    const sorted = [...projected].sort((a, b) => {
      const aPri = (a.node.identity === selectedId ? -100 : 0) + (a.node.identity === hoveredId ? -50 : 0) + (roleRank[a.node.role] ?? 9);
      const bPri = (b.node.identity === selectedId ? -100 : 0) + (b.node.identity === hoveredId ? -50 : 0) + (roleRank[b.node.role] ?? 9);
      if (aPri !== bPri) return aPri - bPri;
      return a.p.depth - b.p.depth;
    });
    // Occupancy grid (48x16 cells)
    const cellW = 110, cellH = 14;
    const occupied = new Set();
    const cellKey = (x, y) => `${Math.floor(x/cellW)},${Math.floor(y/cellH)}`;
    for (const { node, p } of sorted) {
      if (p.depth > 1400) continue;
      const isSel = node.identity === selectedId;
      const isHover = node.identity === hoveredId;
      const important = isSel || isHover || node.role === 'overseer' || node.role === 'director';
      if (!important && p.scale < 0.5) continue;
      const short = shortName(node.identity);
      const r = nodeRadius(node, p, style);
      const labelY = p.y + r + 5;
      // Collision test against several cells the label spans
      const halfW = Math.min(60, short.length * 3.5);
      const keys = [
        cellKey(p.x - halfW, labelY),
        cellKey(p.x, labelY),
        cellKey(p.x + halfW, labelY),
      ];
      if (!isSel && !isHover && keys.some(k => occupied.has(k))) continue;
      keys.forEach(k => occupied.add(k));
      ctx.fillStyle = hexA(theme.fg, isSel || isHover ? 1 : 0.55);
      ctx.fillText(short, p.x, labelY);
    }
  }

  return nodeHits;
}

// ---- helpers ----
function nodeRadius(node, p, style) {
  const baseByRole = {
    overseer: 14, director: 11, supervisor: 9,
    worker: 6, 'test-enforcer': 6, researcher: 6, deployer: 6,
  };
  const base = baseByRole[node.role] || 6;
  return Math.max(2, base * p.scale * 1.6);
}

function shortName(identity) {
  // e.g. "supervisor:airl-workflow:jbarnes:01" -> "airl-workflow"
  const parts = identity.split(':');
  if (parts.length >= 2) return parts[1];
  return identity;
}

function drawNode(ctx, p, node, theme, time, { isSel, isHover, style }) {
  const role = theme.roles[node.role] || theme.roles.worker;
  const st = theme.status[node.status] || theme.status.idle;
  const r = nodeRadius(node, p, style);
  const pulsePhase = (time / 600 + hashId(node.identity)) % (Math.PI * 2);
  const pulseFactor = st.pulse ? (0.85 + 0.25 * Math.sin(pulsePhase)) : 1;
  const alpha = st.alpha;

  const core = st.tint || role.core;
  const glow = st.tint || role.glow;
  // Outer glow
  drawGlow(ctx, p.x, p.y, r * 4 * pulseFactor, glow, alpha * 0.7);
  // Inner ring
  ctx.strokeStyle = hexA(glow, alpha);
  ctx.lineWidth = Math.max(0.5, 1.2 * p.scale);
  ctx.beginPath();
  ctx.arc(p.x, p.y, r * 1.6, 0, Math.PI * 2);
  ctx.stroke();
  // Core
  drawCore(ctx, p.x, p.y, r, core, alpha);
  // Hotspot white
  drawCore(ctx, p.x, p.y, r * 0.45, '#ffffff', alpha * 0.9);

  if (isSel || isHover) {
    ctx.strokeStyle = hexA('#ffffff', isSel ? 0.95 : 0.55);
    ctx.lineWidth = 1.5;
    ctx.beginPath();
    ctx.arc(p.x, p.y, r * 2.4, 0, Math.PI * 2);
    ctx.stroke();
    // Selection crosshair
    if (isSel) {
      ctx.strokeStyle = hexA('#ffffff', 0.35);
      ctx.beginPath();
      ctx.moveTo(p.x - r*3.2, p.y); ctx.lineTo(p.x - r*2.6, p.y);
      ctx.moveTo(p.x + r*2.6, p.y); ctx.lineTo(p.x + r*3.2, p.y);
      ctx.moveTo(p.x, p.y - r*3.2); ctx.lineTo(p.x, p.y - r*2.6);
      ctx.moveTo(p.x, p.y + r*2.6); ctx.lineTo(p.x, p.y + r*3.2);
      ctx.stroke();
    }
  }

  return { hitR: r * 2.4 };
}

function drawEdge(ctx, pe, theme, opts) {
  const { e, a, b, c } = pe;
  const fromRole = theme.roles[e.from.role] || theme.roles.worker;
  const toRole = theme.roles[e.to.role] || theme.roles.worker;
  // Gradient edge from parent color to child color
  const grad = ctx.createLinearGradient(a.x, a.y, c.x, c.y);
  const fromActive = e.from.status === 'active' && e.to.status === 'active';
  const baseA = fromActive ? 0.55 : 0.18;
  const edgeAlpha = e.synaptic ? baseA * 0.4 : baseA;
  grad.addColorStop(0, hexA(fromRole.glow, edgeAlpha));
  grad.addColorStop(1, hexA(toRole.glow, edgeAlpha));
  ctx.strokeStyle = grad;
  ctx.lineWidth = e.synaptic ? 0.5 : 1;
  // Highlight selected edges
  if (opts.selectedId && (e.from.identity === opts.selectedId || e.to.identity === opts.selectedId)) {
    ctx.lineWidth = 2;
  }
  ctx.beginPath();
  ctx.moveTo(a.x, a.y);
  ctx.quadraticCurveTo(b.x, b.y, c.x, c.y);
  ctx.stroke();
}

function drawPackets(ctx, projEdges, theme, time, style) {
  for (const pe of projEdges) {
    const { e, a, b, c } = pe;
    if (e.synaptic) continue;
    if (e.from.status !== 'active' || e.to.status !== 'active') continue;
    const speed = 0.00055;
    const hash = hashId(e.id);
    const t = ((time * speed + hash) % 1);
    const pt = bezAt(a, b, c, t);
    const role = theme.roles[e.to.role] || theme.roles.worker;
    drawGlow(ctx, pt.x, pt.y, 10, role.core, 0.9);
    drawCore(ctx, pt.x, pt.y, 1.8, '#ffffff', 1);
    // Trail
    for (let k = 1; k <= 4; k++) {
      const tt = t - k * 0.04;
      if (tt < 0) continue;
      const pk = bezAt(a, b, c, tt);
      drawCore(ctx, pk.x, pk.y, 1.2, role.core, 0.3 - k*0.05);
    }
  }
}

function drawStars(ctx, w, h, theme, time) {
  // ~60 cheap twinkling stars
  for (let i = 0; i < 60; i++) {
    const sx = ((i * 9301 + 49297) % 233280) / 233280 * w;
    const sy = ((i * 233280 + 49297) % 9301) / 9301 * h;
    const tw = 0.3 + 0.3 * Math.sin(time / 800 + i);
    ctx.fillStyle = hexA(theme.fg, 0.12 + tw * 0.12);
    ctx.fillRect(sx, sy, 1, 1);
  }
}

function drawNeuralGrid(ctx, w, h, cam, theme) {
  ctx.strokeStyle = theme.grid;
  ctx.lineWidth = 0.5;
  const size = 900;
  const steps = 8;
  const ys = [-340, -80, 180, 440];
  for (const y of ys) {
    // Draw grid plane at this y level
    ctx.beginPath();
    for (let i = -steps; i <= steps; i++) {
      const p1 = cam.project([i * size/steps, y, -size], w, h);
      const p2 = cam.project([i * size/steps, y, size], w, h);
      if (p1 && p2) { ctx.moveTo(p1.x, p1.y); ctx.lineTo(p2.x, p2.y); }
      const p3 = cam.project([-size, y, i * size/steps], w, h);
      const p4 = cam.project([size, y, i * size/steps], w, h);
      if (p3 && p4) { ctx.moveTo(p3.x, p3.y); ctx.lineTo(p4.x, p4.y); }
    }
    ctx.stroke();
  }
}

function drawOrbitRings(ctx, w, h, cam, theme) {
  ctx.strokeStyle = theme.grid;
  ctx.lineWidth = 0.6;
  const radii = [220, 420, 640];
  for (const r of radii) {
    ctx.beginPath();
    const SEG = 96;
    let first = true;
    for (let i = 0; i <= SEG; i++) {
      const a = (i / SEG) * Math.PI * 2;
      const p = cam.project([Math.cos(a)*r, 0, Math.sin(a)*r], w, h);
      if (!p) { first = true; continue; }
      if (first) { ctx.moveTo(p.x, p.y); first = false; }
      else ctx.lineTo(p.x, p.y);
    }
    ctx.stroke();
  }
}

function hashId(s) {
  let h = 2166136261;
  for (let i = 0; i < s.length; i++) {
    h ^= s.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  return ((h >>> 0) % 10000) / 10000 * Math.PI * 2;
}

window.buildEdges = buildEdges;
window.buildSynapticEdges = buildSynapticEdges;
window.renderScene = renderScene;
window.nodeRadius = nodeRadius;
window.shortName = shortName;
