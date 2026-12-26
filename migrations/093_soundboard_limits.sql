-- ============================================================
-- Rift self-hosted server — 093: a soundboard's size is its admin's to set
-- ============================================================
-- A server held 48 clips, a number fixed in `app.soundboard_max()`, because
-- soundboard files were counted nowhere: 48 clips of 5 MB was meant to be all
-- a board could cost its host (rift#16).
--
-- It was not even that. `soundboard_sounds_cap` runs before
-- `soundboard_sounds_stamp`, triggers going by name, so a clip added by an app
-- had no server yet when the ones like it were counted, and the count was
-- always none: an admin's own session put 60 clips on a board (Dec 27 2026).
-- And the bucket takes files from anyone who may manage the soundboard, clip
-- or no clip, so nothing bounded those until the daily sweep.
--
--   * `servers.max_soundboard_sounds` and `servers.max_soundboard_bytes`, 0
--     for no limit like the others. No limit on clips to begin with, and
--     240 MB: what 48 full clips came to, so no host is asked for more disk
--     than before.
--   * The files are weighed as attachments are: a running total in
--     `app.bucket_usage`, one row per server under `soundboard/<server id>`,
--     checked under its lock before each upload.
--   * `soundboard_page` reads a board a page at a time, newest first, and
--     searches it, so a board of thousands costs an app no more to open than
--     one of fifty. `server_start` can leave the clips out and say only how
--     many there are; an app that does not ask for that is answered as before.

-- ── The two limits ──────────────────────────────────────────

ALTER TABLE servers
  ADD COLUMN IF NOT EXISTS max_soundboard_sounds INTEGER NOT NULL DEFAULT 0
    CHECK (max_soundboard_sounds >= 0),
  ADD COLUMN IF NOT EXISTS max_soundboard_bytes BIGINT NOT NULL DEFAULT 251658240
    CHECK (max_soundboard_bytes >= 0);

COMMENT ON COLUMN servers.max_soundboard_sounds IS
  'Most clips the soundboard holds. 0 is no limit. Lowering it removes none; '
  'new ones are refused until there are fewer.';
COMMENT ON COLUMN servers.max_soundboard_bytes IS
  'Most bytes the soundboard''s files may take, apart from '
  'max_storage_bytes. 0 is no limit. Starts at 240 MB.';

-- ── How many clips ──────────────────────────────────────────

CREATE OR REPLACE FUNCTION enforce_soundboard_max()
  RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER
  SET search_path = public AS $$
DECLARE
  v_max INTEGER;
BEGIN
  SELECT s.max_soundboard_sounds INTO v_max
    FROM servers s WHERE s.id = NEW.server_id;
  IF COALESCE(v_max, 0) = 0 THEN
    RETURN NEW;
  END IF;

  -- Locked and read again, or two clips added together both count the same
  -- board and both fit. Members joining lock this row for the same reason.
  SELECT s.max_soundboard_sounds INTO v_max
    FROM servers s WHERE s.id = NEW.server_id FOR NO KEY UPDATE;
  IF v_max > 0
     AND (SELECT count(*) FROM soundboard_sounds s
           WHERE s.server_id = NEW.server_id) >= v_max THEN
    RAISE EXCEPTION 'soundboard_full';
  END IF;
  RETURN NEW;
END; $$;

-- Triggers on one event run in the order of their names, and this one needs
-- the server `soundboard_sounds_stamp` fills in.
DROP TRIGGER IF EXISTS soundboard_sounds_cap ON soundboard_sounds;
DROP TRIGGER IF EXISTS soundboard_sounds_within_max ON soundboard_sounds;
CREATE TRIGGER soundboard_sounds_within_max BEFORE INSERT ON soundboard_sounds
  FOR EACH ROW EXECUTE FUNCTION enforce_soundboard_max();

DROP FUNCTION IF EXISTS app.soundboard_max();

-- ── What the files weigh ────────────────────────────────────

CREATE OR REPLACE FUNCTION app.usage_key(p_bucket TEXT, p_name TEXT) RETURNS TEXT
  LANGUAGE sql IMMUTABLE SET search_path = public AS $$
  SELECT CASE
    WHEN p_bucket LIKE 'chat-%' THEN p_bucket
    WHEN p_bucket = 'soundboard'
     AND p_name ~ '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}/'
      THEN 'soundboard/' || split_part(p_name, '/', 1)
  END
$$;

COMMENT ON FUNCTION app.usage_key(TEXT, TEXT) IS
  'The `app.bucket_usage` row an object is counted in: its bucket for '
  'attachments, which have one per server, and `soundboard/<server id>` for '
  'clips, which share one. Null for what is not counted.';

COMMENT ON TABLE app.bucket_usage IS
  'Bytes held per chat bucket, and per server''s folder of the soundboard '
  '(`app.usage_key`), kept current by a trigger on storage.objects so a '
  'storage cap costs one indexed read instead of a SUM of the bucket.';

CREATE OR REPLACE FUNCTION app.track_bucket_usage() RETURNS TRIGGER
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_key TEXT;
  v_size BIGINT;
BEGIN
  -- The two sides are handled separately rather than as a delta, because an
  -- UPDATE can move an object between buckets as well as change its size.
  IF TG_OP IN ('UPDATE', 'DELETE') THEN
    v_key := app.usage_key(OLD.bucket_id, OLD.name);
    IF v_key IS NOT NULL THEN
      v_size := COALESCE((OLD.metadata->>'size')::BIGINT, 0);
      UPDATE app.bucket_usage
         SET bytes = GREATEST(bytes - v_size, 0)
       WHERE bucket_id = v_key;
    END IF;
  END IF;

  IF TG_OP IN ('UPDATE', 'INSERT') THEN
    v_key := app.usage_key(NEW.bucket_id, NEW.name);
    IF v_key IS NOT NULL THEN
      v_size := COALESCE((NEW.metadata->>'size')::BIGINT, 0);
      INSERT INTO app.bucket_usage (bucket_id, bytes)
      VALUES (v_key, v_size)
      ON CONFLICT (bucket_id)
        DO UPDATE SET bytes = app.bucket_usage.bytes + v_size;
    END IF;
  END IF;

  RETURN NULL;  -- AFTER trigger
END $$;

-- 006's, with the soundboard weighed beside the attachments. Why the avatars
-- are counted by a range on `name` is told there.
CREATE OR REPLACE FUNCTION app.enforce_storage_cap() RETURNS TRIGGER
  LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_key    TEXT;
  v_server UUID;
  v_cap    BIGINT;
  v_used   BIGINT;
  v_size   BIGINT;
  v_owner  TEXT;
BEGIN
  IF NEW.bucket_id = 'avatars' THEN
    v_owner := NULLIF(split_part(NEW.name, '/', 1), NEW.name);
    IF v_owner IS NOT NULL
       AND (SELECT count(*) FROM storage.objects o
             WHERE o.bucket_id = 'avatars'
               AND o.name COLLATE "C" >= v_owner || '/'
               AND o.name COLLATE "C" <  v_owner || '0')
           >= app.avatars_per_member() THEN
      RAISE EXCEPTION
        'Too many avatars stored for this account — the old ones are cleared up shortly'
        USING ERRCODE = 'disk_full';
    END IF;
    RETURN NEW;
  END IF;

  -- `chat-<server id>`, or a server's own folder of the soundboard. Anything
  -- else is not this limit's business.
  v_key := app.usage_key(NEW.bucket_id, NEW.name);
  IF v_key IS NULL
     OR (NEW.bucket_id <> 'soundboard'
         AND NEW.bucket_id !~ '^chat-[0-9a-f-]{36}$') THEN
    RETURN NEW;
  END IF;
  v_server := right(v_key, 36)::UUID;

  SELECT CASE WHEN NEW.bucket_id = 'soundboard'
              THEN s.max_soundboard_bytes ELSE s.max_storage_bytes END
    INTO v_cap FROM servers s WHERE s.id = v_server;
  IF COALESCE(v_cap, 0) = 0 THEN
    RETURN NEW;
  END IF;

  v_size := COALESCE((NEW.metadata->>'size')::BIGINT, 0);

  -- Locked, not just read: two uploads landing together would otherwise both
  -- measure themselves against the same figure and both fit. The row has to
  -- exist before it can be locked, hence the insert.
  INSERT INTO app.bucket_usage (bucket_id, bytes) VALUES (v_key, 0)
    ON CONFLICT (bucket_id) DO NOTHING;
  SELECT COALESCE(u.bytes, 0) INTO v_used
    FROM app.bucket_usage u WHERE u.bucket_id = v_key FOR UPDATE;

  IF COALESCE(v_used, 0) + v_size > v_cap THEN
    RAISE EXCEPTION
      'This server has no room left for % (% of % bytes used)',
      CASE WHEN NEW.bucket_id = 'soundboard'
           THEN 'soundboard clips' ELSE 'attachments' END,
      v_used, v_cap
      USING ERRCODE = 'disk_full';
  END IF;

  RETURN NEW;
END $$;

-- What is already there. Nothing has counted it before, so a figure from a
-- run of this file that did not finish is replaced rather than added to.
INSERT INTO app.bucket_usage (bucket_id, bytes)
SELECT app.usage_key(o.bucket_id, o.name),
       sum(COALESCE((o.metadata->>'size')::BIGINT, 0))
  FROM storage.objects o
 WHERE o.bucket_id = 'soundboard'
   AND app.usage_key(o.bucket_id, o.name) IS NOT NULL
 GROUP BY 1
ON CONFLICT (bucket_id) DO UPDATE SET bytes = EXCLUDED.bytes;

CREATE OR REPLACE FUNCTION soundboard_storage_used() RETURNS BIGINT
  LANGUAGE sql STABLE SECURITY DEFINER SET search_path = public AS $$
  SELECT COALESCE(
    (SELECT u.bytes FROM app.bucket_usage u
      WHERE u.bucket_id = 'soundboard/' || app.server_id()::TEXT), 0)
$$;

COMMENT ON FUNCTION soundboard_storage_used() IS
  'Bytes the caller''s server''s soundboard files take. 0 for a banned '
  'member, who has no server.';

-- ── A page of the board ─────────────────────────────────────

CREATE OR REPLACE FUNCTION public.soundboard_page(
    p_search TEXT    DEFAULT NULL,
    p_before JSONB   DEFAULT NULL,
    p_limit  INTEGER DEFAULT 50)
  RETURNS JSONB
  LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public AS $$
DECLARE
  v_limit  INTEGER := LEAST(GREATEST(COALESCE(p_limit, 50), 1), 1000);
  v_search TEXT    := NULLIF(lower(btrim(p_search)), '');
  v_rows   JSONB;
  v_last   JSONB;
BEGIN
  -- One row more than asked, to tell a full page from the last one.
  SELECT COALESCE(jsonb_agg(jsonb_build_object(
           'id',          p.id,
           'name',        p.name,
           'emoji',       p.emoji,
           'object_path', p.object_path,
           'duration_ms', p.duration_ms,
           'bytes',       p.bytes,
           'created_by',  p.created_by,
           'created_at',  p.created_at) ORDER BY p.created_at DESC, p.id DESC),
         '[]'::jsonb)
    INTO v_rows
    FROM (SELECT * FROM soundboard_sounds s
           WHERE (v_search IS NULL OR strpos(lower(s.name), v_search) > 0)
             AND (p_before IS NULL
                  OR (s.created_at, s.id) < ((p_before->>'at')::TIMESTAMPTZ,
                                             (p_before->>'id')::UUID))
           ORDER BY s.created_at DESC, s.id DESC
           LIMIT v_limit + 1) p;

  IF jsonb_array_length(v_rows) > v_limit THEN
    v_rows := v_rows - v_limit;
    v_last := v_rows->(v_limit - 1);
  END IF;

  RETURN jsonb_build_object(
    'sounds', v_rows,
    -- Handed back as it is for the next page. The whole time, since a
    -- browser's clock keeps only milliseconds of it.
    'next',   CASE WHEN v_last IS NOT NULL
                   THEN jsonb_build_object('at', v_last->'created_at',
                                           'id', v_last->'id') END,
    'total',  (SELECT count(*) FROM soundboard_sounds),
    'used',   soundboard_storage_used());
END $$;

COMMENT ON FUNCTION public.soundboard_page(TEXT, JSONB, INTEGER) IS
  'One page of the server''s clips, newest first, of those whose name holds '
  'p_search when it is given. `next` is null on the last page and otherwise '
  'goes back as p_before. `total` and `used` are the whole board''s. Runs as '
  'the caller.';

-- ── An app's first loads ────────────────────────────────────
-- As 064 left it, plus `p_sounds`. Dropped rather than given a second form,
-- which would make a call naming only `p_member_limit` ambiguous.

DROP FUNCTION IF EXISTS public.server_start(INTEGER);
CREATE OR REPLACE FUNCTION public.server_start(
    p_member_limit INTEGER DEFAULT 51,
    p_sounds       BOOLEAN DEFAULT true)
  RETURNS JSONB
  LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public AS $$
BEGIN
  RETURN jsonb_build_object(
    'unread',  unread_counts(),
    'sidebar', member_sidebar(LEAST(GREATEST(p_member_limit, 1), 201)),
    'sound_count', (SELECT count(*) FROM soundboard_sounds),
    'listeners', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'channel_id', l.channel_id,
               'bot_id',     l.bot_id,
               'bot_name',   l.bot_name) ORDER BY l.bot_name), '[]'::jsonb)
        FROM voice_listeners l),
    'summons', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'channel_id', v.channel_id,
               'bot_id',     v.bot_id,
               'bot_name',   v.bot_name) ORDER BY v.bot_name), '[]'::jsonb)
        FROM voice_summons v),
    'sweeps_itself', true)
  || CASE WHEN p_sounds THEN jsonb_build_object(
    'sounds', (
      SELECT COALESCE(jsonb_agg(jsonb_build_object(
               'id',          s.id,
               'name',        s.name,
               'emoji',       s.emoji,
               'object_path', s.object_path,
               'duration_ms', s.duration_ms,
               'bytes',       s.bytes,
               'created_by',  s.created_by,
               'created_at',  s.created_at) ORDER BY s.created_at), '[]'::jsonb)
        FROM soundboard_sounds s))
     ELSE '{}'::jsonb END;
