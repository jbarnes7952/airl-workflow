// Three layout algorithms. Each takes the agents array and returns a map:
//   identity -> { pos: [x,y,z], role, status, ... (agent fields) }

// --- Shared: group agents by parent, count leaves for weighting ---
function indexAgents(agents) {
  const byId = new Map();
  for (const a of agents) byId.set(a.identity, { ...a, children: [] });
  for (const a of agents) {
    if (a.parent_identity && byId.has(a.parent_identity)) {
      byId.get(a.parent_identity).children.push(byId.get(a.identity));
    }
  }
  const roots = [];
  for (const a of byId.values()) if (!a.parent_identity || !byId.has(a.parent_identity)) roots.push(a);
  return { byId, roots };
}

// ===== Layout A: Neural Mesh =====
// Stacks roles on Z-axis layers. Within each layer, agents spread on a plane
// with slight jitter. Inspired by feed-forward neural network visualizations.
function layoutNeural(agents) {
  const { byId } = indexAgents(agents);
  // Z-layer per role (depth into scene)
  const roleZ = {
    overseer: 400,
    director: 180,
    supervisor: -50,
    worker: -260,
    'test-enforcer': -260,
    researcher: -260,
    deployer: -260,
  };
  // Group by (role, project) to form clusters within a layer
  const layers = {};
  for (const a of agents) {
    const z = roleZ[a.role] ?? -260;
    const key = `${a.role}|${a.project || '_'}`;
    if (!layers[z]) layers[z] = {};
    if (!layers[z][key]) layers[z][key] = [];
    layers[z][key].push(a);
  }

  const positions = new Map();
  for (const zStr of Object.keys(layers)) {
    const z = +zStr;
    const clusters = Object.values(layers[z]);
    const totalInLayer = clusters.reduce((s, c) => s + c.length, 0);
    // Arrange cluster centers on a ring within the layer
    const layerRadius = Math.min(400, 80 + totalInLayer * 9);
    clusters.forEach((cluster, ci) => {
      const ang = (ci / clusters.length) * Math.PI * 2;
      const cx = totalInLayer <= 1 ? 0 : Math.cos(ang) * layerRadius;
      const cy = totalInLayer <= 1 ? 0 : Math.sin(ang) * layerRadius * 0.4;
      cluster.forEach((agent, i) => {
        const n = cluster.length;
        let ox = 0, oy = 0;
        if (n > 1) {
          // Grid within cluster
          const cols = Math.ceil(Math.sqrt(n));
          const row = Math.floor(i / cols), col = i % cols;
          ox = (col - (cols-1)/2) * 60;
          oy = (row - Math.floor(n/cols)/2) * 60;
        }
        // Small deterministic jitter for organic feel
        const j = seededJitter(agent.identity);
        positions.set(agent.identity, {
          ...byId.get(agent.identity),
          pos: [cx + ox + j[0]*20, cy + oy + j[1]*20, z + j[2]*15]
        });
      });
    });
  }
  // Re-center around origin (avoid off-axis drift from uneven role distribution)
  let cx = 0, cy = 0, cz = 0, n = 0;
  for (const p of positions.values()) { cx += p.pos[0]; cy += p.pos[1]; cz += p.pos[2]; n++; }
  if (n > 0) { cx /= n; cy /= n; cz /= n; }
  for (const p of positions.values()) { p.pos = [p.pos[0]-cx, p.pos[1]-cy, p.pos[2]-cz]; }
  return positions;
}

