-- ============================================================
-- TALENDRO ROP - FULL RECRUITMENT + BUSINESS WORKFLOW FOUNDATION
-- Migration 011 (idempotent where practical)
-- IMPORTANT: Apply to a STAGING database first. Never run directly
-- against production without backup and verification.
-- ============================================================

-- 1) Employee identity, band and protected primary administrator
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS band TEXT;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS employee_id_source TEXT NOT NULL DEFAULT 'manual';
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS is_primary_admin BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS account_created_by UUID REFERENCES public.profiles(id);
ALTER TABLE public.profiles ADD COLUMN IF NOT EXISTS invitation_status TEXT NOT NULL DEFAULT 'existing'
  CHECK (invitation_status IN ('existing','invited','activated'));

-- Mark the earliest existing admin as the protected root account, only if
-- no protected admin has already been designated.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.profiles WHERE is_primary_admin = TRUE) THEN
    UPDATE public.profiles p SET is_primary_admin = TRUE
    WHERE p.id = (
      SELECT id FROM public.profiles WHERE role = 'admin'
      ORDER BY created_at ASC LIMIT 1
    );
  END IF;
END $$;

CREATE SEQUENCE IF NOT EXISTS public.recruiter_employee_id_seq START WITH 1;

CREATE OR REPLACE FUNCTION public.assign_recruiter_employee_id()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.role = 'recruiter' AND (NEW.employee_id IS NULL OR btrim(NEW.employee_id) = '') THEN
    NEW.employee_id := 'TAL-R-' || lpad(nextval('public.recruiter_employee_id_seq')::text, 5, '0');
    NEW.employee_id_source := 'auto';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_assign_recruiter_employee_id ON public.profiles;
CREATE TRIGGER trg_assign_recruiter_employee_id
BEFORE INSERT OR UPDATE OF role, employee_id ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.assign_recruiter_employee_id();

CREATE OR REPLACE FUNCTION public.protect_primary_admin()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF TG_OP = 'DELETE' AND OLD.is_primary_admin THEN
    RAISE EXCEPTION 'The primary administrator account is protected and cannot be deleted';
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.is_primary_admin THEN
    IF NEW.role <> 'admin' OR NEW.status <> 'approved' OR NEW.is_primary_admin = FALSE THEN
      RAISE EXCEPTION 'The primary administrator role and active status are protected';
    END IF;
  END IF;
  RETURN CASE WHEN TG_OP = 'DELETE' THEN OLD ELSE NEW END;
END;
$$;
DROP TRIGGER IF EXISTS trg_protect_primary_admin ON public.profiles;
CREATE TRIGGER trg_protect_primary_admin
BEFORE UPDATE OR DELETE ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.protect_primary_admin();

-- 2) Requirement lifecycle and assignment model
ALTER TABLE public.requirements DROP CONSTRAINT IF EXISTS requirements_status_check;
ALTER TABLE public.requirements ADD CONSTRAINT requirements_status_check
  CHECK (status IN ('open','ongoing','hold','closed','filled','position_closed'));
ALTER TABLE public.requirements ADD COLUMN IF NOT EXISTS common_pool BOOLEAN NOT NULL DEFAULT FALSE;
ALTER TABLE public.requirements ADD COLUMN IF NOT EXISTS approved_budget NUMERIC(14,2);
ALTER TABLE public.requirements ADD COLUMN IF NOT EXISTS billing_model TEXT
  CHECK (billing_model IS NULL OR billing_model IN ('fixed_fee','percentage_ctc','custom'));
ALTER TABLE public.requirements ADD COLUMN IF NOT EXISTS billing_value NUMERIC(14,2);
ALTER TABLE public.requirements ADD COLUMN IF NOT EXISTS currency TEXT NOT NULL DEFAULT 'INR';

CREATE OR REPLACE FUNCTION public.sync_requirement_assignment_status()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.assigned_to IS NOT NULL OR NEW.common_pool = TRUE THEN
    IF NEW.status = 'open' THEN NEW.status := 'ongoing'; END IF;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_sync_requirement_assignment_status ON public.requirements;
