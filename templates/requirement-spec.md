# Requirement Spec: {spec_id}

<!-- §8.4 — Produced by a Worker when a change is needed in another repo -->

| Field | Value |
|-------|-------|
| spec_id | {REQ-YYYY-NNN} |
| requesting_agent | {worker identity} |
| source_repo | {repo where the need was identified} |
| target_repo | {repo where the change must be made} |
| priority | {Blocking / High / Normal} |
| submitted_at | {ISO 8601 timestamp} |

## Reason

{Why the change is needed; what breaks or degrades without it}

## Proposed Change

{Description with sufficient precision for a Worker to act on}

## Testing Performed

{Tests already run that motivated this request}