// ===== Layout B: Living Swarm (force-directed-ish) =====
// Simple iterative relaxation: children are attracted to parent at a target
// radius; siblings repel each other. Run for fixed iterations at build time.
function layoutSwarm(agents) {
  const { byId, roots } = indexAgents(agents);
  const nodes = Array.from(byId.values());
  // Init: spherical fib spiral
  const n = nodes.length;
  nodes.forEach((a, i) => {
    const phi = Math.acos(1 - 2 * (i + 0.5) / n);
    const theta = Math.PI * (1 + Math.sqrt(5)) * i;
    const r = 380;
    a.pos = [r*Math.sin(phi)*Math.cos(theta), r*Math.cos(phi), r*Math.sin(phi)*Math.sin(theta)];
  });
  // Root(s) pinned center
  for (const r of roots) r.pos = [0, 180, 0];

  const depthRadius = [0, 200, 340, 480, 600];
  for (let iter = 0; iter < 180; iter++) {
    // Parent attraction
    for (const a of nodes) {
      if (!a.parent_identity) continue;
      const p = byId.get(a.parent_identity);
      if (!p) continue;
      const dir = V.sub(a.pos, p.pos);
      const d = V.len(dir) || 1;
      const target = depthRadius[Math.min(a.depth, depthRadius.length-1)] - depthRadius[Math.min(a.depth-1, depthRadius.length-1) || 0];
      const spring = (d - target) * 0.05;
      const nd = V.norm(dir);
      a.pos = V.sub(a.pos, V.scale(nd, spring));
    }
    // Sibling repulsion (same parent)
    const byParent = new Map();
    for (const a of nodes) {
      const k = a.parent_identity || '_root';
      if (!byParent.has(k)) byParent.set(k, []);
      byParent.get(k).push(a);
    }
    for (const group of byParent.values()) {
      for (let i = 0; i < group.length; i++) {
        for (let j = i+1; j < group.length; j++) {
          const dir = V.sub(group[i].pos, group[j].pos);
          const d = V.len(dir) || 1;
          const push = Math.max(0, 120 - d) * 0.08;
          if (push > 0) {
            const nd = V.norm(dir);
            group[i].pos = V.add(group[i].pos, V.scale(nd, push));
            group[j].pos = V.sub(group[j].pos, V.scale(nd, push));
          }
        }
      }
    }
    // Global weak repulsion between all nodes
    for (let i = 0; i < nodes.length; i++) {
      for (let j = i+1; j < nodes.length; j++) {
        const dir = V.sub(nodes[i].pos, nodes[j].pos);
        const d = V.len(dir) || 1;
        if (d < 60) {
          const push = (60 - d) * 0.06;
          const nd = V.norm(dir);
          nodes[i].pos = V.add(nodes[i].pos, V.scale(nd, push));
          nodes[j].pos = V.sub(nodes[j].pos, V.scale(nd, push));
        }
      }
    }
    // Keep roots near center
    for (const r of roots) r.pos = [r.pos[0]*0.3, 180, r.pos[2]*0.3];
  }
  const positions = new Map();
  for (const a of nodes) positions.set(a.identity, a);
  return positions;
}

// ===== Layout C: Command Constellation =====
// Concentric orbital rings per role tier around central overseer.
// Tilted rings, angular position determined by project cluster.
function layoutConstellation(agents) {
  const { byId, roots } = indexAgents(agents);

  const tierRadius = {
    overseer: 0,
    director: 220,
    supervisor: 420,
    worker: 640,
    'test-enforcer': 640,
    researcher: 640,
    deployer: 640,
  };
  const tierTilt = {
    overseer: 0,
    director: 0.15,
    supervisor: -0.18,
    worker: 0.08,
    'test-enforcer': -0.08,
    researcher: 0.2,
    deployer: -0.2,
  };
  const tierY = {
    overseer: 80,
    director: 60,
    supervisor: 0,
    worker: -60,
    'test-enforcer': -80,
    researcher: 20,
    deployer: -40,
  };

  // Group per role, then within role split by project for cluster positioning
  const byRole = {};
  for (const a of agents) {
    (byRole[a.role] ||= []).push(a);
  }

  const positions = new Map();
  // Overseer at center (slightly above)
  for (const r of roots) {
    positions.set(r.identity, { ...byId.get(r.identity), pos: [0, tierY.overseer, 0] });
  }

  for (const [role, list] of Object.entries(byRole)) {
    if (role === 'overseer') continue;
    const radius = tierRadius[role] || 500;
    const tilt = tierTilt[role] || 0;
    const y0 = tierY[role] || 0;
    // Sort by project so same-project neighbors cluster on the ring
    list.sort((a, b) => (a.project||'').localeCompare(b.project||'') || a.identity.localeCompare(b.identity));
    list.forEach((a, i) => {
      const ang = (i / list.length) * Math.PI * 2;
      const x = Math.cos(ang) * radius;
      const z = Math.sin(ang) * radius;
      // Apply ring tilt around X axis
      const y = y0 + Math.sin(ang) * radius * tilt;
      const zT = z * Math.cos(tilt) - 0 * Math.sin(tilt);
      positions.set(a.identity, { ...byId.get(a.identity), pos: [x, y, zT] });
    });
  }
  return positions;
}

// Deterministic jitter per identity (so re-renders are stable)
function seededJitter(s) {
  let h = 2166136261;
  for (let i = 0; i < s.length; i++) {
    h ^= s.charCodeAt(i);
    h = Math.imul(h, 16777619);
  }
  const r1 = ((h >>> 0) % 1000) / 1000 - 0.5;
  const r2 = (((h * 7) >>> 0) % 1000) / 1000 - 0.5;
  const r3 = (((h * 13) >>> 0) % 1000) / 1000 - 0.5;
  return [r1, r2, r3];
}

window.layoutNeural = layoutNeural;
window.layoutSwarm = layoutSwarm;
window.layoutConstellation = layoutConstellation;
