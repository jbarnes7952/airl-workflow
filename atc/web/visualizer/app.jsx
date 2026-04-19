// Main React app: three 3D views side-by-side, shared inspector, tweaks.
// Depends on globals from data.js, theme.js, viz-core.js, layouts.js, renderer.js

const { useState, useEffect, useRef, useMemo, useCallback, useLayoutEffect } = React;

// ---- Tweakable defaults (persisted via __edit_mode_set_keys) ----
const TWEAK_DEFAULTS = /*EDITMODE-BEGIN*/{
  "theme": "cyber",
  "showLabels": true,
  "vibePreset": "dense"
}/*EDITMODE-END*/;

// Vibe presets modify rendering params
const VIBE_PRESETS = {
  dense:    { edgeAlpha: 1.0, synaptic: true,  starCount: 60, packetSpeed: 1.0 },
  minimal:  { edgeAlpha: 0.7, synaptic: false, starCount: 20, packetSpeed: 0.6 },
  frenetic: { edgeAlpha: 1.0, synaptic: true,  starCount: 100, packetSpeed: 1.6 },
};

// ---------- One 3D Viewport ----------
function Viewport({ style, title, subtitle, positions, edges, theme, showLabels, selectedId, onSelect }) {
  const camRef = useRef(null);
  if (!camRef.current) {
    const initial = {
      neural:        { yaw: 0.4, pitch: -0.15, dist: 1100 },
      swarm:         { yaw: 0.8, pitch: -0.3,  dist: 1000 },
      constellation: { yaw: 0.6, pitch: -0.45, dist: 1300 },
    }[style] || { yaw: 0.4, pitch: -0.2, dist: 1000 };
    camRef.current = new OrbitCamera(initial);
  }
  const [hovered, setHovered] = useState(null);
  const hitsRef = useRef([]);
  const canvasRef = useRef(null);

  const stateRef = useRef({});
  stateRef.current = { style, theme, positions, edges, showLabels, selectedId, hovered };
  const onSelectRef = useRef(onSelect);
  onSelectRef.current = onSelect;

  useLayoutEffect(() => {
    const cvs = canvasRef.current;
    if (!cvs) return;

    const resize = () => {
      const rect = cvs.getBoundingClientRect();
      const w = Math.max(1, rect.width), h = Math.max(1, rect.height);
      const dpr = Math.min(2, window.devicePixelRatio || 1);
      cvs.width = Math.floor(w * dpr);
      cvs.height = Math.floor(h * dpr);
      cvs.style.width = w + 'px';
      cvs.style.height = h + 'px';
      cvs.getContext('2d').setTransform(dpr, 0, 0, dpr, 0, 0);
    };
    resize();
    requestAnimationFrame(resize);
    const ro = new ResizeObserver(resize);
    ro.observe(cvs);
    if (cvs.parentElement) ro.observe(cvs.parentElement);
    window.addEventListener('resize', resize);

    attachCamControls(cvs, camRef.current);
    const onMove = (e) => {
      const rect = cvs.getBoundingClientRect();
      const mx = e.clientX - rect.left, my = e.clientY - rect.top;
      let best = null, bestD = Infinity;
      for (const h of hitsRef.current) {
        const d = Math.hypot(h.p.x - mx, h.p.y - my);
        if (d < h.r && d < bestD) { best = h.node.identity; bestD = d; }
      }
      setHovered(best);
      cvs.style.cursor = best ? 'pointer' : 'grab';
    };
    const onClick = (e) => {
      const rect = cvs.getBoundingClientRect();
      const mx = e.clientX - rect.left, my = e.clientY - rect.top;
      let best = null, bestD = Infinity;
      for (const h of hitsRef.current) {
        const d = Math.hypot(h.p.x - mx, h.p.y - my);
        if (d < h.r && d < bestD) { best = h.node.identity; bestD = d; }
      }
      if (best) onSelectRef.current(best);
    };
    cvs.addEventListener('pointermove', onMove);
    cvs.addEventListener('click', onClick);

    const id = window.registerViewport(cvs, camRef.current, () => stateRef.current, hitsRef);
    return () => {
      window.unregisterViewport(id);
      ro.disconnect();
      window.removeEventListener('resize', resize);
      cvs.removeEventListener('pointermove', onMove);
      cvs.removeEventListener('click', onClick);
    };
  }, []);

  return (
    <div className="viewport">
      <div className="viewport-header">
        <div>
          <div className="viewport-title">{title}</div>
          <div className="viewport-subtitle">{subtitle}</div>
        </div>
        <div className="viewport-hint">drag · wheel · click</div>
      </div>
      <canvas ref={canvasRef} />
    </div>
  );
}

