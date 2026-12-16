-- A maximum opts into variable blocks. NULL keeps all earlier routes intact.
ALTER TABLE public.campaigns ADD COLUMN IF NOT EXISTS sim_batch_max integer;
ALTER TABLE public.campaigns DROP CONSTRAINT IF EXISTS campaigns_sim_range_valid;
ALTER TABLE public.campaigns ADD CONSTRAINT campaigns_sim_range_valid CHECK (
  sim_batch_max IS NULL OR (sim_batch_size IS NOT NULL
    AND sim_batch_max > sim_batch_size AND sim_batch_max <= 1000000)
);

-- Public rotation ids cannot contain ':'. Keep all existing fixed counters
-- unchanged and give each random range a separate namespace.
CREATE OR REPLACE FUNCTION public.sim_counter_key(stream text, upper_bound integer)
RETURNS text LANGUAGE sql IMMUTABLE PARALLEL SAFE AS $key$
  SELECT CASE WHEN upper_bound IS NULL THEN stream ELSE upper_bound::text || ':' || stream END;
$key$;

-- Stable pseudo-random block lengths allow a retry or restart to use the
-- original boundary. Each pair of turns for one SIM sums to lo + hi.
CREATE OR REPLACE FUNCTION public.sim_block(seed text, sent bigint, lo integer, hi integer)
RETURNS TABLE (flip integer, remaining integer)
LANGUAGE plpgsql IMMUTABLE STRICT PARALLEL SAFE AS $block$
DECLARE
  cycle_size integer := 2 * (lo + hi);
  pos integer := (sent % cycle_size)::integer;
  digest text := md5(seed || ':' || (sent / cycle_size)::text);
  a integer := lo + (('x' || substr(digest,1,8))::bit(32)::bigint % (hi - lo + 1))::integer;
  b integer := lo + (('x' || substr(digest,9,8))::bit(32)::bigint % (hi - lo + 1))::integer;
BEGIN
  IF pos < a THEN RETURN QUERY SELECT 0, a - pos;
  ELSIF pos < a + b THEN RETURN QUERY SELECT 1, a + b - pos;
  ELSIF pos < lo + hi + b THEN RETURN QUERY SELECT 0, lo + hi + b - pos;
  ELSE RETURN QUERY SELECT 1, cycle_size - pos;
  END IF;
