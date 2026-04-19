# Grafana/Loki Observability Stack — Operator Setup

## First-time NAS setup

Run these commands on the NAS before starting the stack:

```bash
# Loki data directory (must be owned by UID 10000)
sudo mkdir -p /volume1/docker/loki/data /volume1/docker/loki/config
sudo chown -R 10000:10000 /volume1/docker/loki

# Grafana data and provisioning
sudo mkdir -p /volume1/docker/grafana/data \
             /volume1/docker/grafana/provisioning/datasources \
             /volume1/docker/grafana/provisioning/dashboards
sudo chown -R 10000:10000 /volume1/docker/grafana

# Copy config files from repo
sudo cp deploy/config/loki.yaml /volume1/docker/loki/config/
sudo cp deploy/config/promtail.yaml /volume1/docker/loki/config/
sudo mkdir -p /volume1/docker/grafana/provisioning/datasources
sudo cp deploy/config/grafana-datasources.yaml \
        /volume1/docker/grafana/provisioning/datasources/loki.yaml

# Agent log directory (written by spawn-common.sh)
sudo mkdir -p /volume1/docker/atc/logs/agents
sudo chown -R 10000:10000 /volume1/docker/atc/logs
```

## Starting the stack

```bash
docker-compose -f deploy/docker-compose.yml up -d loki promtail grafana
```

## Access

| Service | URL |
|---------|-----|
| Grafana | http://192.168.0.135:3001 |
| Loki API | http://192.168.0.135:3100 |
| Promtail | http://192.168.0.135:9080 |

## Useful LogQL queries

```logql
# All ATC server logs
{container="atc"}

# Supervisor/Worker session output
{job="agent_sessions"}

# Filter by agent identity
{job="agent_sessions", identity="supervisor:airl-workflow:jbarnes:01"}

# ATC audit events (from loki_exporter)
{job="atc_events"}
```