CREATE TRIGGER trg_sync_requirement_assignment_status
BEFORE INSERT OR UPDATE OF assigned_to, common_pool, status ON public.requirements
FOR EACH ROW EXECUTE FUNCTION public.sync_requirement_assignment_status();

-- 3) Requirement-specific candidate pipeline stages and outcomes
ALTER TABLE public.submissions DROP CONSTRAINT IF EXISTS submissions_status_check;
ALTER TABLE public.submissions ADD CONSTRAINT submissions_status_check CHECK (status IN (
  'sourced','screened','submitted','shortlisted','interview_scheduled',
  'l1','l2','hr','final','l1_cleared','l2_cleared','final_round',
  'selected_not_offered','offered','joined','hold','rejected'
));
ALTER TABLE public.submissions ADD COLUMN IF NOT EXISTS engagement_owner UUID REFERENCES public.profiles(id);
ALTER TABLE public.submissions ADD COLUMN IF NOT EXISTS outcome_reason TEXT;
ALTER TABLE public.submissions ADD COLUMN IF NOT EXISTS selected_at TIMESTAMPTZ;
ALTER TABLE public.submissions ADD COLUMN IF NOT EXISTS joined_at TIMESTAMPTZ;
ALTER TABLE public.submissions ADD COLUMN IF NOT EXISTS assigned_role TEXT;
UPDATE public.submissions SET engagement_owner = submitted_by WHERE engagement_owner IS NULL;

CREATE OR REPLACE FUNCTION public.set_submission_engagement_owner()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_role TEXT;
BEGIN
  IF NEW.engagement_owner IS NULL THEN NEW.engagement_owner := NEW.submitted_by; END IF;
  SELECT role INTO v_role FROM public.profiles WHERE id = NEW.engagement_owner;
  IF v_role IS NOT NULL THEN NEW.assigned_role := v_role; END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_set_submission_engagement_owner ON public.submissions;
CREATE TRIGGER trg_set_submission_engagement_owner
BEFORE INSERT OR UPDATE OF submitted_by, engagement_owner ON public.submissions
FOR EACH ROW EXECUTE FUNCTION public.set_submission_engagement_owner();
UPDATE public.submissions s SET assigned_role = p.role, engagement_owner = COALESCE(s.engagement_owner,s.submitted_by)
FROM public.profiles p WHERE p.id = COALESCE(s.engagement_owner,s.submitted_by) AND s.assigned_role IS NULL;

CREATE TABLE IF NOT EXISTS public.submission_assignment_history (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  submission_id UUID NOT NULL REFERENCES public.submissions(id) ON DELETE CASCADE,
  assigned_to UUID REFERENCES public.profiles(id),
  assigned_role TEXT NOT NULL CHECK (assigned_role IN ('admin','leadership','recruiter')),
  assigned_by UUID NOT NULL REFERENCES public.profiles(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  ended_at TIMESTAMPTZ
);

-- 4) Offer capacity and automatic requirement closure
ALTER TABLE public.offers ADD COLUMN IF NOT EXISTS follow_up_owner UUID REFERENCES public.profiles(id);
ALTER TABLE public.offers ADD COLUMN IF NOT EXISTS offer_response_date DATE;
ALTER TABLE public.offers ADD COLUMN IF NOT EXISTS decline_reason TEXT;
ALTER TABLE public.offers ADD COLUMN IF NOT EXISTS follow_up_status TEXT NOT NULL DEFAULT 'offer_released';

CREATE OR REPLACE FUNCTION public.enforce_requirement_offer_capacity()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
  v_openings INTEGER;
  v_active_offers INTEGER;
  v_submission_status TEXT;