END;
$block$;
REVOKE ALL ON FUNCTION public.sim_block(text,bigint,integer,integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.sim_block(text,bigint,integer,integer) TO service_role;

CREATE OR REPLACE FUNCTION public.count_api_sim_sends()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path = public AS $count$
BEGIN
  INSERT INTO public.api_sim_counters AS counters
    (org_id,device_id,api_key_id,rotation_id,first_slot,batch_size,sent)
  VALUES (NEW.org_id,NEW.device_id,NEW.api_key_id,public.sim_counter_key(NEW.sim_rotation_id, NEW.sim_batch_max),
          NEW.sim_slot_index,NEW.sim_batch_size,NEW.sent_count - OLD.sent_count)
  ON CONFLICT (org_id,device_id,api_key_id,rotation_id,first_slot,batch_size)
    DO UPDATE SET sent = counters.sent + excluded.sent;
  RETURN NEW;
END;
$count$;
REVOKE ALL ON FUNCTION public.count_api_sim_sends() FROM PUBLIC, anon, authenticated;

CREATE OR REPLACE FUNCTION public.claim_messages_atomic(
  p_org_id UUID, p_device_id UUID, p_sim_subscription_id TEXT,
  p_limit INT, p_optout_phones TEXT[]
)
RETURNS TABLE (id UUID, to_phone_e164 TEXT, body_final TEXT,
  campaign_id UUID, sim_subscription_id TEXT)
LANGUAGE plpgsql SECURITY INVOKER SET search_path = public AS $func$
DECLARE
  rec RECORD;
  v_sim_token TEXT;
  v_affected_campaigns UUID[];
  v_api_priority BOOLEAN;
  v_reserved JSONB := '{}'::jsonb;
  v_offset INT;
  v_flip INT;
  v_remaining INT;
  v_key TEXT;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.devices d WHERE d.id = p_device_id AND d.org_id = p_org_id) THEN
    RAISE EXCEPTION 'Appareil inaccessible' USING ERRCODE = '42501';
  END IF;
  -- Serialize simultaneous claims from this handset. The existing recovery
  -- step releases unstarted messages before the handset requests another lot.
  PERFORM pg_advisory_xact_lock(hashtextextended(p_device_id::text, 0));
  WITH skipped AS (
    UPDATE public.messages m SET status = 'skipped_optout', last_error = 'Numéro en liste noire (optout)'
    WHERE m.org_id = p_org_id AND m.status = 'queued'
      AND ((p_optout_phones IS NOT NULL AND m.to_phone_e164 = ANY(p_optout_phones))
        OR EXISTS (SELECT 1 FROM public.optouts o WHERE o.org_id = p_org_id AND o.phone_e164 = m.to_phone_e164))
    RETURNING m.campaign_id AS cid
  )
  SELECT coalesce(array_agg(DISTINCT cid) FILTER (WHERE cid IS NOT NULL), ARRAY[]::UUID[])
    INTO v_affected_campaigns FROM skipped;

  v_api_priority := public.has_priority_api_messages(p_org_id, p_device_id);
  FOR rec IN
    SELECT m.id AS mid, c.sim_slot_index AS slot_idx, c.id AS cid,
           c.sim_batch_size AS batch_size, c.sim_batch_max, c.sim_rotation_id, c.api_key_id,
           CASE WHEN c.sim_rotation_id IS NULL THEN coalesce(c.sent_count, 0)
                ELSE coalesce(counter.sent, 0) END AS sent
    FROM public.messages m
    JOIN public.campaigns c ON c.id = m.campaign_id AND c.org_id = m.org_id
    LEFT JOIN public.api_sim_counters counter ON counter.org_id = c.org_id
      AND counter.device_id = c.device_id AND counter.api_key_id = c.api_key_id
      AND counter.rotation_id = public.sim_counter_key(c.sim_rotation_id, c.sim_batch_max) AND counter.first_slot = c.sim_slot_index
      AND counter.batch_size = c.sim_batch_size
    WHERE m.org_id = p_org_id AND m.status = 'queued' AND c.status = 'running'
      AND (c.device_id IS NULL OR c.device_id = p_device_id)
      -- A deleted device must never redirect a dual-SIM campaign to another phone.
      AND (c.sim_batch_size IS NULL OR (c.device_id = p_device_id AND NOT EXISTS (
        SELECT 1 FROM public.messages busy
        WHERE busy.campaign_id = c.id AND busy.status = 'sending'
      )))
      AND (c.sim_rotation_id IS NULL OR (c.api_key_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM public.messages pending
        JOIN public.campaigns other ON other.id = pending.campaign_id
        WHERE pending.device_id = p_device_id AND pending.status = 'sending'
          AND other.api_key_id = c.api_key_id AND other.sim_rotation_id = c.sim_rotation_id
          AND other.sim_slot_index = c.sim_slot_index AND other.sim_batch_size = c.sim_batch_size
          AND other.sim_batch_max IS NOT DISTINCT FROM c.sim_batch_max
      )))
      AND (NOT v_api_priority OR c.api_key_id IS NOT NULL)
    ORDER BY (c.api_key_id IS NOT NULL) DESC, c.priority DESC, m.created_at ASC, m.id ASC
    LIMIT greatest(0, least(coalesce(p_limit, 20), 100))
    FOR UPDATE OF m SKIP LOCKED
  LOOP
    IF rec.batch_size IS NOT NULL THEN
      -- Never reserve past a switch. Failed attempts, STOP, an API interruption
      -- or a pause may leave this block incomplete. The next claim recomputes
      -- its remainder from confirmed sends, even across Android restarts.
      v_key := CASE WHEN rec.sim_rotation_id IS NULL THEN rec.cid::text ELSE
        concat_ws(':', rec.api_key_id, rec.sim_rotation_id, rec.slot_idx, rec.batch_size, rec.sim_batch_max) END;
      v_offset := coalesce((v_reserved ->> v_key)::int, 0);
      IF rec.sim_batch_max IS NULL THEN
        v_flip := (rec.sent / rec.batch_size) % 2;
        v_remaining := rec.batch_size - (rec.sent % rec.batch_size);
      ELSE
        SELECT b.flip, b.remaining INTO STRICT v_flip, v_remaining
          FROM public.sim_block(p_device_id::text || ':' || v_key, rec.sent,
                                rec.batch_size, rec.sim_batch_max) b;
      END IF;
      EXIT WHEN v_offset >= v_remaining;
      v_reserved := v_reserved || jsonb_build_object(v_key, v_offset + 1);
      v_sim_token := 'slot:' || ((rec.slot_idx + v_flip) % 2)::text;
    ELSE
      v_sim_token := CASE WHEN rec.slot_idx IS NOT NULL THEN 'slot:' || rec.slot_idx::text ELSE p_sim_subscription_id END;
    END IF;
    UPDATE public.messages SET status = 'sending', device_id = p_device_id, sim_subscription_id = v_sim_token
      WHERE messages.id = rec.mid;
    RETURN QUERY SELECT m2.id, m2.to_phone_e164, m2.body_final, m2.campaign_id, m2.sim_subscription_id
      FROM public.messages m2 WHERE m2.id = rec.mid;
  END LOOP;
  PERFORM public.finalize_campaign_if_complete(c_id) FROM unnest(v_affected_campaigns) AS c_id;
  RETURN;
END;
$func$;
REVOKE ALL ON FUNCTION public.claim_messages_atomic(UUID, UUID, TEXT, INT, TEXT[]) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.claim_messages_atomic(UUID, UUID, TEXT, INT, TEXT[]) TO service_role;
