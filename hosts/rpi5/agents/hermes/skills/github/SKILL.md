---
name: github
description: "Read and act on GitHub through Code Mode: PRs and their checks, CI logs, issues, releases, notifications. Use for CI status, failed run logs, PR or issue lookups, and replying to review comments."
---

# GitHub

Code Mode (`search` for `github`), then `codemode.github_*`. Calls act as the bot nSimonFR-ai.

- PRs: `list_pull_requests`, `search_pull_requests`, `pull_request_read` with `method`
  `get`, `get_diff`, `get_files`, `get_status`, `get_check_runs`, `get_reviews`,
  `get_review_comments`, `get_comments`. `create_pull_request`, `update_pull_request`,
  `update_pull_request_branch`, `add_reply_to_pull_request_comment`, `resolve_review_thread`.
- CI: `actions_list` (runs, jobs), `actions_get`, `get_job_logs` with `failed_only` and
  `tail_lines`, `actions_run_trigger` to re-run.
- Issues: `issue_read`, `list_issues`, `search_issues`, `issue_write`, `add_issue_comment`.
- Releases and files: `list_releases`, `get_latest_release`, `get_release_by_tag`, `get_file_contents`, `list_commits`.
- Notifications: `list_notifications`, `get_notification_details`, `dismiss_notification`.

No merge and no approval from here: Nico does both. There is no generic API call: if a tool
is missing, say so, do not shell out to `gh`.