BEGIN
  -- Serialize offers for one JD to prevent concurrent over-offering.
  PERFORM pg_advisory_xact_lock(hashtext(NEW.requirement_id::text));
  SELECT openings INTO v_openings FROM public.requirements WHERE id = NEW.requirement_id FOR UPDATE;
  IF v_openings IS NULL THEN RAISE EXCEPTION 'Requirement not found'; END IF;
  SELECT status INTO v_submission_status FROM public.submissions WHERE id = NEW.submission_id;
  IF NEW.status IN ('offered','accepted','joined') AND v_submission_status NOT IN ('final','final_round','selected_not_offered','offered','joined') THEN
    RAISE EXCEPTION 'Candidate must complete the Final interview stage before an offer can be released';
  END IF;

  IF NEW.status IN ('offered','accepted','joined') THEN
    SELECT COUNT(*) INTO v_active_offers FROM public.offers o
    WHERE o.requirement_id = NEW.requirement_id
      AND o.status IN ('offered','accepted','joined')
      AND (TG_OP = 'INSERT' OR o.id <> NEW.id);
    IF v_active_offers >= v_openings THEN
      RAISE EXCEPTION 'Offer capacity reached for this requirement (% of % positions already offered)', v_active_offers, v_openings;
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_enforce_requirement_offer_capacity ON public.offers;
CREATE TRIGGER trg_enforce_requirement_offer_capacity
BEFORE INSERT OR UPDATE OF status, requirement_id ON public.offers
FOR EACH ROW EXECUTE FUNCTION public.enforce_requirement_offer_capacity();

CREATE OR REPLACE FUNCTION public.sync_requirement_offer_fulfilment()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_count INTEGER; v_openings INTEGER;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext(COALESCE(NEW.requirement_id, OLD.requirement_id)::text));
  SELECT openings INTO v_openings FROM public.requirements WHERE id = COALESCE(NEW.requirement_id, OLD.requirement_id);
  SELECT COUNT(*) INTO v_count FROM public.offers
   WHERE requirement_id = COALESCE(NEW.requirement_id, OLD.requirement_id)
     AND status IN ('offered','accepted','joined');
  IF v_count >= v_openings THEN
    UPDATE public.requirements SET status = 'position_closed' WHERE id = COALESCE(NEW.requirement_id, OLD.requirement_id);
    UPDATE public.submissions SET status = 'selected_not_offered',
      outcome_reason = COALESCE(outcome_reason, 'Completed the final interview stage; approved positions have already received offers')
    WHERE requirement_id = COALESCE(NEW.requirement_id, OLD.requirement_id)
      AND status IN ('final','final_round');
    UPDATE public.submissions SET status = 'hold', outcome_reason = COALESCE(outcome_reason, 'Vacancy capacity reached; retained for future consideration')
    WHERE requirement_id = COALESCE(NEW.requirement_id, OLD.requirement_id)
      AND status IN ('sourced','screened','submitted','shortlisted','interview_scheduled','l1','l2','hr','l1_cleared','l2_cleared');
  ELSIF v_count < v_openings THEN
    UPDATE public.requirements SET status = CASE WHEN assigned_to IS NOT NULL OR common_pool THEN 'ongoing' ELSE 'open' END
    WHERE id = COALESCE(NEW.requirement_id, OLD.requirement_id) AND status = 'position_closed';
  END IF;
  RETURN COALESCE(NEW, OLD);
END;
$$;
DROP TRIGGER IF EXISTS trg_sync_requirement_offer_fulfilment ON public.offers;
CREATE TRIGGER trg_sync_requirement_offer_fulfilment
AFTER INSERT OR UPDATE OF status OR DELETE ON public.offers
FOR EACH ROW EXECUTE FUNCTION public.sync_requirement_offer_fulfilment();

-- 5) Selected-but-not-offered outcome must have a reason
ALTER TABLE public.submissions DROP CONSTRAINT IF EXISTS submissions_selected_not_offered_reason;
ALTER TABLE public.submissions ADD CONSTRAINT submissions_selected_not_offered_reason
CHECK (status <> 'selected_not_offered' OR (outcome_reason IS NOT NULL AND length(btrim(outcome_reason)) > 0));

