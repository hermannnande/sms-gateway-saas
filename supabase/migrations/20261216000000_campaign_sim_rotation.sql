-- NULL preserves automatic/single-SIM routing. For rotation sim_slot_index
-- is the first slot, and sent_count is maintained by report_message_status.
ALTER TABLE public.campaigns ADD COLUMN IF NOT EXISTS sim_batch_size integer;
ALTER TABLE public.campaigns DROP CONSTRAINT IF EXISTS campaigns_sim_rotation_valid;
ALTER TABLE public.campaigns ADD CONSTRAINT campaigns_sim_rotation_valid CHECK (
  sim_batch_size IS NULL OR (
    sim_batch_size BETWEEN 1 AND 1000000 AND sim_slot_index IS NOT NULL
    AND sim_slot_index IN (0, 1)
  )
);

-- Optional stream for recurring API calls. Keep the counter when old
-- campaigns are archived or removed. Only the sending service can read it.
ALTER TABLE public.campaigns ADD COLUMN IF NOT EXISTS sim_rotation_id text;
ALTER TABLE public.campaigns DROP CONSTRAINT IF EXISTS campaigns_sim_stream_valid;
ALTER TABLE public.campaigns ADD CONSTRAINT campaigns_sim_stream_valid CHECK (
  sim_rotation_id IS NULL OR (sim_batch_size IS NOT NULL
    AND sim_rotation_id ~ '^[A-Za-z0-9_-]{1,64}$')
);
CREATE TABLE IF NOT EXISTS public.api_sim_counters (
  org_id uuid NOT NULL,
  device_id uuid NOT NULL REFERENCES public.devices(id) ON DELETE CASCADE,
  api_key_id uuid NOT NULL REFERENCES public.api_keys(id) ON DELETE CASCADE,
  rotation_id text NOT NULL,
  first_slot integer NOT NULL,
  batch_size integer NOT NULL,
  sent bigint NOT NULL DEFAULT 0,
  PRIMARY KEY (org_id, device_id, api_key_id, rotation_id, first_slot, batch_size)
);
ALTER TABLE public.api_sim_counters ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON public.api_sim_counters FROM PUBLIC, anon, authenticated;
GRANT SELECT, INSERT, UPDATE ON public.api_sim_counters TO service_role;

-- report_message_status updates sent_count in the transaction confirming the
-- native send. A repeated report, failed send or delivery receipt adds nothing.
CREATE OR REPLACE FUNCTION public.count_api_sim_sends()
RETURNS trigger LANGUAGE plpgsql SECURITY INVOKER SET search_path = public AS $count$
BEGIN
  INSERT INTO public.api_sim_counters AS counters
    (org_id,device_id,api_key_id,rotation_id,first_slot,batch_size,sent)
  VALUES (NEW.org_id,NEW.device_id,NEW.api_key_id,NEW.sim_rotation_id,
          NEW.sim_slot_index,NEW.sim_batch_size,NEW.sent_count - OLD.sent_count)
  ON CONFLICT (org_id,device_id,api_key_id,rotation_id,first_slot,batch_size)
    DO UPDATE SET sent = counters.sent + excluded.sent;
  RETURN NEW;
END;
$count$;
REVOKE ALL ON FUNCTION public.count_api_sim_sends() FROM PUBLIC, anon, authenticated;
DROP TRIGGER IF EXISTS campaign_api_sim_progress ON public.campaigns;
CREATE TRIGGER campaign_api_sim_progress AFTER UPDATE OF sent_count ON public.campaigns
  FOR EACH ROW WHEN (NEW.sim_rotation_id IS NOT NULL AND NEW.device_id IS NOT NULL
    AND NEW.api_key_id IS NOT NULL AND NEW.sent_count > OLD.sent_count)
  EXECUTE FUNCTION public.count_api_sim_sends();