// ---------- Inspector ----------
function Inspector({ agent, onClose, theme }) {
  if (!agent) return null;
  const role = theme.roles[agent.role] || theme.roles.worker;
  const st = theme.status[agent.status] || theme.status.idle;

  const age = agent.heartbeat_age_s ?? 0;
  const ageStr = age < 60 ? `${age}s ago` : age < 3600 ? `${Math.floor(age/60)}m ago` : `${Math.floor(age/3600)}h ago`;

  return (
    <div className="inspector" style={{ borderColor: theme.panelBorder, background: theme.panel, color: theme.fg }}>
      <div className="inspector-head">
        <div className="inspector-role" style={{ color: role.core }}>
          <span className="inspector-dot" style={{ background: role.core, boxShadow: `0 0 12px ${role.glow}` }}></span>
          {role.label}
        </div>
        <button className="inspector-close" onClick={onClose} style={{ color: theme.fgDim }}>×</button>
      </div>
      <div className="inspector-identity">{agent.identity}</div>
      <div className="inspector-grid">
        <div className="kv"><div className="k">status</div><div className="v" data-status={agent.status}>{agent.status}</div></div>
        <div className="kv"><div className="k">project</div><div className="v">{agent.project || '—'}</div></div>
        <div className="kv"><div className="k">issue</div><div className="v">{agent.issue_ref || '—'}</div></div>
        <div className="kv"><div className="k">chunk</div><div className="v">{agent.chunk_id ?? '—'}</div></div>
        <div className="kv"><div className="k">depth</div><div className="v">{agent.depth}</div></div>
        <div className="kv"><div className="k">parent</div><div className="v mono small">{agent.parent_identity ? shortName(agent.parent_identity) : '(root)'}</div></div>
        <div className="kv"><div className="k">heartbeat</div><div className="v">{ageStr}</div></div>
        <div className="kv"><div className="k">host</div><div className="v">{agent.capabilities?.host || '—'}</div></div>
        <div className="kv"><div className="k">turns</div><div className="v">{agent.turns_total?.toLocaleString() ?? 0}</div></div>
        <div className="kv"><div className="k">tokens in</div><div className="v">{agent.tokens_in_total?.toLocaleString() ?? 0}</div></div>
        <div className="kv"><div className="k">tokens out</div><div className="v">{agent.tokens_out_total?.toLocaleString() ?? 0}</div></div>
        <div className="kv"><div className="k">children</div><div className="v">{agent.children?.length ?? 0}</div></div>
      </div>
      <div className="inspector-section">
        <div className="section-label">I/O Summary</div>
        <div className="io-row">
          <div className="io-bar"><div className="io-fill in" style={{ width: `${Math.min(100, (agent.tokens_in_total||0)/1200)}%` }}></div></div>
          <div className="io-label">in</div>
        </div>
        <div className="io-row">
          <div className="io-bar"><div className="io-fill out" style={{ width: `${Math.min(100, (agent.tokens_out_total||0)/600)}%` }}></div></div>
          <div className="io-label">out</div>
        </div>
      </div>
    </div>
  );
}