-- 6) Recruiter follow-ups for offers and first 90 days after joining
CREATE TABLE IF NOT EXISTS public.offer_followups (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  offer_id UUID NOT NULL REFERENCES public.offers(id) ON DELETE CASCADE,
  recruiter_id UUID NOT NULL REFERENCES public.profiles(id),
  followup_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  next_followup_at TIMESTAMPTZ,
  candidate_response TEXT,
  remarks TEXT NOT NULL,
  created_by UUID NOT NULL REFERENCES public.profiles(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.placement_followups (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  offer_id UUID NOT NULL REFERENCES public.offers(id) ON DELETE CASCADE,
  candidate_id UUID NOT NULL REFERENCES public.candidates(id) ON DELETE CASCADE,
  recruiter_id UUID NOT NULL REFERENCES public.profiles(id),
  milestone_day INTEGER NOT NULL CHECK (milestone_day IN (1,30,60,90)),
  due_date DATE NOT NULL,
  completed_at TIMESTAMPTZ,
  employee_status TEXT NOT NULL DEFAULT 'working' CHECK (employee_status IN ('working','resigned','terminated','unknown')),
  employee_feedback TEXT,
  recruiter_remarks TEXT,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  UNIQUE(offer_id, milestone_day)
);

CREATE OR REPLACE FUNCTION public.create_placement_followups()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_owner UUID;
BEGIN
  IF NEW.status = 'joined' AND (TG_OP = 'INSERT' OR OLD.status IS DISTINCT FROM 'joined') THEN
    v_owner := COALESCE(NEW.follow_up_owner, (SELECT s.submitted_by FROM public.submissions s WHERE s.id = NEW.submission_id));
    INSERT INTO public.placement_followups (offer_id,candidate_id,recruiter_id,milestone_day,due_date)
    VALUES
      (NEW.id,NEW.candidate_id,v_owner,1,COALESCE(NEW.joined_date,CURRENT_DATE)),
      (NEW.id,NEW.candidate_id,v_owner,30,COALESCE(NEW.joined_date,CURRENT_DATE)+30),
      (NEW.id,NEW.candidate_id,v_owner,60,COALESCE(NEW.joined_date,CURRENT_DATE)+60),
      (NEW.id,NEW.candidate_id,v_owner,90,COALESCE(NEW.joined_date,CURRENT_DATE)+90)
    ON CONFLICT (offer_id,milestone_day) DO NOTHING;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_create_placement_followups ON public.offers;
CREATE TRIGGER trg_create_placement_followups
AFTER INSERT OR UPDATE OF status, joined_date ON public.offers
FOR EACH ROW EXECUTE FUNCTION public.create_placement_followups();

-- Backfill existing joined offers
INSERT INTO public.placement_followups (offer_id,candidate_id,recruiter_id,milestone_day,due_date)
SELECT o.id,o.candidate_id,COALESCE(o.follow_up_owner,s.submitted_by),m.day,
       COALESCE(o.joined_date,CURRENT_DATE) + m.offset_days
FROM public.offers o
JOIN public.submissions s ON s.id=o.submission_id
CROSS JOIN (VALUES (1,0),(30,30),(60,60),(90,90)) AS m(day,offset_days)
WHERE o.status='joined'
ON CONFLICT (offer_id,milestone_day) DO NOTHING;

-- 7) JD/client financial management (Admin + Leadership only)
CREATE TABLE IF NOT EXISTS public.requirement_financials (
  requirement_id UUID PRIMARY KEY REFERENCES public.requirements(id) ON DELETE CASCADE,
  billing_model TEXT NOT NULL CHECK (billing_model IN ('fixed_fee','percentage_ctc','custom')),
  billing_value NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (billing_value >= 0),
  approved_budget NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (approved_budget >= 0),
  recruiter_incentive NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (recruiter_incentive >= 0),
  other_cost_budget NUMERIC(14,2) NOT NULL DEFAULT 0 CHECK (other_cost_budget >= 0),
  currency TEXT NOT NULL DEFAULT 'INR',
  notes TEXT,
  updated_by UUID NOT NULL REFERENCES public.profiles(id),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS public.financial_transactions (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  requirement_id UUID REFERENCES public.requirements(id) ON DELETE SET NULL,
  client_id UUID REFERENCES public.clients(id) ON DELETE SET NULL,
  transaction_type TEXT NOT NULL CHECK (transaction_type IN ('invoice','collection','expense','recruiter_incentive','credit_note')),
  transaction_date DATE NOT NULL DEFAULT CURRENT_DATE,
  amount NUMERIC(14,2) NOT NULL CHECK (amount >= 0),
  currency TEXT NOT NULL DEFAULT 'INR',
  reference_number TEXT,
  description TEXT NOT NULL,
  payment_status TEXT NOT NULL DEFAULT 'recorded' CHECK (payment_status IN ('recorded','pending','partial','paid','overdue','cancelled')),
  created_by UUID NOT NULL REFERENCES public.profiles(id),
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

-- 8) Audit log for privileged business changes
CREATE TABLE IF NOT EXISTS public.business_audit_log (
  id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  actor_id UUID REFERENCES public.profiles(id),
  entity_type TEXT NOT NULL,
  entity_id UUID,
  action TEXT NOT NULL,
  before_data JSONB,
  after_data JSONB,
  created_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE OR REPLACE FUNCTION public.audit_business_changes()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_id UUID; v_action TEXT;
BEGIN
  v_id := COALESCE(NEW.id, OLD.id);
  v_action := lower(TG_OP);
  INSERT INTO public.business_audit_log(actor_id,entity_type,entity_id,action,before_data,after_data)
  VALUES (auth.uid(),TG_TABLE_NAME,v_id,v_action,
    CASE WHEN TG_OP IN ('UPDATE','DELETE') THEN to_jsonb(OLD) ELSE NULL END,
    CASE WHEN TG_OP IN ('INSERT','UPDATE') THEN to_jsonb(NEW) ELSE NULL END);
  RETURN COALESCE(NEW,OLD);
END;
$$;
DROP TRIGGER IF EXISTS trg_audit_requirements ON public.requirements;
CREATE TRIGGER trg_audit_requirements AFTER INSERT OR UPDATE OR DELETE ON public.requirements FOR EACH ROW EXECUTE FUNCTION public.audit_business_changes();
DROP TRIGGER IF EXISTS trg_audit_offers ON public.offers;
CREATE TRIGGER trg_audit_offers AFTER INSERT OR UPDATE OR DELETE ON public.offers FOR EACH ROW EXECUTE FUNCTION public.audit_business_changes();
DROP TRIGGER IF EXISTS trg_audit_profiles ON public.profiles;
CREATE TRIGGER trg_audit_profiles AFTER UPDATE ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.audit_business_changes();

-- 9) RLS policies: role separation is enforced in the database.
ALTER TABLE public.submission_assignment_history ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.offer_followups ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.placement_followups ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.requirement_financials ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.financial_transactions ENABLE ROW LEVEL SECURITY;
ALTER TABLE public.business_audit_log ENABLE ROW LEVEL SECURITY;

DO $$ BEGIN
  CREATE POLICY submission_assignment_history_read ON public.submission_assignment_history FOR SELECT
    USING (public.is_admin() OR public.is_leadership() OR assigned_to = auth.uid() OR assigned_by = auth.uid());
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE POLICY submission_assignment_history_write ON public.submission_assignment_history FOR INSERT
    WITH CHECK (public.is_admin() OR public.is_leadership());
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE POLICY offer_followups_read ON public.offer_followups FOR SELECT
    USING (public.is_admin() OR public.is_leadership() OR recruiter_id = auth.uid());
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE POLICY offer_followups_write ON public.offer_followups FOR INSERT
    WITH CHECK (public.is_admin() OR public.is_leadership() OR recruiter_id = auth.uid());
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE POLICY placement_followups_read ON public.placement_followups FOR SELECT
    USING (public.is_admin() OR public.is_leadership() OR recruiter_id = auth.uid());
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE POLICY placement_followups_write ON public.placement_followups FOR INSERT
    WITH CHECK (public.is_admin() OR public.is_leadership() OR recruiter_id = auth.uid());
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE POLICY placement_followups_update ON public.placement_followups FOR UPDATE
    USING (public.is_admin() OR public.is_leadership() OR recruiter_id = auth.uid())
    WITH CHECK (public.is_admin() OR public.is_leadership() OR recruiter_id = auth.uid());
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE POLICY requirement_financials_read ON public.requirement_financials FOR SELECT
    USING (public.is_admin() OR public.is_leadership());
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE POLICY requirement_financials_write ON public.requirement_financials FOR ALL
    USING (public.is_admin() OR public.is_leadership())
    WITH CHECK (public.is_admin() OR public.is_leadership());
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE POLICY financial_transactions_read ON public.financial_transactions FOR SELECT
    USING (public.is_admin() OR public.is_leadership());
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE POLICY financial_transactions_write ON public.financial_transactions FOR ALL
    USING (public.is_admin() OR public.is_leadership())
    WITH CHECK (public.is_admin() OR public.is_leadership());
EXCEPTION WHEN duplicate_object THEN NULL; END $$;
DO $$ BEGIN
  CREATE POLICY business_audit_log_read ON public.business_audit_log FOR SELECT
    USING (public.is_admin() OR public.is_leadership());
EXCEPTION WHEN duplicate_object THEN NULL; END $$;

CREATE INDEX IF NOT EXISTS idx_submission_history_submission ON public.submission_assignment_history(submission_id,created_at DESC);
CREATE INDEX IF NOT EXISTS idx_offer_followups_owner_next ON public.offer_followups(recruiter_id,next_followup_at);
CREATE INDEX IF NOT EXISTS idx_placement_followups_owner_due ON public.placement_followups(recruiter_id,due_date);
CREATE INDEX IF NOT EXISTS idx_financial_transactions_requirement ON public.financial_transactions(requirement_id,transaction_date DESC);
CREATE INDEX IF NOT EXISTS idx_business_audit_entity ON public.business_audit_log(entity_type,entity_id,created_at DESC);

COMMENT ON TABLE public.requirement_financials IS 'Confidential JD-level commercial terms; RLS restricts to Admin and Leadership.';
COMMENT ON TABLE public.placement_followups IS 'Automatic Day 1/30/60/90 recruiter follow-up milestones after a candidate joins.';
COMMENT ON TABLE public.business_audit_log IS 'Append-only audit trail for requirement, offer and profile changes.';

-- 10) Recruiter visibility is limited to explicitly assigned or common-pool JDs.
-- Candidate Bank remains a shared talent pool; requirement pipeline rows do not.
DROP POLICY IF EXISTS "requirements_select" ON public.requirements;
CREATE POLICY requirements_select_assigned_or_common ON public.requirements
  FOR SELECT USING (
    public.is_leadership()
    OR assigned_to = auth.uid()
    OR common_pool = TRUE
  );

DROP POLICY IF EXISTS "submissions_select" ON public.submissions;
CREATE POLICY submissions_select_requirement_scope ON public.submissions
  FOR SELECT USING (
    public.is_leadership()
    OR EXISTS (
      SELECT 1 FROM public.requirements r
      WHERE r.id = submissions.requirement_id
        AND (r.assigned_to = auth.uid() OR r.common_pool = TRUE)
    )
  );
DROP POLICY IF EXISTS "submissions_insert" ON public.submissions;
CREATE POLICY submissions_insert_requirement_scope ON public.submissions
  FOR INSERT WITH CHECK (
    public.is_leadership()
    OR EXISTS (
      SELECT 1 FROM public.requirements r
      WHERE r.id = submissions.requirement_id
        AND (r.assigned_to = auth.uid() OR r.common_pool = TRUE)
    )
  );
DROP POLICY IF EXISTS "submissions_update" ON public.submissions;
CREATE POLICY submissions_update_requirement_scope ON public.submissions
  FOR UPDATE USING (
    public.is_leadership()
    OR EXISTS (
      SELECT 1 FROM public.requirements r
      WHERE r.id = submissions.requirement_id
        AND (r.assigned_to = auth.uid() OR r.common_pool = TRUE)
    )
  ) WITH CHECK (
    public.is_leadership()
    OR EXISTS (
      SELECT 1 FROM public.requirements r
      WHERE r.id = submissions.requirement_id
        AND (r.assigned_to = auth.uid() OR r.common_pool = TRUE)
    )
  );

-- Offers follow the recruiter who owns the underlying submission unless
-- explicitly reassigned by Admin/Leadership.
CREATE OR REPLACE FUNCTION public.set_offer_followup_owner()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.follow_up_owner IS NULL THEN
    SELECT COALESCE(r.assigned_to,auth.uid(),s.engagement_owner,s.submitted_by) INTO NEW.follow_up_owner
    FROM public.submissions s JOIN public.requirements r ON r.id = s.requirement_id
    WHERE s.id = NEW.submission_id;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_set_offer_followup_owner ON public.offers;
CREATE TRIGGER trg_set_offer_followup_owner
BEFORE INSERT OR UPDATE OF submission_id, follow_up_owner ON public.offers
FOR EACH ROW EXECUTE FUNCTION public.set_offer_followup_owner();

-- Recruiters only see and update offers they own; Admin/Leadership retain
-- organization-wide visibility. Offer insert must belong to a JD in scope.
DROP POLICY IF EXISTS "offers_select" ON public.offers;
CREATE POLICY offers_select_owner_or_leadership ON public.offers
  FOR SELECT USING (public.is_leadership() OR follow_up_owner = auth.uid() OR created_by = auth.uid());
DROP POLICY IF EXISTS "offers_insert" ON public.offers;
CREATE POLICY offers_insert_requirement_scope ON public.offers
  FOR INSERT WITH CHECK (
    public.is_leadership()
    OR EXISTS (
      SELECT 1 FROM public.submissions s
      JOIN public.requirements r ON r.id = s.requirement_id
      WHERE s.id = offers.submission_id
        AND (r.assigned_to = auth.uid() OR r.common_pool = TRUE)
    )
  );
DROP POLICY IF EXISTS "offers_update" ON public.offers;
CREATE POLICY offers_update_owner_or_leadership ON public.offers
  FOR UPDATE USING (public.is_leadership() OR follow_up_owner = auth.uid() OR created_by = auth.uid())
  WITH CHECK (public.is_leadership() OR follow_up_owner = auth.uid() OR created_by = auth.uid());
DROP POLICY IF EXISTS "offers_delete" ON public.offers;
CREATE POLICY offers_delete_admin_only ON public.offers FOR DELETE USING (public.is_admin());

-- Safe, read-only Candidate Bank projection. It exposes only the minimum
-- assignment context needed on cards (not candidate PAN, client records,
-- interview notes or financial data) and is available to approved users.
CREATE OR REPLACE VIEW public.candidate_bank_engagements
WITH (security_barrier = true) AS
SELECT
  s.id,
  s.candidate_id,
  s.requirement_id,
  s.status,
  s.submission_date,
  s.outcome_reason,
  COALESCE(s.engagement_owner,s.submitted_by) AS engagement_owner,
  p.full_name AS engagement_owner_name,
  p.role AS engagement_owner_role,
  r.requirement_title,
  r.fg_id
FROM public.submissions s
JOIN public.requirements r ON r.id = s.requirement_id
LEFT JOIN public.profiles p ON p.id = COALESCE(s.engagement_owner,s.submitted_by)
WHERE EXISTS (SELECT 1 FROM public.profiles viewer WHERE viewer.id = auth.uid() AND viewer.status = 'approved');
GRANT SELECT ON public.candidate_bank_engagements TO authenticated;

-- New clients start inactive. A client becomes active when at least one
-- requirement is released for sourcing (assigned to a recruiter or common pool).
ALTER TABLE public.clients ALTER COLUMN status SET DEFAULT 'inactive';
CREATE OR REPLACE FUNCTION public.activate_client_when_sourcing_starts()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.client_id IS NOT NULL AND (NEW.assigned_to IS NOT NULL OR NEW.common_pool = TRUE OR NEW.status = 'ongoing') THEN
    UPDATE public.clients SET status = 'active' WHERE id = NEW.client_id;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_activate_client_when_sourcing_starts ON public.requirements;
CREATE TRIGGER trg_activate_client_when_sourcing_starts
AFTER INSERT OR UPDATE OF assigned_to, common_pool, status ON public.requirements
FOR EACH ROW EXECUTE FUNCTION public.activate_client_when_sourcing_starts();

CREATE OR REPLACE FUNCTION public.assign_primary_admin_if_missing()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.role = 'admin' AND NOT EXISTS (SELECT 1 FROM public.profiles WHERE is_primary_admin = TRUE AND id <> NEW.id) THEN
    NEW.is_primary_admin := TRUE;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_assign_primary_admin_if_missing ON public.profiles;
CREATE TRIGGER trg_assign_primary_admin_if_missing
BEFORE INSERT OR UPDATE OF role ON public.profiles
FOR EACH ROW EXECUTE FUNCTION public.assign_primary_admin_if_missing();
UPDATE public.offers o
SET follow_up_owner = COALESCE(r.assigned_to,s.engagement_owner,s.submitted_by)
FROM public.submissions s
JOIN public.requirements r ON r.id = s.requirement_id
WHERE o.submission_id = s.id AND o.follow_up_owner IS NULL;

-- Record the actual actor for stage changes and preserve engagement-owner
-- changes independently from stage history.
CREATE OR REPLACE FUNCTION public.log_submission_stage_change()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF OLD.status IS DISTINCT FROM NEW.status THEN
    INSERT INTO public.candidate_stage_history(submission_id,candidate_id,from_status,to_status,changed_by,notes)
    VALUES (NEW.id,NEW.candidate_id,OLD.status,NEW.status,COALESCE(auth.uid(),NEW.submitted_by),NEW.outcome_reason);
  END IF;
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.log_submission_engagement_assignment()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE v_role TEXT;
BEGIN
  IF TG_OP = 'INSERT' OR OLD.engagement_owner IS DISTINCT FROM NEW.engagement_owner THEN
    SELECT role INTO v_role FROM public.profiles WHERE id = COALESCE(NEW.engagement_owner,NEW.submitted_by);
    IF TG_OP = 'UPDATE' THEN
      UPDATE public.submission_assignment_history SET ended_at = NOW()
      WHERE submission_id = NEW.id AND ended_at IS NULL;
    END IF;
    INSERT INTO public.submission_assignment_history(submission_id,assigned_to,assigned_role,assigned_by)
    VALUES (NEW.id,COALESCE(NEW.engagement_owner,NEW.submitted_by),COALESCE(v_role,'recruiter'),COALESCE(auth.uid(),NEW.submitted_by));
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_log_submission_engagement_assignment ON public.submissions;
CREATE TRIGGER trg_log_submission_engagement_assignment
AFTER INSERT OR UPDATE OF engagement_owner ON public.submissions
FOR EACH ROW EXECUTE FUNCTION public.log_submission_engagement_assignment();

INSERT INTO public.submission_assignment_history(submission_id,assigned_to,assigned_role,assigned_by)
SELECT s.id,COALESCE(s.engagement_owner,s.submitted_by),COALESCE(p.role,'recruiter'),s.submitted_by
FROM public.submissions s
LEFT JOIN public.profiles p ON p.id=COALESCE(s.engagement_owner,s.submitted_by)
WHERE NOT EXISTS (SELECT 1 FROM public.submission_assignment_history h WHERE h.submission_id=s.id);

CREATE OR REPLACE FUNCTION public.enforce_offer_stage_transition()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
BEGIN
  IF NEW.status = 'offered' AND OLD.status NOT IN ('final','final_round','selected_not_offered') THEN
    RAISE EXCEPTION 'Only candidates who reached the Final stage or Selected – Not Offered can be offered';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS trg_enforce_offer_stage_transition ON public.submissions;
CREATE TRIGGER trg_enforce_offer_stage_transition
BEFORE UPDATE OF status ON public.submissions
FOR EACH ROW EXECUTE FUNCTION public.enforce_offer_stage_transition();
CREATE UNIQUE INDEX IF NOT EXISTS idx_profiles_single_primary_admin
ON public.profiles(is_primary_admin) WHERE is_primary_admin = TRUE;
