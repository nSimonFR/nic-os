# Tools ChatGPT may only run after Nico approves the call (CODEMODE_ASK_TOOLS), on top of
# aperture-send-tools.nix. Unlike those, the other agents call them freely.
# In: what other people see, what cannot be undone, and generic "run anything" tools.
# Out: anything with a trash or a history, and everyday edits.
# Listed by name because the servers' own labels are unreliable (Forgejo marks reads destructive).
[
  # Posts as him on GitHub, or runs a workflow.
  "github_actions_run_trigger"
  "github_add_issue_comment"
  "github_add_reply_to_pull_request_comment"
  "github_create_pull_request"
  "github_issue_write"
  "github_update_pull_request"
  # Same through T3 Code, which labels these harmless (CODEMODE_ASK misses them).
  "t3_comment_on_issue"
  "t3_create_issue"
  "t3_pull_request_create"
  "t3_pull_request_respond"
  "t3_pull_request_review"
  "t3_pull_request_update"
  "t3_set_issue_state"
  "t3_t3_feedback"
  # Any Home Assistant action, and speaking out loud at home. Lights, heating and lists have
  # their own tools, which stay free.
  "homeassistant_assist_satellite__broadcast"
  "homeassistant_homeassistant__call_action"
  "homeassistant_config__delete_area"
  "homeassistant_config__delete_floor"
  "homeassistant_config__delete_label"
  "homeassistant_config__remove_entity"
  # Any Reactive Resume operation, permanent deletion included.
  "rxresume_api_execute"
  "rxresume_delete_application_timeline_entry"
  "rxresume_remove_application_document"
  # No undo.
  "airtrail_airtrail_delete_flight"
  "airtrail_airtrail_delete_flight_track"
  "dawarich_merge_visits"
  "memos_attachment_delete_attachment"
  "memos_memo_delete_memo"
  "notes_delete"
  "ryot_delete_workout"
  "sure_apply_rule"
  "sure_delete_category"
  "sure_delete_transaction"
  "sure_unsplit_transaction"
]
