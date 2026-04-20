// viewport-driver.js
// Global registry + single rAF loop. Side-steps any React/useEffect lifecycle weirdness —
// once a viewport is registered, it will be rendered every frame until unregistered.

(() => {
  const viewports = new Map(); // id -> { cvs, getState, hitsOut, cam, lastT }
  let nextId = 1;
  let running = false;

  function registerViewport(cvs, cam, getState, hitsOut) {
    const id = nextId++;
    viewports.set(id, { cvs, cam, getState, hitsOut, lastT: performance.now() });
    if (!running) {
      running = true;
      schedule();
    }
    return id;
  }

  function unregisterViewport(id) {
    viewports.delete(id);
  }

  // Fall back to setTimeout when the iframe is hidden (rAF is throttled to 0 then).
  function schedule() {
    if (document.hidden) setTimeout(() => tick(performance.now()), 40);
    else requestAnimationFrame(tick);
  }

  function tick(t) {
    for (const vp of viewports.values()) {
      try {
        const { cvs, cam, getState, hitsOut } = vp;
        if (!cvs || !cvs.isConnected) continue;
        const s = getState();
        const dt = t - vp.lastT;
        vp.lastT = t;
        cam.update(dt);
        const ctx = cvs.getContext('2d');
        const rect = cvs.getBoundingClientRect();
        const w = rect.width, h = rect.height;
        const thm = s.theme || window.THEMES.cyber;
        const pos = s.positions;
        const edg = s.edges || [];
        if (!pos || pos.size === 0 || w < 1 || h < 1) {
          ctx.fillStyle = thm.bg || '#050812';
          ctx.fillRect(0, 0, w, h);
          continue;
        }
        const hits = window.renderScene(ctx, w, h, cam, thm, pos, edg, {
          style: s.style, showLabels: s.showLabels, hoveredId: s.hovered, selectedId: s.selectedId, time: t,
        });
        hitsOut.current = hits;
      } catch (e) { console.error('[viewport-driver] render', e); }
    }
    schedule();
  }

  window.registerViewport = registerViewport;
  window.unregisterViewport = unregisterViewport;
})();
