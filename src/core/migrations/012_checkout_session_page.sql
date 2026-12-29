CREATE INDEX session_checkout_page ON session(project_id, updated_at DESC, public_id DESC, id DESC)
  WHERE parent_tool_call IS NULL;