// ---------- Legend ----------
function Legend({ theme }) {
  const roleOrder = ['overseer','director','supervisor','worker','test-enforcer','researcher','deployer'];
  return (
    <div className="legend" style={{ borderColor: theme.panelBorder, background: theme.panel, color: theme.fg }}>
      <div className="legend-title">Roles</div>
      <div className="legend-roles">
        {roleOrder.map(r => {
          const role = theme.roles[r];
          return (
            <div className="legend-role" key={r}>
              <span className="legend-dot" style={{ background: role.core, boxShadow: `0 0 8px ${role.glow}` }}></span>
              <span className="legend-label">{role.label}</span>
            </div>
          );
        })}
      </div>
      <div className="legend-title" style={{ marginTop: 10 }}>Status</div>
      <div className="legend-roles">
        <div className="legend-role"><span className="legend-status legend-status-active" /><span className="legend-label">active · pulsing</span></div>
        <div className="legend-role"><span className="legend-status legend-status-idle" /><span className="legend-label">idle</span></div>
        <div className="legend-role"><span className="legend-status legend-status-silent" /><span className="legend-label">silent</span></div>
        <div className="legend-role"><span className="legend-status legend-status-blocked" /><span className="legend-label">blocked</span></div>
      </div>
    </div>
  );
}

// ---------- Tweaks Panel ----------
function TweaksPanel({ tweaks, setTweaks, theme, visible }) {
  if (!visible) return null;
  return (
    <div className="tweaks" style={{ borderColor: theme.panelBorder, background: theme.panel, color: theme.fg }}>
      <div className="tweaks-title">Tweaks</div>
      <div className="tweak-row">
        <label>Color theme</label>
        <div className="seg">
          {Object.entries(THEMES).map(([k, t]) => (
            <button
              key={k}
              className={`seg-btn ${tweaks.theme === k ? 'on' : ''}`}
              onClick={() => setTweaks({ ...tweaks, theme: k })}
            >{t.name}</button>
          ))}
        </div>
      </div>
      <div className="tweak-row">
        <label>Vibe preset</label>
        <div className="seg">
          {Object.keys(VIBE_PRESETS).map(k => (
            <button
              key={k}
              className={`seg-btn ${tweaks.vibePreset === k ? 'on' : ''}`}
              onClick={() => setTweaks({ ...tweaks, vibePreset: k })}
            >{k}</button>
          ))}
        </div>
      </div>
      <div className="tweak-row">
        <label>Labels</label>
        <div className="seg">
          <button className={`seg-btn ${tweaks.showLabels ? 'on' : ''}`} onClick={() => setTweaks({ ...tweaks, showLabels: true })}>show</button>
          <button className={`seg-btn ${!tweaks.showLabels ? 'on' : ''}`} onClick={() => setTweaks({ ...tweaks, showLabels: false })}>hide</button>
        </div>
      </div>
    </div>
  );
}

// ---------- Top Bar ----------
function TopBar({ live, stats, theme, onInspectOverseer }) {
  return (
    <div className="topbar" style={{ borderColor: theme.panelBorder, background: theme.panel, color: theme.fg }}>
      <div className="topbar-left">
        <div className="logo">
          <span className="logo-dot" style={{ background: theme.roles.overseer.core, boxShadow: `0 0 12px ${theme.roles.overseer.glow}` }}></span>
          <span className="logo-text">ATC · AGENT NEURAL NET</span>
        </div>
        <div className={`status-pill ${live ? 'live' : 'mock'}`}>
          <span className="status-dot"></span>
          {live ? 'LIVE · 192.168.0.135:7654' : 'MOCK · LAN endpoint unreachable'}
        </div>
      </div>
      <div className="topbar-right">
        <div className="stat"><div className="stat-n">{stats?.agent_count ?? 0}</div><div className="stat-l">agents</div></div>
        <div className="stat"><div className="stat-n">{stats?.active ?? 0}</div><div className="stat-l">active</div></div>
        <div className="stat"><div className="stat-n">{stats?.idle ?? 0}</div><div className="stat-l">idle</div></div>
        <div className="stat"><div className="stat-n">{stats?.issues ?? 0}</div><div className="stat-l">issues</div></div>
      </div>
    </div>
  );
}

