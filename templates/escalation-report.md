# Escalation Report: {report_id}

<!-- §8.5 — Issued by the Approver to the Supervisor when a submission cannot be resolved -->

| Field | Value |
|-------|-------|
| report_id | {ESC-YYYY-NNN} |
| submission_type | {code_change / req_spec} |
| worker_id | {worker identity} |
| issue_ref | {original issue ID or Requirement Spec ID} |
| escalation_reason | {critic_block / extensive_rework / cross_repo / rejection} |
| critic_category | {named blocking category, if applicable} |
| recommended_action | {re_scope / cancel / re_assign / user_decision} |
| escalated_at | {ISO 8601 timestamp} |

## Approver Assessment

{Approver's own findings and explanation of why escalation is needed}

## Critic Output

{Full Critic analysis, if applicable}

## Recommended Action

{Detailed recommendation for the Supervisor/User}