CREATE OR REPLACE FUNCTION public.has_priority_api_messages(p_org_id UUID, p_device_id UUID)
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY INVOKER SET search_path = public AS $$
  SELECT EXISTS (
    SELECT 1 FROM public.messages m
    JOIN public.campaigns c ON c.id = m.campaign_id AND c.org_id = m.org_id
    JOIN public.devices d ON d.id = p_device_id AND d.org_id = m.org_id
    WHERE m.org_id = p_org_id AND c.status = 'running' AND c.api_key_id IS NOT NULL
      AND (c.device_id = p_device_id OR (c.device_id IS NULL AND c.sim_batch_size IS NULL))
      AND (m.status = 'queued' OR (m.status = 'sending' AND m.device_id = p_device_id))
      AND NOT EXISTS (SELECT 1 FROM public.optouts o
        WHERE o.org_id = m.org_id AND o.phone_e164 = m.to_phone_e164)
  );
$$;
REVOKE ALL ON FUNCTION public.has_priority_api_messages(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.has_priority_api_messages(UUID, UUID) TO service_role;

CREATE OR REPLACE FUNCTION public.check_sms_dispatch(p_device_id UUID, p_message_id UUID)
RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY INVOKER SET search_path = public AS $$
DECLARE
  v_message RECORD;
BEGIN
  SELECT m.org_id, m.status, m.to_phone_e164, c.sim_batch_size, c.status AS campaign_status,
         c.api_key_id IS NOT NULL AS is_api, c.device_id AS campaign_device_id
    INTO v_message FROM public.messages m
    JOIN public.campaigns c ON c.id = m.campaign_id AND c.org_id = m.org_id
    JOIN public.devices d ON d.org_id = m.org_id AND d.id = p_device_id
    WHERE m.id = p_message_id AND m.device_id = p_device_id;
  IF NOT FOUND THEN
    RETURN jsonb_build_object('allowed', false, 'reason', 'message_unavailable');
  END IF;
  IF v_message.status <> 'sending' OR v_message.campaign_status <> 'running'
     OR (v_message.sim_batch_size IS NOT NULL AND v_message.campaign_device_id IS NULL)
     OR (v_message.campaign_device_id IS NOT NULL AND v_message.campaign_device_id <> p_device_id) THEN
    RETURN jsonb_build_object('allowed', false, 'reason', 'message_inactive');
  END IF;
  IF EXISTS (SELECT 1 FROM public.optouts o WHERE o.org_id = v_message.org_id
      AND o.phone_e164 = v_message.to_phone_e164) THEN
    RETURN jsonb_build_object('allowed', false, 'reason', 'optout');
  END IF;
  IF NOT v_message.is_api AND public.has_priority_api_messages(v_message.org_id, p_device_id) THEN
    RETURN jsonb_build_object('allowed', false, 'reason', 'api_priority');
  END IF;
  IF v_message.sim_batch_size IS NOT NULL THEN
    RETURN jsonb_build_object('allowed', true, 'reason', 'ready', 'is_api', v_message.is_api, 'requires_dual_sim', true);
  END IF;
  RETURN jsonb_build_object('allowed', true, 'reason', 'ready', 'is_api', v_message.is_api);
END;
$$;
REVOKE ALL ON FUNCTION public.check_sms_dispatch(UUID, UUID) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.check_sms_dispatch(UUID, UUID) TO service_role;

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
           c.sim_batch_size AS batch_size, c.sim_rotation_id, c.api_key_id,
           CASE WHEN c.sim_rotation_id IS NULL THEN coalesce(c.sent_count, 0)
                ELSE coalesce(counter.sent, 0) END AS sent
    FROM public.messages m
    JOIN public.campaigns c ON c.id = m.campaign_id AND c.org_id = m.org_id
    LEFT JOIN public.api_sim_counters counter ON counter.org_id = c.org_id
      AND counter.device_id = c.device_id AND counter.api_key_id = c.api_key_id
      AND counter.rotation_id = c.sim_rotation_id AND counter.first_slot = c.sim_slot_index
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
        concat_ws(':', rec.api_key_id, rec.sim_rotation_id, rec.slot_idx, rec.batch_size) END;
      v_offset := coalesce((v_reserved ->> v_key)::int, 0);
      EXIT WHEN v_offset >= rec.batch_size - (rec.sent % rec.batch_size);
      v_reserved := v_reserved || jsonb_build_object(v_key, v_offset + 1);
      v_sim_token := 'slot:' || ((rec.slot_idx + (rec.sent / rec.batch_size) % 2) % 2)::text;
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
