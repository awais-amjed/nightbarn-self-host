-- ============================================================
-- Rift self-hosted server — 094: the owner may colour their role
-- ============================================================
-- Every role below Admin's, and Admin itself, had a colour somebody could
-- change. The owner role had none at all: `roles_update` lets a member edit
-- only what sits below their own rank, and nothing outranks the owner.
--
--   * `set_owner_role_color(p_color)` sets the colour of the caller's
--     server's owner role, or clears it with NULL, for the member who holds
--     that role (`not_owner` otherwise). The colour and nothing else: its
--     name, rank and bits stay what `protect_owner_role` says, which a
--     looser `roles_update` would have left to a trigger to defend.
--   * `roles.color`'s own check refuses what is not `#RRGGBB`, and
--     `roles_ring_drawing` rings `members`, as for any other role.
--
-- An app asks this for the owner role alone; a server from before it answers
-- `PGRST202`, and the app says the server needs an update.

CREATE OR REPLACE FUNCTION public.set_owner_role_color(p_color TEXT DEFAULT NULL)
  RETURNS VOID
  LANGUAGE plpgsql VOLATILE SECURITY DEFINER SET search_path = public AS $$
BEGIN
  UPDATE roles r
     SET color = p_color
   WHERE r.server_id = app.server_id()
     AND r.is_owner
     AND EXISTS (SELECT 1 FROM member_roles mr
                  WHERE mr.role_id = r.id AND mr.user_id = auth.uid());
  IF NOT FOUND THEN
    RAISE EXCEPTION 'not_owner';
  END IF;
END $$;

COMMENT ON FUNCTION public.set_owner_role_color(TEXT) IS
  'Colour the owner role, or clear it with NULL. Its holder alone (not_owner).';

-- ── Grants ──────────────────────────────────────────────────
REVOKE ALL ON FUNCTION public.set_owner_role_color(TEXT) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.set_owner_role_color(TEXT) TO authenticated;
