# Fix Request: {request_id}

<!-- §8.3 — Issued by the Approver to the Worker for trivial issues -->

| Field | Value |
|-------|-------|
| request_id | {FIX-YYYY-NNN} |
| submission_type | {code_change / req_spec} |
| worker_id | {target worker identity} |
| issue_ref | {original issue ID or Requirement Spec ID} |
| worktree | {worktree or spec to be updated} |
| resubmit_to | {approver agent identifier} |
| issued_at | {ISO 8601 timestamp} |

## Items to Address

1. {Specific item to fix}
2. {Specific item to fix}

## Instructions

Address each item in the same worktree and resubmit. The Critic will re-review the updated submission.