// ---------- Main App ----------
function App() {
  const [raw, setRaw] = useState(null);
  const [live, setLive] = useState(false);
  const [selectedId, setSelectedId] = useState(null);
  const [tweaks, setTweaks] = useState(TWEAK_DEFAULTS);
  const [editMode, setEditMode] = useState(false);

  // Edit-mode protocol
  useEffect(() => {
    const handle = (ev) => {
      const d = ev.data || {};
      if (d.type === '__activate_edit_mode') setEditMode(true);
      else if (d.type === '__deactivate_edit_mode') setEditMode(false);
    };
    window.addEventListener('message', handle);
    // then announce availability
    window.parent.postMessage({ type: '__edit_mode_available' }, '*');
    return () => window.removeEventListener('message', handle);
  }, []);

  // Persist tweaks
  useEffect(() => {
    window.parent.postMessage({ type: '__edit_mode_set_keys', edits: tweaks }, '*');
  }, [tweaks]);

  // Poll data
  useEffect(() => {
    let mounted = true;
    const poll = async () => {
      const { data, live } = await fetchATCData();
      if (!mounted) return;
      setRaw(data);
      setLive(live);
    };
    poll();
    const iv = setInterval(poll, 10000);
    return () => { mounted = false; clearInterval(iv); };
  }, []);

  const theme = THEMES[tweaks.theme] || THEMES.cyber;

  const { posNeural, posSwarm, posConst, edgesHier, edgesSyn } = useMemo(() => {
    if (!raw) return { posNeural: new Map(), posSwarm: new Map(), posConst: new Map(), edgesHier: [], edgesSyn: [] };
    const posNeural = layoutNeural(raw.agents);
    const posSwarm = layoutSwarm(raw.agents);
    const posConst = layoutConstellation(raw.agents);
    return {
      posNeural,
      posSwarm,
      posConst,
      edgesHier: null, // built per-view
      edgesSyn: null,
    };
  }, [raw]);

  const edgesForNeural = useMemo(() => posNeural.size ? buildSynapticEdges(posNeural) : [], [posNeural]);
  const edgesForSwarm  = useMemo(() => posSwarm.size  ? buildEdges(posSwarm)  : [], [posSwarm]);
  const edgesForConst  = useMemo(() => posConst.size  ? buildEdges(posConst)  : [], [posConst]);

  const stats = useMemo(() => {
    if (!raw) return {};
    const agents = raw.agents || [];
    const active = agents.filter(a => a.status === 'active').length;
    const idle = agents.filter(a => a.status === 'idle').length;
    return {
      agent_count: agents.length,
      active, idle,
      issues: raw.stats?.total_issues ?? 0,
    };
  }, [raw]);

  const selectedAgent = useMemo(() => {
    if (!selectedId || !posNeural.size) return null;
    return posNeural.get(selectedId);
  }, [selectedId, posNeural]);

  if (!raw) {
    return <div className="loading" style={{ background: theme.bg, color: theme.fg }}>
      <div className="loading-spinner"></div>
      <div>connecting to ATC · {ATC_API}</div>
    </div>;
  }

  return (
    <div className="app" style={{ background: theme.bg, color: theme.fg }}>
      <TopBar live={live} stats={stats} theme={theme} />
      <div className="grid">
        <Viewport
          style="neural"
          title="Neural Mesh"
          subtitle="Role-stratified layers · synaptic lateral links"
          positions={posNeural}
          edges={edgesForNeural}
          theme={theme}
          showLabels={tweaks.showLabels}
          selectedId={selectedId}
          onSelect={setSelectedId}
        />
        <Viewport
          style="swarm"
          title="Living Swarm"
          subtitle="Force-directed · organic parent–child attraction"
          positions={posSwarm}
          edges={edgesForSwarm}
          theme={theme}
          showLabels={tweaks.showLabels}
          selectedId={selectedId}
          onSelect={setSelectedId}
        />
        <Viewport
          style="constellation"
          title="Command Constellation"
          subtitle="Tilted orbital rings · tiered by role"
          positions={posConst}
          edges={edgesForConst}
          theme={theme}
          showLabels={tweaks.showLabels}
          selectedId={selectedId}
          onSelect={setSelectedId}
        />
      </div>
      <Legend theme={theme} />
      {selectedAgent && <Inspector agent={selectedAgent} onClose={() => setSelectedId(null)} theme={theme} />}
      <TweaksPanel tweaks={tweaks} setTweaks={setTweaks} theme={theme} visible={editMode} />
    </div>
  );
}

const root = ReactDOM.createRoot(document.getElementById('root'));
root.render(<App />);
