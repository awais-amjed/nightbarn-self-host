-- ============================================================
-- Rift self-hosted server — 095: a webhook can be renamed
-- ============================================================
-- A webhook's name is what its messages are signed with, and it could be set
-- once: `webhooks` has no UPDATE grant, so a typo cost the webhook, its URL
-- and a trip to every service holding that URL.
--
--   * `rename_webhook(p_webhook, p_name)` changes the name of one of the
--     caller's server's webhooks, for whoever `app.can_manage_webhooks()`
--     lets make and revoke them. The name and nothing else: its URL keeps
--     working, and the row stays nobody's to write directly, so its channel
--     and `secret_hash` cannot be moved.
--   * Messages it already posted keep the name they were posted under
--     (`messages.origin_name`), as a revoked webhook's do.
--
-- A server from before it answers `PGRST202`, and the app says the server
-- needs an update.

CREATE OR REPLACE FUNCTION public.rename_webhook(p_webhook UUID, p_name TEXT)
  RETURNS JSONB
  LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NOT app.can_manage_webhooks() THEN
    RETURN jsonb_build_object('reason', 'forbidden');
  END IF;
  IF p_name IS NULL OR length(trim(p_name)) = 0 THEN
    RETURN jsonb_build_object('reason', 'bad_name');
  END IF;
  -- Cut as `create_webhook` cuts it.
  UPDATE webhooks
     SET name = left(trim(p_name), 80)
   WHERE id = p_webhook AND server_id = app.server_id();
  IF NOT FOUND THEN
    RETURN jsonb_build_object('reason', 'no_such_webhook');
  END IF;
  RETURN jsonb_build_object('reason', 'ok');
END $$;

COMMENT ON FUNCTION public.rename_webhook(UUID, TEXT) IS
  'Rename a webhook of the caller''s server, for whoever may manage webhooks.';

-- ── Grants ──────────────────────────────────────────────────
REVOKE ALL ON FUNCTION public.rename_webhook(UUID, TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.rename_webhook(UUID, TEXT) TO authenticated;