END $$;

COMMENT ON FUNCTION public.server_start(INTEGER, BOOLEAN) IS
  'What an app loads first on a server, in one call: unread counts, the '
  'member sidebar, how many clips the soundboard holds, voice listeners and '
  'summons, and with p_sounds every clip, for apps that do not page the '
  'board. Runs as the caller; each part answers as its own call does.';

-- ── The details ─────────────────────────────────────────────
-- As 089 left it, plus the soundboard's two limits and what it holds.

CREATE OR REPLACE FUNCTION public.get_server_details()
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'public'
AS $$
  WITH me AS (
    SELECT u.* FROM users u WHERE u.id = (SELECT auth.uid())
  ),
  srv AS (
    SELECT s.* FROM servers s LIMIT 1
  ),
  managed AS (
    SELECT cm.channel_id FROM channel_members cm
     WHERE cm.user_id = auth.uid() AND cm.can_manage
  ),
  -- Read once; each channel's overrides are applied to it below.
  mine AS (
    SELECT my_permissions() AS bits
  ),
  ovr AS (
    SELECT * FROM app.my_channel_overrides()
  ),
  chans AS (
    SELECT jsonb_agg(jsonb_build_object(
             'id',             c.id,
             'name',           c.name,
             'channel_type',   c.channel_type,
             'retention_days', c.retention_days,
             'history_cap',    c.history_cap,
             'devices_follow_retention', c.devices_follow_retention,
             'is_private',     c.is_private,
             'is_encrypted',   c.is_encrypted,
             'livekit_node_id', c.livekit_node_id,
             'voice_node_id',   (SELECT vr.node_id FROM voice_rooms vr
                                  WHERE vr.channel_id = c.id),
             'can_manage',     c.is_private
                                 AND EXISTS (SELECT 1 FROM managed m
                                              WHERE m.channel_id = c.id),
             'my_permissions', app.override_bits(
                                 (SELECT bits FROM mine),
                                 o.ev_allow, o.ev_deny, o.rl_allow, o.rl_deny))
             ORDER BY c.channel_type, c."position", c.name) AS rows
      FROM channels c
      LEFT JOIN ovr o ON o.channel_id = c.id
  ),
  nodes AS (
    SELECT jsonb_agg(jsonb_build_object(
             'id',         n.id,
             'label',      n.label,
             'url',        n.url,
             'is_default', n.is_default)
             ORDER BY n.is_default DESC, n.label) AS rows
      FROM livekit_nodes n
  )
  SELECT CASE
    WHEN NOT EXISTS (SELECT 1 FROM me) THEN NULL
    ELSE (jsonb_build_object('user', (
      SELECT jsonb_build_object(
        'id',              me.id,
        'username',        me.username,
        'display_name',    me.display_name,
        'avatar_path',     me.avatar_path,
        'chat_public_key', me.chat_public_key,
        'is_muted',        me.is_muted,
        'is_deafened',     me.is_deafened,
        'is_banned',       me.is_banned,
        'is_kicked',       me.kicked_at IS NOT NULL,
        'has_left',        me.left_at IS NOT NULL,
        'is_bot',          me.is_bot,
        'manifest',        me.manifest,
        'timed_out_until', me.timed_out_until,
        'dm_policy',       me.dm_policy,
        'permissions', jsonb_build_object(
          'is_server_admin',    me.is_server_admin,
          'is_channel_manager', me.is_channel_manager,
          'can_create_tokens',  me.can_create_tokens,
          'is_owner',           me.is_owner,
          'permission_bits',    (SELECT bits FROM mine)))
        FROM me))
      || CASE WHEN (SELECT me.is_banned FROM me)
              THEN jsonb_build_object('channels', '[]'::jsonb)
              ELSE jsonb_build_object(
                'server_id',   (SELECT srv.id          FROM srv),
                'name',        (SELECT srv.name        FROM srv),
                'icon_url',    (SELECT srv.icon_url    FROM srv),
                'livekit_url', (SELECT srv.livekit_url FROM srv),
                'channels',    COALESCE((SELECT rows FROM chans), '[]'::jsonb),
                'max_attachment_bytes',
                  (SELECT srv.max_attachment_bytes   FROM srv),
                'message_retention_days',
                  (SELECT srv.message_retention_days FROM srv),
                'message_history_cap',
                  (SELECT srv.message_history_cap    FROM srv),
                'dm_retention_days',
                  (SELECT srv.dm_retention_days      FROM srv),
                'dm_history_cap',
                  (SELECT srv.dm_history_cap         FROM srv),
                'devices_follow_retention',
                  (SELECT srv.devices_follow_retention FROM srv),
                'max_voice_participants',
                  (SELECT srv.max_voice_participants FROM srv),
                'max_share_mbps',
                  (SELECT srv.max_share_mbps         FROM srv),
                'max_members',
                  (SELECT srv.max_members            FROM srv),
                'max_storage_bytes',
                  (SELECT srv.max_storage_bytes      FROM srv),
                'dm_openings_per_hour',
                  (SELECT srv.dm_openings_per_hour   FROM srv),
                'max_soundboard_sounds',
                  (SELECT srv.max_soundboard_sounds  FROM srv),
                'max_soundboard_bytes',
                  (SELECT srv.max_soundboard_bytes   FROM srv),
                'soundboard_used', soundboard_storage_used(),
                'storage_used', server_storage_used(),
                'max_file_bytes', max_file_bytes(),
                'livekit_nodes', COALESCE((SELECT rows FROM nodes), '[]'::jsonb),
                'console_update', app.console_update())
         END)
  END;
$$;

-- ── Grants ──────────────────────────────────────────────────

REVOKE ALL ON FUNCTION enforce_soundboard_max() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION app.usage_key(TEXT, TEXT) FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION app.track_bucket_usage() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION app.enforce_storage_cap() FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION soundboard_storage_used() FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION soundboard_storage_used() TO authenticated;
REVOKE ALL ON FUNCTION public.soundboard_page(TEXT, JSONB, INTEGER) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.soundboard_page(TEXT, JSONB, INTEGER) TO authenticated;
REVOKE ALL ON FUNCTION public.server_start(INTEGER, BOOLEAN) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.server_start(INTEGER, BOOLEAN) TO authenticated;
REVOKE ALL ON FUNCTION get_server_details() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION get_server_details() TO authenticated;
