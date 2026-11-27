-- Talendro ROP: central candidate bank, candidate exclusivity and vendor registry.
-- Safe to apply to an existing database: no existing candidate/submission rows are deleted.
-- Review the deployment notes before applying this migration.

-- Restore the vendor registry (migration 009 may have removed it).
CREATE TABLE IF NOT EXISTS public.vendors (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  vendor_name text NOT NULL,
  contact_person text,
  email text,
  mobile text,
  pan_number text,
  gst_number text,
  location text,
  status text NOT NULL DEFAULT 'active' CHECK (status IN ('active','inactive')),
  notes text,
  created_by uuid NOT NULL REFERENCES public.profiles(id),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
ALTER TABLE public.vendors ADD COLUMN IF NOT EXISTS pan_number text;
ALTER TABLE public.vendors ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS vendors_select ON public.vendors;
CREATE POLICY vendors_select ON public.vendors FOR SELECT USING (public.is_leadership());
DROP POLICY IF EXISTS vendors_insert ON public.vendors;
CREATE POLICY vendors_insert ON public.vendors FOR INSERT WITH CHECK (public.is_leadership());
DROP POLICY IF EXISTS vendors_update ON public.vendors;
CREATE POLICY vendors_update ON public.vendors FOR UPDATE USING (public.is_leadership()) WITH CHECK (public.is_leadership());
DROP POLICY IF EXISTS vendors_delete ON public.vendors;
CREATE POLICY vendors_delete ON public.vendors FOR DELETE USING (public.is_admin());

-- Normalization helpers for duplicate detection. PAN is compared case-insensitively;
-- mobile comparison ignores spaces, punctuation and an optional India country prefix.
CREATE OR REPLACE FUNCTION public.rop_normalize_mobile(value text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN length(regexp_replace(coalesce(value,''),'\D','','g')) > 10
    THEN right(regexp_replace(coalesce(value,''),'\D','','g'),10)
    ELSE regexp_replace(coalesce(value,''),'\D','','g') END;
$$;
CREATE OR REPLACE FUNCTION public.rop_normalize_email(value text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT lower(btrim(coalesce(value,''))); $$;
CREATE OR REPLACE FUNCTION public.rop_normalize_pan(value text)
RETURNS text LANGUAGE sql IMMUTABLE AS $$ SELECT upper(regexp_replace(coalesce(value,''),'\s','','g')); $$;

-- Candidate duplicate guard: mobile, email or PAN must not already belong to another record.
CREATE OR REPLACE FUNCTION public.rop_guard_candidate_duplicates()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  lock_key text;
  lock_keys text[];
BEGIN
  -- Serialize writes sharing a normalized identifier; acquire locks in a
  -- stable order to avoid deadlocks between simultaneous inserts.
  SELECT array_agg(k ORDER BY k) INTO lock_keys
  FROM unnest(ARRAY[
    'candidate-mobile:' || public.rop_normalize_mobile(NEW.mobile_number),
    'candidate-email:' || public.rop_normalize_email(NEW.email_address),
    'candidate-pan:' || public.rop_normalize_pan(NEW.pan_number)
  ]) AS keys(k) WHERE k NOT LIKE '%:';
  FOREACH lock_key IN ARRAY coalesce(lock_keys, ARRAY[]::text[]) LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended(lock_key, 91732));
  END LOOP;

  IF EXISTS (SELECT 1 FROM public.candidates c WHERE c.id <> coalesce(NEW.id,'00000000-0000-0000-0000-000000000000'::uuid)
    AND ((public.rop_normalize_mobile(c.mobile_number) <> '' AND public.rop_normalize_mobile(c.mobile_number)=public.rop_normalize_mobile(NEW.mobile_number))
      OR (public.rop_normalize_email(c.email_address) <> '' AND public.rop_normalize_email(c.email_address)=public.rop_normalize_email(NEW.email_address))
      OR (public.rop_normalize_pan(c.pan_number) <> '' AND public.rop_normalize_pan(c.pan_number)=public.rop_normalize_pan(NEW.pan_number)))) THEN
    RAISE EXCEPTION 'Possible duplicate candidate: mobile, email or PAN already exists.' USING ERRCODE='23505';
  END IF;
  RETURN NEW;
END; $$;
DROP TRIGGER IF EXISTS rop_candidate_duplicate_guard ON public.candidates;
CREATE TRIGGER rop_candidate_duplicate_guard BEFORE INSERT OR UPDATE OF mobile_number,email_address,pan_number
ON public.candidates FOR EACH ROW EXECUTE FUNCTION public.rop_guard_candidate_duplicates();

-- Vendor duplicate guard on mobile, email, PAN and GSTIN.
CREATE OR REPLACE FUNCTION public.rop_guard_vendor_duplicates()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  lock_key text;
  lock_keys text[];
BEGIN
  SELECT array_agg(k ORDER BY k) INTO lock_keys
  FROM unnest(ARRAY[
    'vendor-mobile:' || public.rop_normalize_mobile(NEW.mobile),
    'vendor-email:' || public.rop_normalize_email(NEW.email),
    'vendor-pan:' || public.rop_normalize_pan(NEW.pan_number),
    'vendor-gstin:' || upper(regexp_replace(coalesce(NEW.gst_number,''),'\s','','g'))
  ]) AS keys(k) WHERE k NOT LIKE '%:';
  FOREACH lock_key IN ARRAY coalesce(lock_keys, ARRAY[]::text[]) LOOP
    PERFORM pg_advisory_xact_lock(hashtextextended(lock_key, 91733));
  END LOOP;

  IF EXISTS (SELECT 1 FROM public.vendors v WHERE v.id <> coalesce(NEW.id,'00000000-0000-0000-0000-000000000000'::uuid)
    AND ((public.rop_normalize_mobile(v.mobile) <> '' AND public.rop_normalize_mobile(v.mobile)=public.rop_normalize_mobile(NEW.mobile))
      OR (public.rop_normalize_email(v.email) <> '' AND public.rop_normalize_email(v.email)=public.rop_normalize_email(NEW.email))
      OR (public.rop_normalize_pan(v.pan_number) <> '' AND public.rop_normalize_pan(v.pan_number)=public.rop_normalize_pan(NEW.pan_number))
      OR (upper(regexp_replace(coalesce(v.gst_number,''),'\s','','g')) <> '' AND upper(regexp_replace(coalesce(v.gst_number,''),'\s','','g'))=upper(regexp_replace(coalesce(NEW.gst_number,''),'\s','','g'))))) THEN
    RAISE EXCEPTION 'Possible duplicate vendor: mobile, email, PAN or GSTIN already exists.' USING ERRCODE='23505';
  END IF;
  RETURN NEW;
END; $$;
DROP TRIGGER IF EXISTS rop_vendor_duplicate_guard ON public.vendors;
CREATE TRIGGER rop_vendor_duplicate_guard BEFORE INSERT OR UPDATE OF mobile,email,pan_number,gst_number
ON public.vendors FOR EACH ROW EXECUTE FUNCTION public.rop_guard_vendor_duplicates();

-- A candidate may have only one active client interview/offer process at a time.
-- Sourced/submitted are pre-interview pipeline stages and do not lock the candidate.
-- Rejected releases the candidate; offered/joined remain reserved until explicitly closed.
CREATE OR REPLACE FUNCTION public.rop_guard_candidate_engagement()
RETURNS trigger LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  active_statuses text[] := ARRAY['shortlisted','interview_scheduled','l1_cleared','l2_cleared','final_round','offered','joined'];
BEGIN
  IF NEW.status = ANY(active_statuses) THEN
    -- Serialize competing attempts for the same candidate to prevent race conditions.
    PERFORM pg_advisory_xact_lock(hashtextextended(NEW.candidate_id::text, 91731));
    IF EXISTS (SELECT 1 FROM public.submissions s
      WHERE s.candidate_id = NEW.candidate_id AND s.id <> coalesce(NEW.id,'00000000-0000-0000-0000-000000000000'::uuid)
        AND s.status = ANY(active_statuses)) THEN
      RAISE EXCEPTION 'Candidate is already engaged in another active interview/offer process. Close the existing process before mapping this candidate.' USING ERRCODE='23505';
    END IF;
  END IF;
  RETURN NEW;
END; $$;
DROP TRIGGER IF EXISTS rop_candidate_engagement_guard ON public.submissions;
CREATE TRIGGER rop_candidate_engagement_guard BEFORE INSERT OR UPDATE OF candidate_id,status
ON public.submissions FOR EACH ROW EXECUTE FUNCTION public.rop_guard_candidate_engagement();

CREATE INDEX IF NOT EXISTS idx_submissions_candidate_status ON public.submissions(candidate_id,status);
CREATE INDEX IF NOT EXISTS idx_candidates_name_search ON public.candidates USING gin (to_tsvector('simple',coalesce(candidate_name,'')));

COMMENT ON TABLE public.vendors IS 'Talendro ROP vendor registry; restored by migration 010 if migration 009 removed it.';
COMMENT ON FUNCTION public.rop_guard_candidate_engagement() IS 'Enforces one active interview/offer engagement per candidate; rejected records release the candidate.';
