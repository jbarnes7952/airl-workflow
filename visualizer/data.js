// Mock ATC agent data — matches the /api/data schema exactly.
// Used as a fallback when the live endpoint is unreachable (development mode).
// The real fetcher tries /api/data (relative, proxied to ATC server).

const PROJECTS = ['airl-workflow', 'atc-dashboard', 'atc-overseer', 'gitea-sync', 'deploy-runner'];
const HOSTS = ['the-cube', 'node-alpha', 'node-beta', 'node-gamma'];

function makeAgent(identity, role, parent, project, status, issueRef, chunkId, depth) {
  const age = Math.floor(Math.random() * 300);
  const hb = new Date(Date.now() - age * 1000);
  const pad = (n) => String(n).padStart(2, '0');
  return {
    identity,
    role,
    status,
    project,
    issue_ref: issueRef,
    chunk_id: chunkId,
    parent_identity: parent,
    heartbeat_at: `${hb.getFullYear()}-${pad(hb.getMonth()+1)}-${pad(hb.getDate())} ${pad(hb.getHours())}:${pad(hb.getMinutes())}:${pad(hb.getSeconds())}`,
    heartbeat_age_s: age,
    tokens_in_total: Math.floor(Math.random() * 120_000),
    tokens_out_total: Math.floor(Math.random() * 60_000),
    turns_total: Math.floor(Math.random() * 240),
    capabilities: { host: HOSTS[Math.floor(Math.random()*HOSTS.length)], user: 'jbarnes' },
    depth
  };
}

// Build a realistic ~50-agent tree: 1 overseer, 2 directors, 6 supervisors, ~41 workers/TEs/researchers/deployers
function buildMockAgents() {
  const agents = [];
  const overseer = makeAgent('overseer:jbarnes:01', 'overseer', null, 'atc', 'active', null, null, 0);
  agents.push(overseer);

  const directors = [
    makeAgent('director:workflow:jbarnes:01', 'director', overseer.identity, 'airl-workflow', 'active', null, null, 1),
    makeAgent('director:infra:jbarnes:01', 'director', overseer.identity, 'atc-dashboard', 'active', null, null, 1),
  ];
  agents.push(...directors);

  const supervisors = [];
  const supConfigs = [
    ['supervisor:airl-workflow:jbarnes:01', 'airl-workflow', directors[0], 'active'],
    ['supervisor:airl-research:jbarnes:01', 'airl-workflow', directors[0], 'active'],
    ['supervisor:gitea-sync:jbarnes:01', 'gitea-sync', directors[0], 'idle'],
    ['supervisor:atc-dashboard:jbarnes:01', 'atc-dashboard', directors[1], 'active'],
    ['supervisor:atc-overseer:jbarnes:01', 'atc-overseer', directors[1], 'active'],
    ['supervisor:deploy-runner:jbarnes:01', 'deploy-runner', directors[1], 'silent'],
  ];
  for (const [id, proj, parent, status] of supConfigs) {
    const s = makeAgent(id, 'supervisor', parent.identity, proj, status, null, null, 2);
    supervisors.push(s);
    agents.push(s);
  }

  // Workers, test-enforcers, researchers, deployers under each supervisor
  const leafRoles = [
    { role: 'worker', count: 2, statuses: ['active','active','idle'] },
    { role: 'test-enforcer', count: 1, statuses: ['active','idle'] },
    { role: 'researcher', count: 1, statuses: ['active','idle','silent'] },
    { role: 'deployer', count: 1, statuses: ['idle','blocked'] },
  ];
  let issueCounter = 1;
  for (const sup of supervisors) {
    for (const lr of leafRoles) {
      for (let i = 0; i < lr.count; i++) {
        const id = `${lr.role}:${sup.project}:jbarnes:${String(issueCounter).padStart(2,'0')}`;
        const status = sup.status === 'silent' ? 'silent_parent' : lr.statuses[Math.floor(Math.random()*lr.statuses.length)];
        const issueRef = `${sup.project}-${issueCounter}`;
        agents.push(makeAgent(id, lr.role, sup.identity, sup.project, status, issueRef, String(i), 3));
        issueCounter++;
      }
    }
  }

  return agents;
}

const MOCK_DATA = {
  stats: {
    total_issues: 28,
    assigned: 2,
    queued: 3,
    completed: 23,
  },
  agents: buildMockAgents(),
  issues: [],
  worktrees: [],
  deploy_requests: [
    { id: 1, targets: ['atc'], status: 'pending', reason: 'hotfix: queue drift' },
    { id: 2, targets: ['atc-dashboard'], status: 'pending', reason: 'dashboard v2' },
    { id: 3, targets: ['atc-overseer'], status: 'pending', reason: 'heartbeat tuning' },
  ],
};

const ATC_API = '/api/data';

async function fetchATCData() {
  try {
    const ctrl = new AbortController();
    const t = setTimeout(() => ctrl.abort(), 1500);
    const r = await fetch(ATC_API, { signal: ctrl.signal });
    clearTimeout(t);
    if (!r.ok) throw new Error('bad status');
    const j = await r.json();
    return { data: j, live: true };
  } catch (e) {
    return { data: MOCK_DATA, live: false };
  }
}

window.MOCK_DATA = MOCK_DATA;
window.fetchATCData = fetchATCData;
