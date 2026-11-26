BEGIN;-- AWARDVOTE DATABASE MIGRATION
-- Branch: ui/award-voting-v2
-- REVIEW REQUIRED BEFORE EXECUTION
-- Existing database upgrade
-- Generated: 2026-11-26T13:39:40.109Z

-- ========================================
-- phase1_power_platform.sql
-- ========================================

-- AwardVote Power Platform Phase 1 migration
-- Adds multi-event ownership, configurable pricing and reconciliation metadata.

create table if not exists public.admin_award_spaces (
  admin_id uuid not null references public.admins(id) on delete cascade,
  award_space_id uuid not null references public.award_spaces(id) on delete cascade,
  role text not null default 'owner' check (role in ('owner','admin','finance','viewer')),
  created_at timestamptz not null default now(),
  primary key (admin_id, award_space_id)
);

insert into public.admin_award_spaces(admin_id, award_space_id, role)
select id, award_space_id, 'owner' from public.admins
on conflict (admin_id, award_space_id) do nothing;

alter table public.admin_award_spaces enable row level security;

alter table public.settings add column if not exists vote_price_minor integer not null default 100 check(vote_price_minor > 0);
alter table public.settings add column if not exists currency text not null default 'GHS';
alter table public.settings add column if not exists vote_packages jsonb not null default '[{"votes":10,"amount_minor":1000},{"votes":50,"amount_minor":5000},{"votes":100,"amount_minor":10000}]'::jsonb;

alter table public.votes add column if not exists payment_channel text;
alter table public.votes add column if not exists provider_status text;
alter table public.votes add column if not exists last_reconciled_at timestamptz;
alter table public.votes add column if not exists provider_paid_at timestamptz;
create index if not exists votes_payment_status_idx on public.votes(award_space_id,status,created_at desc);
create index if not exists votes_payment_channel_idx on public.votes(award_space_id,payment_channel,created_at desc);


-- ========================================
-- phase2_roles_audit.sql
-- ========================================

-- AwardVote Phase 2: team roles and immutable audit trail
create table if not exists public.audit_logs (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 admin_id uuid references public.admins(id) on delete set null,
 action text not null,
 entity_type text not null,
 entity_id text,
 details jsonb not null default '{}'::jsonb,
 created_at timestamptz not null default now()
);
create index if not exists audit_logs_space_created_idx on public.audit_logs(award_space_id,created_at desc);
alter table public.audit_logs enable row level security;

-- Existing event owners remain owners. Supported roles:
-- owner: full control/team management
-- admin: nominees/settings/events
-- finance: payments/reconciliation/audit
-- viewer: read-only reporting


-- ========================================
-- phase3_integrity.sql
-- ========================================

-- AwardVote Phase 3: fraud and integrity monitoring
create table if not exists public.integrity_alerts (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 vote_id uuid references public.votes(id) on delete cascade,
 candidate_id uuid references public.candidates(id) on delete set null,
 alert_type text not null,
 severity text not null check (severity in ('low','medium','high','critical')),
 status text not null default 'open' check (status in ('open','reviewing','resolved','dismissed')),
 title text not null,
 details jsonb not null default '{}'::jsonb,
 created_at timestamptz not null default now(),
 reviewed_at timestamptz,
 reviewed_by uuid references public.admins(id) on delete set null,
 resolution_note text
);
create index if not exists integrity_alerts_space_status_idx on public.integrity_alerts(award_space_id,status,created_at desc);
create unique index if not exists integrity_alerts_vote_type_unique on public.integrity_alerts(vote_id,alert_type) where vote_id is not null;
alter table public.integrity_alerts enable row level security;

create or replace function public.detect_vote_integrity_alerts()
returns trigger language plpgsql security definer set search_path=public as $$
declare recent_same_ip integer; recent_same_voter integer; recent_candidate integer;
begin
 if new.payment_reference is null then return new; end if;
 if new.quantity >= 250 then
  insert into integrity_alerts(award_space_id,vote_id,candidate_id,alert_type,severity,title,details)
  values(new.award_space_id,new.id,new.candidate_id,'large_vote_purchase',case when new.quantity>=500 then 'high' else 'medium' end,'Large vote purchase',jsonb_build_object('quantity',new.quantity,'reference',new.payment_reference)) on conflict do nothing;
 end if;
 if new.ip_hash is not null then
  select count(*) into recent_same_ip from votes where award_space_id=new.award_space_id and ip_hash=new.ip_hash and created_at>=now()-interval '10 minutes';
  if recent_same_ip>=8 then insert into integrity_alerts(award_space_id,vote_id,candidate_id,alert_type,severity,title,details) values(new.award_space_id,new.id,new.candidate_id,'ip_velocity','high','High transaction velocity from one network',jsonb_build_object('transactions_10m',recent_same_ip)) on conflict do nothing; end if;
 end if;
 select count(*) into recent_same_voter from votes where award_space_id=new.award_space_id and voter_hash=new.voter_hash and created_at>=now()-interval '10 minutes';
 if recent_same_voter>=6 then insert into integrity_alerts(award_space_id,vote_id,candidate_id,alert_type,severity,title,details) values(new.award_space_id,new.id,new.candidate_id,'voter_velocity','high','Repeated transactions from one voter token',jsonb_build_object('transactions_10m',recent_same_voter)) on conflict do nothing; end if;
 select count(*) into recent_candidate from votes where award_space_id=new.award_space_id and candidate_id=new.candidate_id and created_at>=now()-interval '5 minutes';
 if recent_candidate>=30 then insert into integrity_alerts(award_space_id,vote_id,candidate_id,alert_type,severity,title,details) values(new.award_space_id,new.id,new.candidate_id,'candidate_burst','medium','Unusual voting burst for candidate',jsonb_build_object('transactions_5m',recent_candidate)) on conflict do nothing; end if;
 return new;
end $$;
drop trigger if exists trg_detect_vote_integrity on public.votes;
create trigger trg_detect_vote_integrity after insert on public.votes for each row execute function public.detect_vote_integrity_alerts();


-- ========================================
-- phase4_audit.sql
-- ========================================

-- AwardVote Phase 4: stronger audit trail metadata and tamper resistance
alter table public.audit_logs add column if not exists actor_role text;
alter table public.audit_logs add column if not exists ip_hash text;
alter table public.audit_logs add column if not exists user_agent text;
alter table public.audit_logs add column if not exists request_id text;
create index if not exists audit_logs_action_idx on public.audit_logs(award_space_id,action,created_at desc);
create index if not exists audit_logs_entity_idx on public.audit_logs(award_space_id,entity_type,entity_id,created_at desc);

-- Audit rows are append-only through the application service role.
-- No client-side RLS policies are created for insert/update/delete.


-- ========================================
-- phase5_results_control.sql
-- ========================================

-- AwardVote Phase 5: results control centre
alter table public.settings add column if not exists results_mode text not null default 'live'
  check(results_mode in ('live','hidden','percentage','ranking','publish_after_close','scheduled'));
alter table public.settings add column if not exists results_publish_at timestamptz;
alter table public.settings add column if not exists results_show_vote_totals boolean not null default true;
alter table public.settings add column if not exists results_show_percentages boolean not null default true;


-- ========================================
-- phase6_notifications.sql
-- ========================================

create table if not exists public.notifications (id uuid primary key default gen_random_uuid(), award_space_id uuid not null references public.award_spaces(id) on delete cascade, recipient text not null, channel text not null, template text not null, status text not null default 'pending', payload jsonb not null default '{}'::jsonb, created_at timestamptz not null default now(), sent_at timestamptz); create index if not exists notifications_space_created_idx on public.notifications(award_space_id,created_at desc); alter table public.notifications enable row level security;


-- ========================================
-- phase7_branding.sql
-- ========================================

-- Phase 7: branded award portals
alter table public.award_spaces add column if not exists logo_url text;
alter table public.award_spaces add column if not exists banner_url text;
alter table public.award_spaces add column if not exists primary_color text not null default '#0b1220';
alter table public.award_spaces add column if not exists accent_color text not null default '#f4b41a';
alter table public.award_spaces add column if not exists organizer_name text;
alter table public.award_spaces add column if not exists website_url text;


-- ========================================
-- phase8_custom_domains.sql
-- ========================================

-- Phase 8: custom domains
alter table public.award_spaces add column if not exists custom_domain text;
alter table public.award_spaces add column if not exists domain_status text not null default 'not_configured';
alter table public.award_spaces add column if not exists domain_verification_token text;
alter table public.award_spaces add column if not exists domain_verified_at timestamptz;
create unique index if not exists award_spaces_custom_domain_unique on public.award_spaces(lower(custom_domain)) where custom_domain is not null;


-- ========================================
-- phase9_nominations.sql
-- ========================================

-- Phase 9: nomination stage
create table if not exists public.nominations (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 nominee_name text not null,
 category text not null,
 department text,
 bio text,
 image_url text,
 nominator_name text,
 nominator_email text,
 status text not null default 'pending' check(status in ('pending','approved','rejected')),
 reviewed_by uuid references public.admins(id) on delete set null,
 reviewed_at timestamptz,
 created_at timestamptz not null default now()
);
create index if not exists nominations_space_status_idx on public.nominations(award_space_id,status,created_at desc);
alter table public.settings add column if not exists nominations_open boolean not null default false;
alter table public.settings add column if not exists nominations_start timestamptz;
alter table public.settings add column if not exists nominations_end timestamptz;
alter table public.nominations enable row level security;


-- ========================================
-- phase10_event_lifecycle.sql
-- ========================================

-- Phase 10: event lifecycle
alter table public.award_spaces add column if not exists lifecycle_stage text not null default 'setup'
  check(lifecycle_stage in ('setup','nominations','voting','results','completed','archived'));
alter table public.award_spaces add column if not exists lifecycle_updated_at timestamptz not null default now();
create index if not exists award_spaces_lifecycle_idx on public.award_spaces(lifecycle_stage);


-- ========================================
-- phase11_election_mode.sql
-- ========================================

-- Phase 11: dual-mode platform foundation
-- Keeps commercial award voting separate from organizational election rules.
alter table public.award_spaces add column if not exists event_type text not null default 'award'
  check (event_type in ('award','election'));
alter table public.award_spaces add column if not exists election_kind text
  check (election_kind is null or election_kind in ('organization','association','student','company','church','club','union','other'));

create table if not exists public.election_positions (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 name text not null,
 description text,
 max_selections integer not null default 1 check(max_selections > 0),
 display_order integer not null default 0,
 created_at timestamptz not null default now(),
 unique(award_space_id,name)
);
create index if not exists election_positions_space_idx on public.election_positions(award_space_id,display_order);
alter table public.election_positions enable row level security;

alter table public.candidates add column if not exists election_position_id uuid references public.election_positions(id) on delete set null;
create index if not exists candidates_election_position_idx on public.candidates(award_space_id,election_position_id);


-- ========================================
-- phase12_voter_register.sql
-- ========================================

-- Phase 12: election voter register and eligibility
create table if not exists public.election_voters (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 voter_code text not null,
 full_name text not null,
 email text,
 phone text,
 group_name text,
 external_id text,
 is_eligible boolean not null default true,
 status text not null default 'eligible' check(status in ('eligible','suspended','voted')),
 ballot_issued_at timestamptz,
 voted_at timestamptz,
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now(),
 unique(award_space_id,voter_code)
);
create unique index if not exists election_voters_external_unique on public.election_voters(award_space_id,external_id) where external_id is not null;
create index if not exists election_voters_space_status_idx on public.election_voters(award_space_id,status,created_at desc);
create index if not exists election_voters_group_idx on public.election_voters(award_space_id,group_name);
alter table public.election_voters enable row level security;


-- ========================================
-- phase13_voter_auth.sql
-- ========================================

-- Phase 13: secure voter authentication and OTP
create table if not exists public.election_voter_auth (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 voter_id uuid not null references public.election_voters(id) on delete cascade,
 otp_hash text not null,
 otp_expires_at timestamptz not null,
 attempts integer not null default 0,
 verified_at timestamptz,
 session_hash text,
 session_expires_at timestamptz,
 created_at timestamptz not null default now()
);
create index if not exists election_voter_auth_lookup_idx on public.election_voter_auth(award_space_id,voter_id,created_at desc);
create index if not exists election_voter_auth_session_idx on public.election_voter_auth(session_hash) where session_hash is not null;
alter table public.election_voter_auth enable row level security;


-- ========================================
-- phase14_secret_ballot.sql
-- ========================================

-- Phase 14: secret ballot and one-person-one-vote engine
-- Identity/eligibility stays in election_voters. Ballot choices live separately and contain no voter_id.
create table if not exists public.election_ballot_receipts (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 voter_id uuid not null references public.election_voters(id) on delete restrict,
 receipt_code text not null unique,
 cast_at timestamptz not null default now(),
 unique(award_space_id,voter_id)
);
create table if not exists public.election_ballots (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 receipt_code text not null unique,
 cast_at timestamptz not null default now()
);
create table if not exists public.election_ballot_choices (
 id uuid primary key default gen_random_uuid(),
 ballot_id uuid not null references public.election_ballots(id) on delete cascade,
 position_id uuid not null references public.election_positions(id) on delete restrict,
 candidate_id uuid not null references public.candidates(id) on delete restrict,
 created_at timestamptz not null default now(),
 unique(ballot_id,position_id,candidate_id)
);
create index if not exists election_ballots_space_idx on public.election_ballots(award_space_id,cast_at);
create index if not exists election_choices_position_idx on public.election_ballot_choices(position_id,candidate_id);
alter table public.election_ballot_receipts enable row level security;
alter table public.election_ballots enable row level security;
alter table public.election_ballot_choices enable row level security;

create or replace function public.cast_secret_ballot(
 p_award_space_id uuid,p_voter_id uuid,p_receipt_code text,p_choices jsonb
) returns uuid language plpgsql security definer set search_path=public as $$
declare b uuid; item jsonb; pos uuid; cand uuid; maxsel integer; n integer;
begin
 if exists(select 1 from election_ballot_receipts where award_space_id=p_award_space_id and voter_id=p_voter_id) then raise exception 'Voter has already cast a ballot'; end if;
 if not exists(select 1 from election_voters where id=p_voter_id and award_space_id=p_award_space_id and is_eligible=true and status='eligible') then raise exception 'Voter is not eligible'; end if;
 if not exists(select 1 from award_spaces where id=p_award_space_id and event_type='election' and lifecycle_stage='voting') then raise exception 'Voting is not open'; end if;
 for pos in select id from election_positions where award_space_id=p_award_space_id loop
   select count(*) into n from jsonb_array_elements(p_choices) x where (x->>'positionId')::uuid=pos;
   select max_selections into maxsel from election_positions where id=pos;
   if n>maxsel then raise exception 'Too many selections for a ballot position'; end if;
 end loop;
 for item in select * from jsonb_array_elements(p_choices) loop
   pos=(item->>'positionId')::uuid; cand=(item->>'candidateId')::uuid;
   if not exists(select 1 from candidates where id=cand and award_space_id=p_award_space_id and election_position_id=pos) then raise exception 'Invalid candidate selection'; end if;
 end loop;
 insert into election_ballot_receipts(award_space_id,voter_id,receipt_code) values(p_award_space_id,p_voter_id,p_receipt_code);
 insert into election_ballots(award_space_id,receipt_code) values(p_award_space_id,p_receipt_code) returning id into b;
 for item in select * from jsonb_array_elements(p_choices) loop
   insert into election_ballot_choices(ballot_id,position_id,candidate_id) values(b,(item->>'positionId')::uuid,(item->>'candidateId')::uuid);
 end loop;
 update election_voters set status='voted',voted_at=now(),updated_at=now() where id=p_voter_id;
 update election_voter_auth set session_hash=null,session_expires_at=now() where voter_id=p_voter_id and award_space_id=p_award_space_id;
 return b;
end $$;


-- ========================================
-- phase15_election_controls.sql
-- ========================================

-- Phase 15: election opening, closing and ballot lock controls
alter table public.award_spaces add column if not exists ballot_locked boolean not null default false;
alter table public.award_spaces add column if not exists ballot_locked_at timestamptz;
alter table public.award_spaces add column if not exists election_opened_at timestamptz;
alter table public.award_spaces add column if not exists election_closed_at timestamptz;


-- ========================================
-- phase16_election_results.sql
-- ========================================

-- Phase 16: sealed election results and controlled release
alter table public.award_spaces add column if not exists election_results_released boolean not null default false;
alter table public.award_spaces add column if not exists election_results_released_at timestamptz;
alter table public.award_spaces add column if not exists election_results_released_by uuid references public.admins(id) on delete set null;


-- ========================================
-- phase17_election_certification.sql
-- ========================================

-- Phase 17: election results certification and immutable snapshot
alter table public.award_spaces add column if not exists election_certified boolean not null default false;
alter table public.award_spaces add column if not exists election_certified_at timestamptz;
alter table public.award_spaces add column if not exists election_certified_by uuid references public.admins(id) on delete set null;
alter table public.award_spaces add column if not exists election_certificate_code text unique;

create table if not exists public.election_result_certificates (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null unique references public.award_spaces(id) on delete restrict,
 certificate_code text not null unique,
 certified_by uuid references public.admins(id) on delete set null,
 ballots_cast integer not null,
 results_snapshot jsonb not null,
 results_hash text not null,
 certified_at timestamptz not null default now()
);
alter table public.election_result_certificates enable row level security;


-- ========================================
-- phase18_election_officials.sql
-- ========================================

-- Phase 18: election officials, returning officers and observers
-- Extend event team roles for election governance.
alter table public.admin_award_spaces drop constraint if exists admin_award_spaces_role_check;
alter table public.admin_award_spaces add constraint admin_award_spaces_role_check
  check (role in ('owner','admin','finance','viewer','returning_officer','election_officer','observer'));

create table if not exists public.election_official_assignments (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 admin_id uuid not null references public.admins(id) on delete cascade,
 title text,
 assigned_by uuid references public.admins(id) on delete set null,
 created_at timestamptz not null default now(),
 unique(award_space_id,admin_id)
);
create index if not exists election_official_assignments_space_idx on public.election_official_assignments(award_space_id,created_at);
alter table public.election_official_assignments enable row level security;


-- ========================================
-- phase19_election_integrity.sql
-- ========================================

-- Phase 19: election integrity incidents
create table if not exists public.election_incidents (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 incident_type text not null,
 severity text not null default 'medium' check(severity in ('low','medium','high','critical')),
 status text not null default 'open' check(status in ('open','reviewing','resolved','dismissed')),
 title text not null,
 details jsonb not null default '{}'::jsonb,
 source text not null default 'system' check(source in ('system','official','observer')),
 reported_by uuid references public.admins(id) on delete set null,
 assigned_to uuid references public.admins(id) on delete set null,
 resolution_note text,
 reviewed_at timestamptz,
 resolved_at timestamptz,
 created_at timestamptz not null default now()
);
create index if not exists election_incidents_space_created_idx on public.election_incidents(award_space_id,created_at desc);
create index if not exists election_incidents_status_idx on public.election_incidents(award_space_id,status,severity);
alter table public.election_incidents enable row level security;


-- ========================================
-- phase20_receipt_verification_and_secret_ballot_hardening.sql
-- ========================================

-- Phase 20: harden secret ballot privacy and add public receipt verification
-- IMPORTANT: voter receipt codes must never be stored on anonymous ballot rows.

-- Sever the legacy shared receipt-code link for any ballots already cast.
update public.election_ballots
set receipt_code = 'ANON-' || encode(gen_random_bytes(16),'hex');

-- Anonymous ballot timestamps are not required for turnout (receipt timestamps provide turnout).
-- Remove precise ballot timestamps to reduce timing correlation with voter participation records.
alter table public.election_ballots alter column cast_at drop not null;
update public.election_ballots set cast_at = null;

create or replace function public.cast_secret_ballot(
 p_award_space_id uuid,p_voter_id uuid,p_receipt_code text,p_choices jsonb
) returns uuid language plpgsql security definer set search_path=public as $$
declare b uuid; item jsonb; pos uuid; cand uuid; maxsel integer; n integer; anon_code text;
begin
 if exists(select 1 from election_ballot_receipts where award_space_id=p_award_space_id and voter_id=p_voter_id) then raise exception 'Voter has already cast a ballot'; end if;
 if not exists(select 1 from election_voters where id=p_voter_id and award_space_id=p_award_space_id and is_eligible=true and status='eligible') then raise exception 'Voter is not eligible'; end if;
 if not exists(select 1 from award_spaces where id=p_award_space_id and event_type='election' and lifecycle_stage='voting') then raise exception 'Voting is not open'; end if;
 for pos in select id from election_positions where award_space_id=p_award_space_id loop
   select count(*) into n from jsonb_array_elements(p_choices) x where (x->>'positionId')::uuid=pos;
   select max_selections into maxsel from election_positions where id=pos;
   if n>maxsel then raise exception 'Too many selections for a ballot position'; end if;
 end loop;
 for item in select * from jsonb_array_elements(p_choices) loop
   pos=(item->>'positionId')::uuid; cand=(item->>'candidateId')::uuid;
   if not exists(select 1 from candidates where id=cand and award_space_id=p_award_space_id and election_position_id=pos) then raise exception 'Invalid candidate selection'; end if;
 end loop;
 anon_code='ANON-' || encode(gen_random_bytes(16),'hex');
 insert into election_ballot_receipts(award_space_id,voter_id,receipt_code) values(p_award_space_id,p_voter_id,p_receipt_code);
 insert into election_ballots(award_space_id,receipt_code,cast_at) values(p_award_space_id,anon_code,null) returning id into b;
 for item in select * from jsonb_array_elements(p_choices) loop
   insert into election_ballot_choices(ballot_id,position_id,candidate_id) values(b,(item->>'positionId')::uuid,(item->>'candidateId')::uuid);
 end loop;
 update election_voters set status='voted',voted_at=now(),updated_at=now() where id=p_voter_id;
 update election_voter_auth set session_hash=null,session_expires_at=now() where voter_id=p_voter_id and award_space_id=p_award_space_id;
 return b;
end $$;

revoke all on function public.cast_secret_ballot(uuid,uuid,text,jsonb) from public;
revoke execute on function public.cast_secret_ballot(uuid,uuid,text,jsonb) from anon,authenticated;
grant execute on function public.cast_secret_ballot(uuid,uuid,text,jsonb) to service_role;


-- ========================================
-- phase21_election_archive.sql
-- ========================================

-- Phase 21: permanent election archive and preservation record
alter table public.award_spaces add column if not exists election_archived_at timestamptz;
alter table public.award_spaces add column if not exists election_archived_by uuid references public.admins(id) on delete set null;
alter table public.award_spaces add column if not exists election_archive_hash text;

create table if not exists public.election_archives (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null unique references public.award_spaces(id) on delete restrict,
 archived_by uuid references public.admins(id) on delete set null,
 archive_hash text not null,
 archive_snapshot jsonb not null,
 archived_at timestamptz not null default now()
);
alter table public.election_archives enable row level security;


-- ========================================
-- phase22_election_simulation.sql
-- ========================================

-- Phase 22: isolated election dry-run simulations
create table if not exists public.election_simulations (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 created_by uuid references public.admins(id) on delete set null,
 status text not null default 'active' check(status in ('active','completed','discarded')),
 test_voters integer not null default 0,
 test_ballots integer not null default 0,
 started_at timestamptz not null default now(),
 completed_at timestamptz,
 discarded_at timestamptz,
 notes text
);
create index if not exists election_simulations_space_idx on public.election_simulations(award_space_id,started_at desc);
alter table public.election_simulations enable row level security;


-- ========================================
-- phase23_election_launch_approval.sql
-- ========================================

-- Phase 23: multi-official election launch approval
create table if not exists public.election_launch_approvals (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 admin_id uuid not null references public.admins(id) on delete cascade,
 decision text not null check(decision in ('approved','revoked')),
 note text,
 decided_at timestamptz not null default now(),
 unique(award_space_id,admin_id)
);
create index if not exists election_launch_approvals_space_idx on public.election_launch_approvals(award_space_id,decision,decided_at);
alter table public.election_launch_approvals enable row level security;

alter table public.award_spaces add column if not exists launch_approval_required integer not null default 2 check(launch_approval_required between 1 and 10);
alter table public.award_spaces add column if not exists launch_approved_at timestamptz;


-- ========================================
-- phase24_election_close_approval.sql
-- ========================================

-- Phase 24: multi-official election closing approval
create table if not exists public.election_close_approvals (
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 admin_id uuid not null references public.admins(id) on delete cascade,
 decision text not null check(decision in ('approved','revoked')),
 note text,
 decided_at timestamptz not null default now(),
 unique(award_space_id,admin_id)
);
create index if not exists election_close_approvals_space_idx on public.election_close_approvals(award_space_id,decision,decided_at);
alter table public.election_close_approvals enable row level security;
alter table public.award_spaces add column if not exists close_approval_required integer not null default 2 check(close_approval_required between 1 and 10);
alter table public.award_spaces add column if not exists close_approved_at timestamptz;


-- ========================================
-- phase25_election_pause.sql
-- ========================================

-- Phase 25: emergency election pause and controlled resume
alter table public.award_spaces add column if not exists election_paused_at timestamptz;
alter table public.award_spaces add column if not exists election_paused_by uuid references public.admins(id) on delete set null;
alter table public.award_spaces add column if not exists election_pause_reason text;
alter table public.award_spaces add column if not exists election_resumed_at timestamptz;
alter table public.award_spaces add column if not exists election_resumed_by uuid references public.admins(id) on delete set null;
alter table public.award_spaces add column if not exists election_is_paused boolean not null default false;
create table if not exists public.election_pause_history(
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 action text not null check(action in('paused','resumed')),
 reason text,
 acted_by uuid references public.admins(id) on delete set null,
 acted_at timestamptz not null default now()
);
create index if not exists election_pause_history_space_idx on public.election_pause_history(award_space_id,acted_at desc);
alter table public.election_pause_history enable row level security;


-- ========================================
-- phase26_election_disputes.sql
-- ========================================

-- Phase 26: election disputes, complaints and resolution management
create table if not exists public.election_disputes(
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 reference_code text not null unique,
 category text not null check(category in('voter_access','ballot','candidate','conduct','result','integrity','other')),
 title text not null,
 description text not null,
 complainant_name text,
 complainant_email text,
 status text not null default 'open' check(status in('open','under_review','resolved','dismissed')),
 priority text not null default 'normal' check(priority in('low','normal','high','critical')),
 resolution text,
 submitted_by uuid references public.admins(id) on delete set null,
 assigned_to uuid references public.admins(id) on delete set null,
 resolved_by uuid references public.admins(id) on delete set null,
 created_at timestamptz not null default now(),
 updated_at timestamptz not null default now(),
 resolved_at timestamptz
);
create index if not exists election_disputes_space_idx on public.election_disputes(award_space_id,status,created_at desc);
alter table public.election_disputes enable row level security;
create table if not exists public.election_dispute_notes(
 id uuid primary key default gen_random_uuid(),
 dispute_id uuid not null references public.election_disputes(id) on delete cascade,
 admin_id uuid references public.admins(id) on delete set null,
 note text not null,
 created_at timestamptz not null default now()
);
create index if not exists election_dispute_notes_idx on public.election_dispute_notes(dispute_id,created_at);
alter table public.election_dispute_notes enable row level security;


-- ========================================
-- phase27_election_final_closure.sql
-- ========================================

-- Phase 27: post-election challenge period and final closure
alter table public.award_spaces add column if not exists challenge_period_hours integer not null default 72 check(challenge_period_hours between 0 and 720);
alter table public.award_spaces add column if not exists challenge_period_started_at timestamptz;
alter table public.award_spaces add column if not exists challenge_period_ends_at timestamptz;
alter table public.award_spaces add column if not exists election_final_closed_at timestamptz;
alter table public.award_spaces add column if not exists election_final_closed_by uuid references public.admins(id) on delete set null;
create table if not exists public.election_final_closures(
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null unique references public.award_spaces(id) on delete restrict,
 closed_by uuid references public.admins(id) on delete set null,
 closed_at timestamptz not null default now(),
 statement text not null,
 open_disputes_at_close integer not null default 0,
 certificate_code text,
 final_hash text not null
);
alter table public.election_final_closures enable row level security;


-- ========================================
-- phase28_election_transparency.sql
-- ========================================

-- Phase 28: public election transparency settings
alter table public.award_spaces add column if not exists public_transparency_enabled boolean not null default false;
alter table public.award_spaces add column if not exists public_transparency_published_at timestamptz;


-- ========================================
-- phase29_election_backup.sql
-- ========================================

-- Phase 29: election backup, recovery and disaster-readiness controls
create table if not exists public.election_backups(
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete restrict,
 backup_type text not null default 'manual' check(backup_type in('manual','pre_open','pre_close','pre_archive')),
 status text not null default 'completed' check(status in('completed','verified','failed')),
 created_by uuid references public.admins(id) on delete set null,
 created_at timestamptz not null default now(),
 verified_at timestamptz,
 verified_by uuid references public.admins(id) on delete set null,
 snapshot jsonb not null,
 snapshot_hash text not null,
 record_counts jsonb not null default '{}'::jsonb,
 notes text
);
create index if not exists election_backups_space_idx on public.election_backups(award_space_id,created_at desc);
alter table public.election_backups enable row level security;
alter table public.award_spaces add column if not exists last_election_backup_at timestamptz;
alter table public.award_spaces add column if not exists last_election_backup_hash text;


-- ========================================
-- phase30_election_restore.sql
-- ========================================

-- Phase 30: controlled disaster-recovery workflow
create table if not exists public.election_restore_requests(
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete restrict,
 backup_id uuid not null references public.election_backups(id) on delete restrict,
 status text not null default 'pending' check(status in('pending','approved','executed','cancelled','failed')),
 requested_by uuid references public.admins(id) on delete set null,
 requested_at timestamptz not null default now(),
 reason text not null,
 approved_by uuid references public.admins(id) on delete set null,
 approved_at timestamptz,
 executed_by uuid references public.admins(id) on delete set null,
 executed_at timestamptz,
 pre_restore_backup_id uuid references public.election_backups(id) on delete set null,
 result_hash text,
 failure_reason text,
 unique(award_space_id,backup_id,status)
);
create index if not exists election_restore_requests_space_idx on public.election_restore_requests(award_space_id,requested_at desc);
alter table public.election_restore_requests enable row level security;


-- ========================================
-- phase31_election_health.sql
-- ========================================

-- Phase 31: election system health and operational monitoring
create table if not exists public.election_health_checks(
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 overall_status text not null check(overall_status in('healthy','warning','critical')),
 checks jsonb not null default '[]'::jsonb,
 checked_by uuid references public.admins(id) on delete set null,
 checked_at timestamptz not null default now()
);
create index if not exists election_health_checks_space_idx on public.election_health_checks(award_space_id,checked_at desc);
alter table public.election_health_checks enable row level security;


-- ========================================
-- phase32_election_alerts.sql
-- ========================================

-- Phase 32: automated election alerts and operational notifications
alter table public.notifications add column if not exists severity text not null default 'info' check(severity in('info','warning','critical'));
alter table public.notifications add column if not exists alert_key text;
alter table public.notifications add column if not exists acknowledged_at timestamptz;
alter table public.notifications add column if not exists acknowledged_by uuid references public.admins(id) on delete set null;
alter table public.notifications add column if not exists delivery_error text;
create index if not exists notifications_alert_idx on public.notifications(award_space_id,alert_key,created_at desc);
alter table public.award_spaces add column if not exists election_alert_email_enabled boolean not null default false;
alter table public.award_spaces add column if not exists election_alert_recipient text;


-- ========================================
-- phase33_election_schedule.sql
-- ========================================

-- Phase 33: election scheduling and automatic open/close controls
alter table public.award_spaces add column if not exists election_scheduled_open_at timestamptz;
alter table public.award_spaces add column if not exists election_scheduled_close_at timestamptz;
alter table public.award_spaces add column if not exists election_auto_open_enabled boolean not null default false;
alter table public.award_spaces add column if not exists election_auto_close_enabled boolean not null default false;
alter table public.award_spaces add column if not exists election_schedule_timezone text not null default 'UTC';
create table if not exists public.election_schedule_runs(
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 action text not null check(action in('open','close')),
 status text not null check(status in('executed','blocked','skipped')),
 scheduled_for timestamptz not null,
 processed_at timestamptz not null default now(),
 detail text,
 unique(award_space_id,action,scheduled_for,status)
);
create index if not exists election_schedule_runs_space_idx on public.election_schedule_runs(award_space_id,processed_at desc);
alter table public.election_schedule_runs enable row level security;


-- ========================================
-- phase34_election_config_freeze.sql
-- ========================================

-- Phase 34: election configuration freeze and approval invalidation
alter table public.award_spaces add column if not exists election_config_version integer not null default 1;
alter table public.award_spaces add column if not exists election_config_updated_at timestamptz;
alter table public.award_spaces add column if not exists election_config_frozen_at timestamptz;
alter table public.award_spaces add column if not exists election_config_frozen_by uuid references public.admins(id) on delete set null;
alter table public.award_spaces add column if not exists election_config_change_reason text;
alter table public.election_launch_approvals add column if not exists config_version integer not null default 1;
create table if not exists public.election_config_changes(
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 config_version integer not null,
 change_type text not null,
 reason text,
 changed_by uuid references public.admins(id) on delete set null,
 changed_at timestamptz not null default now()
);
create index if not exists election_config_changes_space_idx on public.election_config_changes(award_space_id,config_version desc,changed_at desc);
alter table public.election_config_changes enable row level security;


-- ========================================
-- phase35_turnout_anomaly_detection.sql
-- ========================================

-- Phase 35: turnout anomaly detection
create table if not exists public.election_turnout_scans(
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 status text not null check(status in('normal','warning','critical')),
 anomalies jsonb not null default '[]'::jsonb,
 metrics jsonb not null default '{}'::jsonb,
 scanned_by uuid references public.admins(id) on delete set null,
 scanned_at timestamptz not null default now()
);
create index if not exists election_turnout_scans_space_idx on public.election_turnout_scans(award_space_id,scanned_at desc);
alter table public.election_turnout_scans enable row level security;


-- ========================================
-- phase36_election_monitoring_scheduler.sql
-- ========================================

-- Phase 36: automated election monitoring scheduler
alter table public.award_spaces add column if not exists election_monitoring_enabled boolean not null default true;
alter table public.award_spaces add column if not exists election_monitoring_interval_minutes integer not null default 5 check(election_monitoring_interval_minutes between 1 and 60);
alter table public.award_spaces add column if not exists election_last_monitored_at timestamptz;
create table if not exists public.election_monitoring_runs(
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 status text not null check(status in('completed','partial','failed')),
 tasks jsonb not null default '[]'::jsonb,
 started_at timestamptz not null default now(),
 completed_at timestamptz,
 error text
);
create index if not exists election_monitoring_runs_space_idx on public.election_monitoring_runs(award_space_id,started_at desc);
alter table public.election_monitoring_runs enable row level security;


-- ========================================
-- phase37_automatic_incident_pause.sql
-- ========================================

-- Phase 37: automatic critical-incident pause safeguards
alter table public.award_spaces add column if not exists election_auto_pause_enabled boolean not null default true;
alter table public.award_spaces add column if not exists election_auto_paused_at timestamptz;
alter table public.award_spaces add column if not exists election_auto_pause_incident_id uuid references public.election_incidents(id) on delete set null;
alter table public.award_spaces add column if not exists election_auto_pause_requires_owner_resume boolean not null default true;


-- ========================================
-- phase38_pause_investigation.sql
-- ========================================

-- Phase 38: emergency pause investigation and clearance
create table if not exists public.election_pause_investigations(
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 incident_id uuid not null references public.election_incidents(id) on delete restrict,
 status text not null default 'open' check(status in('open','investigating','remediated','cleared')),
 root_cause text,
 corrective_action text,
 verification_note text,
 opened_at timestamptz not null default now(),
 opened_by uuid references public.admins(id) on delete set null,
 remediated_at timestamptz,
 remediated_by uuid references public.admins(id) on delete set null,
 cleared_at timestamptz,
 cleared_by uuid references public.admins(id) on delete set null,
 unique(award_space_id,incident_id)
);
create index if not exists election_pause_investigations_space_idx on public.election_pause_investigations(award_space_id,opened_at desc);
alter table public.election_pause_investigations enable row level security;


-- ========================================
-- phase39_election_resume_approval.sql
-- ========================================

-- Phase 39: multi-official election resumption approval
alter table public.award_spaces add column if not exists election_resume_approval_required integer not null default 2 check(election_resume_approval_required between 1 and 10);
create table if not exists public.election_resume_approvals(
 id uuid primary key default gen_random_uuid(),
 award_space_id uuid not null references public.award_spaces(id) on delete cascade,
 pause_incident_id uuid references public.election_incidents(id) on delete cascade,
 admin_id uuid not null references public.admins(id) on delete cascade,
 decision text not null check(decision in('approved','revoked')),
 note text,
 decided_at timestamptz not null default now(),
 unique(award_space_id,pause_incident_id,admin_id)
);
create index if not exists election_resume_approvals_space_idx on public.election_resume_approvals(award_space_id,pause_incident_id,decided_at);
alter table public.election_resume_approvals enable row level security;


-- ========================================
-- phase40_post_resumption_probation.sql
-- ========================================

-- Phase 40: post-resumption monitoring
alter table public.award_spaces add column if not exists election_probation_enabled boolean not null default true;
alter table public.award_spaces add column if not exists election_probation_minutes integer not null default 30 check(election_probation_minutes between 5 and 240);
alter table public.award_spaces add column if not exists election_probation_until timestamptz;
alter table public.award_spaces add column if not exists election_probation_started_at timestamptz;
alter table public.award_spaces add column if not exists election_probation_incident_id uuid references public.election_incidents(id) on delete set null;
create table if not exists public.election_probation_checks(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,incident_id uuid references public.election_incidents(id) on delete set null,status text not null check(status in('healthy','warning','critical')),metrics jsonb not null default '{}'::jsonb,findings jsonb not null default '[]'::jsonb,checked_at timestamptz not null default now());
create index if not exists election_probation_checks_space_idx on public.election_probation_checks(award_space_id,checked_at desc);
alter table public.election_probation_checks enable row level security;


-- ========================================
-- phase41_incident_escalation.sql
-- ========================================

-- Phase 41: election incident escalation and governance response levels
alter table public.election_incidents add column if not exists escalation_level integer not null default 1 check(escalation_level between 1 and 4);
alter table public.election_incidents add column if not exists escalated_at timestamptz;
alter table public.election_incidents add column if not exists escalation_reason text;
alter table public.election_incidents add column if not exists response_due_at timestamptz;
alter table public.election_incidents add column if not exists escalation_acknowledged_at timestamptz;
alter table public.election_incidents add column if not exists escalation_acknowledged_by uuid references public.admins(id) on delete set null;
create table if not exists public.election_incident_escalations(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,incident_id uuid not null references public.election_incidents(id) on delete cascade,from_level integer not null,to_level integer not null,reason text not null,source text not null check(source in('automatic','official')),escalated_by uuid references public.admins(id) on delete set null,created_at timestamptz not null default now());
create index if not exists election_incident_escalations_idx on public.election_incident_escalations(award_space_id,incident_id,created_at desc);
alter table public.election_incident_escalations enable row level security;


-- ========================================
-- phase42_incident_assignment.sql
-- ========================================

-- Phase 42: incident ownership and response-team workflow
alter table public.election_incidents add column if not exists assignment_note text;
alter table public.election_incidents add column if not exists assigned_at timestamptz;
alter table public.election_incidents add column if not exists assigned_by uuid references public.admins(id) on delete set null;
alter table public.election_incidents add column if not exists response_started_at timestamptz;
create table if not exists public.election_incident_assignments(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,incident_id uuid not null references public.election_incidents(id) on delete cascade,assignee_id uuid references public.admins(id) on delete set null,assigned_by uuid references public.admins(id) on delete set null,action text not null check(action in('assigned','reassigned','unassigned','accepted')),note text,created_at timestamptz not null default now());
create index if not exists election_incident_assignments_idx on public.election_incident_assignments(award_space_id,incident_id,created_at desc);
alter table public.election_incident_assignments enable row level security;


-- ========================================
-- phase43_incident_response_timeline.sql
-- ========================================

-- Phase 43: incident response notes, evidence references and action timeline
create table if not exists public.election_incident_timeline(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,incident_id uuid not null references public.election_incidents(id) on delete cascade,entry_type text not null check(entry_type in('note','evidence','action')),title text not null,body text not null,evidence_url text,evidence_label text,created_by uuid references public.admins(id) on delete set null,created_at timestamptz not null default now());
create index if not exists election_incident_timeline_idx on public.election_incident_timeline(award_space_id,incident_id,created_at desc);
alter table public.election_incident_timeline enable row level security;


-- ========================================
-- phase44_incident_resolution_approval.sql
-- ========================================

-- Phase 44: incident resolution proposal and independent closure approval
alter table public.election_incidents add column if not exists resolution_proposed_at timestamptz;
alter table public.election_incidents add column if not exists resolution_proposed_by uuid references public.admins(id) on delete set null;
alter table public.election_incidents add column if not exists resolution_proposal text;
alter table public.election_incidents add column if not exists closure_approved_at timestamptz;
alter table public.election_incidents add column if not exists closure_approved_by uuid references public.admins(id) on delete set null;
create table if not exists public.election_incident_resolution_approvals(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,incident_id uuid not null references public.election_incidents(id) on delete cascade,admin_id uuid not null references public.admins(id) on delete cascade,decision text not null check(decision in('approved','rejected','revoked')),note text,decided_at timestamptz not null default now(),unique(incident_id,admin_id));
create index if not exists election_incident_resolution_approvals_idx on public.election_incident_resolution_approvals(award_space_id,incident_id,decided_at);
alter table public.election_incident_resolution_approvals enable row level security;


-- ========================================
-- phase45_incident_postmortem.sql
-- ========================================

-- Phase 45: incident post-mortem and lessons-learned register
create table if not exists public.election_incident_postmortems(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,incident_id uuid not null unique references public.election_incidents(id) on delete cascade,root_cause text not null,impact_summary text not null,response_assessment text not null,lessons_learned text not null,preventive_actions text not null,owner_id uuid references public.admins(id) on delete set null,target_date date,status text not null default 'open' check(status in('open','in_progress','completed','accepted')),created_by uuid references public.admins(id) on delete set null,created_at timestamptz not null default now(),updated_at timestamptz not null default now(),completed_at timestamptz,accepted_at timestamptz,accepted_by uuid references public.admins(id) on delete set null);
create index if not exists election_incident_postmortems_space_idx on public.election_incident_postmortems(award_space_id,status,target_date);
alter table public.election_incident_postmortems enable row level security;


-- ========================================
-- phase46_preventive_actions.sql
-- ========================================

-- Phase 46: preventive action tracking and management follow-up
create table if not exists public.election_preventive_actions(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,postmortem_id uuid not null references public.election_incident_postmortems(id) on delete cascade,incident_id uuid not null references public.election_incidents(id) on delete cascade,title text not null,description text not null,owner_id uuid references public.admins(id) on delete set null,target_date date not null,priority text not null default 'medium' check(priority in('low','medium','high','critical')),status text not null default 'open' check(status in('open','in_progress','completed','verified')),completion_note text,completed_at timestamptz,completed_by uuid references public.admins(id) on delete set null,verification_note text,verified_at timestamptz,verified_by uuid references public.admins(id) on delete set null,created_by uuid references public.admins(id) on delete set null,created_at timestamptz not null default now(),updated_at timestamptz not null default now());
create index if not exists election_preventive_actions_followup_idx on public.election_preventive_actions(award_space_id,status,target_date,priority);
alter table public.election_preventive_actions enable row level security;


-- ========================================
-- phase47_preventive_action_escalation.sql
-- ========================================

-- Phase 47: preventive action overdue alerts and management escalation
alter table public.election_preventive_actions add column if not exists escalation_level integer not null default 0 check(escalation_level between 0 and 3);
alter table public.election_preventive_actions add column if not exists escalated_at timestamptz;
alter table public.election_preventive_actions add column if not exists last_overdue_alert_at timestamptz;
alter table public.election_preventive_actions add column if not exists management_acknowledged_at timestamptz;
alter table public.election_preventive_actions add column if not exists management_acknowledged_by uuid references public.admins(id) on delete set null;
create table if not exists public.election_preventive_action_escalations(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,action_id uuid not null references public.election_preventive_actions(id) on delete cascade,from_level integer not null,to_level integer not null,days_overdue integer not null,reason text not null,created_at timestamptz not null default now());
create index if not exists election_preventive_action_escalations_idx on public.election_preventive_action_escalations(award_space_id,action_id,created_at desc);
alter table public.election_preventive_action_escalations enable row level security;


-- ========================================
-- phase48_governance_risk_register.sql
-- ========================================

create table if not exists public.election_governance_risks(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,title text not null,description text not null,category text not null,likelihood integer not null check(likelihood between 1 and 5),impact integer not null check(impact between 1 and 5),risk_score integer not null check(risk_score between 1 and 25),mitigation text not null,owner_id uuid references public.admins(id) on delete set null,status text not null default 'open',review_interval_days integer not null default 30 check(review_interval_days between 1 and 365),next_review_date date not null,last_reviewed_at timestamptz,last_reviewed_by uuid references public.admins(id) on delete set null,created_by uuid references public.admins(id) on delete set null,created_at timestamptz not null default now(),updated_at timestamptz not null default now());
create index if not exists election_governance_risks_monitor_idx on public.election_governance_risks(award_space_id,status,next_review_date,risk_score desc);
create table if not exists public.election_governance_risk_reviews(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,risk_id uuid not null references public.election_governance_risks(id) on delete cascade,likelihood integer not null check(likelihood between 1 and 5),impact integer not null check(impact between 1 and 5),risk_score integer not null check(risk_score between 1 and 25),note text not null,reviewed_by uuid references public.admins(id) on delete set null,reviewed_at timestamptz not null default now());
create index if not exists election_governance_risk_reviews_idx on public.election_governance_risk_reviews(award_space_id,risk_id,reviewed_at desc);
alter table public.election_governance_risks enable row level security;
alter table public.election_governance_risk_reviews enable row level security;


-- ========================================
-- phase49_governance_report_signoff.sql
-- ========================================

create table if not exists public.election_governance_reports(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,report_hash text not null,report_snapshot jsonb not null,status text not null default 'draft' check(status in('draft','submitted','approved','distributed')),prepared_by uuid references public.admins(id) on delete set null,prepared_at timestamptz not null default now(),submitted_at timestamptz,approved_at timestamptz,approved_by uuid references public.admins(id) on delete set null,approval_note text,distributed_at timestamptz,distributed_by uuid references public.admins(id) on delete set null,unique(award_space_id,report_hash));
create table if not exists public.election_governance_report_signoffs(id uuid primary key default gen_random_uuid(),report_id uuid not null references public.election_governance_reports(id) on delete cascade,admin_id uuid not null references public.admins(id) on delete cascade,decision text not null check(decision in('approved','rejected')),note text,decided_at timestamptz not null default now(),unique(report_id,admin_id));
create table if not exists public.election_governance_report_distributions(id uuid primary key default gen_random_uuid(),report_id uuid not null references public.election_governance_reports(id) on delete cascade,recipient_name text not null,recipient_role text,recipient_email text,channel text not null default 'manual',distributed_by uuid references public.admins(id) on delete set null,distributed_at timestamptz not null default now());
create index if not exists election_governance_reports_space_idx on public.election_governance_reports(award_space_id,prepared_at desc);
create index if not exists election_governance_report_distributions_report_idx on public.election_governance_report_distributions(report_id,distributed_at desc);
alter table public.election_governance_reports enable row level security;
alter table public.election_governance_report_signoffs enable row level security;
alter table public.election_governance_report_distributions enable row level security;


-- ========================================
-- phase50_governance_reporting_cycle.sql
-- ========================================

alter table public.award_spaces add column if not exists governance_reporting_enabled boolean not null default true;
alter table public.award_spaces add column if not exists governance_reporting_frequency text not null default 'monthly' check(governance_reporting_frequency in('weekly','monthly','quarterly'));
alter table public.award_spaces add column if not exists governance_next_report_date date;
alter table public.election_governance_reports add column if not exists report_version integer;
alter table public.election_governance_reports add column if not exists reporting_period_start date;
alter table public.election_governance_reports add column if not exists reporting_period_end date;
alter table public.election_governance_reports add column if not exists supersedes_report_id uuid references public.election_governance_reports(id) on delete set null;
alter table public.election_governance_reports add column if not exists cycle_key text;
create unique index if not exists election_governance_report_version_idx on public.election_governance_reports(award_space_id,report_version) where report_version is not null;
create index if not exists election_governance_report_cycle_idx on public.election_governance_reports(award_space_id,cycle_key,report_version desc);


-- ========================================
-- phase51_governance_reporting_compliance.sql
-- ========================================

alter table public.award_spaces add column if not exists governance_report_due_alert_days integer not null default 3 check(governance_report_due_alert_days between 0 and 30);
alter table public.award_spaces add column if not exists governance_last_report_due_alert_at timestamptz;
create table if not exists public.election_governance_reporting_compliance(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,due_date date not null,frequency text not null,status text not null check(status in('upcoming','due','overdue','submitted','approved','distributed','missed')),report_id uuid references public.election_governance_reports(id) on delete set null,first_alerted_at timestamptz,last_checked_at timestamptz not null default now(),completed_at timestamptz,unique(award_space_id,due_date));
create index if not exists election_governance_reporting_compliance_idx on public.election_governance_reporting_compliance(award_space_id,due_date desc,status);
alter table public.election_governance_reporting_compliance enable row level security;


-- ========================================
-- phase52_governance_compliance_scorecard.sql
-- ========================================

create table if not exists public.election_governance_scorecards(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,score integer not null check(score between 0 and 100),risk_review_score integer not null,incident_response_score integer not null,preventive_action_score integer not null,reporting_score integer not null,accountability_score integer not null,metrics jsonb not null default '{}'::jsonb,calculated_at timestamptz not null default now());
create index if not exists election_governance_scorecards_idx on public.election_governance_scorecards(award_space_id,calculated_at desc);
alter table public.election_governance_scorecards enable row level security;


-- ========================================
-- phase53_governance_score_trends.sql
-- ========================================

alter table public.award_spaces add column if not exists governance_score_monitoring_enabled boolean not null default true;
alter table public.award_spaces add column if not exists governance_score_drop_alert_threshold integer not null default 10 check(governance_score_drop_alert_threshold between 1 and 50);
create table if not exists public.election_governance_improvement_actions(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,component text not null check(component in('risk_review','incident_response','preventive_action','reporting','accountability','overall')),title text not null,description text not null,baseline_score integer check(baseline_score between 0 and 100),target_score integer check(target_score between 0 and 100),owner_id uuid references public.admins(id) on delete set null,target_date date,status text not null default 'open' check(status in('open','in_progress','completed','verified')),created_by uuid references public.admins(id) on delete set null,created_at timestamptz not null default now(),completed_at timestamptz,verified_at timestamptz,verified_by uuid references public.admins(id) on delete set null);
create index if not exists election_governance_improvement_actions_idx on public.election_governance_improvement_actions(award_space_id,status,target_date);
alter table public.election_governance_improvement_actions enable row level security;


-- ========================================
-- phase54_governance_improvement_effectiveness.sql
-- ========================================

alter table public.election_governance_improvement_actions add column if not exists completion_note text;
alter table public.election_governance_improvement_actions add column if not exists completion_score integer check(completion_score between 0 and 100);
alter table public.election_governance_improvement_actions add column if not exists completed_by uuid references public.admins(id) on delete set null;
alter table public.election_governance_improvement_actions add column if not exists verification_score integer check(verification_score between 0 and 100);
alter table public.election_governance_improvement_actions add column if not exists verification_note text;
alter table public.election_governance_improvement_actions add column if not exists effectiveness text check(effectiveness in('effective','partially_effective','ineffective'));
alter table public.election_governance_improvement_actions add column if not exists follow_up_required boolean not null default false;
create table if not exists public.election_governance_improvement_reviews(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,improvement_action_id uuid not null references public.election_governance_improvement_actions(id) on delete cascade,review_type text not null check(review_type in('completion','effectiveness_verification')),score integer check(score between 0 and 100),effectiveness text check(effectiveness in('effective','partially_effective','ineffective')),note text not null,reviewed_by uuid references public.admins(id) on delete set null,reviewed_at timestamptz not null default now());
create index if not exists election_governance_improvement_reviews_idx on public.election_governance_improvement_reviews(award_space_id,improvement_action_id,reviewed_at desc);
alter table public.election_governance_improvement_reviews enable row level security;


-- ========================================
-- phase55_governance_assurance.sql
-- ========================================

create table if not exists public.election_governance_assurance_reviews(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,title text not null,scope text not null,review_period_start date,review_period_end date,assurance_level text not null default 'limited' check(assurance_level in('limited','reasonable')),status text not null default 'planned' check(status in('planned','in_review','completed','accepted')),lead_reviewer_id uuid references public.admins(id) on delete set null,independence_declaration text,overall_conclusion text,management_response text,target_completion_date date,started_at timestamptz,completed_at timestamptz,accepted_at timestamptz,accepted_by uuid references public.admins(id) on delete set null,created_by uuid references public.admins(id) on delete set null,created_at timestamptz not null default now());
create table if not exists public.election_governance_assurance_findings(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,assurance_review_id uuid not null references public.election_governance_assurance_reviews(id) on delete cascade,title text not null,description text not null,severity text not null check(severity in('low','medium','high','critical')),recommendation text not null,management_action text,owner_id uuid references public.admins(id) on delete set null,target_date date,status text not null default 'open' check(status in('open','in_progress','resolved','verified')),resolved_at timestamptz,verified_at timestamptz,verified_by uuid references public.admins(id) on delete set null,created_at timestamptz not null default now());
create index if not exists election_governance_assurance_reviews_idx on public.election_governance_assurance_reviews(award_space_id,status,created_at desc);
create index if not exists election_governance_assurance_findings_idx on public.election_governance_assurance_findings(award_space_id,status,severity,target_date);
alter table public.election_governance_assurance_reviews enable row level security;
alter table public.election_governance_assurance_findings enable row level security;


-- ========================================
-- phase56_assurance_finding_remediation.sql
-- ========================================

alter table public.election_governance_assurance_findings add column if not exists remediation_note text;
alter table public.election_governance_assurance_findings add column if not exists remediation_evidence text;
alter table public.election_governance_assurance_findings add column if not exists remediated_by uuid references public.admins(id) on delete set null;
alter table public.election_governance_assurance_findings add column if not exists verification_note text;
alter table public.election_governance_assurance_findings add column if not exists residual_risk text check(residual_risk in('low','medium','high','critical'));
create table if not exists public.election_governance_assurance_finding_reviews(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,finding_id uuid not null references public.election_governance_assurance_findings(id) on delete cascade,review_type text not null check(review_type in('remediation','verification','reopen')),note text not null,evidence_reference text,residual_risk text check(residual_risk in('low','medium','high','critical')),reviewed_by uuid references public.admins(id) on delete set null,reviewed_at timestamptz not null default now());
create index if not exists election_assurance_finding_reviews_idx on public.election_governance_assurance_finding_reviews(award_space_id,finding_id,reviewed_at desc);
alter table public.election_governance_assurance_finding_reviews enable row level security;


-- ========================================
-- phase57_assurance_executive_reporting.sql
-- ========================================

create table if not exists public.election_governance_assurance_snapshots(
id uuid primary key default gen_random_uuid(),
award_space_id uuid not null references public.award_spaces(id) on delete cascade,
total_reviews integer not null default 0,
active_reviews integer not null default 0,
total_findings integer not null default 0,
open_findings integer not null default 0,
high_critical_findings integer not null default 0,
verified_findings integer not null default 0,
overdue_findings integer not null default 0,
closure_rate integer not null default 100 check(closure_rate between 0 and 100),
snapshot_data jsonb not null default '{}'::jsonb,
created_by uuid references public.admins(id) on delete set null,
created_at timestamptz not null default now()
);
create index if not exists election_governance_assurance_snapshots_idx on public.election_governance_assurance_snapshots(award_space_id,created_at desc);
alter table public.election_governance_assurance_snapshots enable row level security;


-- ========================================
-- phase58_assurance_reporting_pack.sql
-- ========================================

create table if not exists public.election_governance_assurance_reports(
id uuid primary key default gen_random_uuid(),
award_space_id uuid not null references public.award_spaces(id) on delete cascade,
report_snapshot jsonb not null,
status text not null default 'submitted' check(status in('submitted','approved','distributed')),
prepared_by uuid references public.admins(id) on delete set null,
prepared_at timestamptz not null default now(),
approved_by uuid references public.admins(id) on delete set null,
approved_at timestamptz,
approval_note text,
distributed_at timestamptz
);
create table if not exists public.election_governance_assurance_report_distributions(
id uuid primary key default gen_random_uuid(),
report_id uuid not null references public.election_governance_assurance_reports(id) on delete cascade,
recipient_name text not null,
recipient_role text,
recipient_email text,
distributed_by uuid references public.admins(id) on delete set null,
distributed_at timestamptz not null default now()
);
create index if not exists election_assurance_reports_idx on public.election_governance_assurance_reports(award_space_id,prepared_at desc);
alter table public.election_governance_assurance_reports enable row level security;
alter table public.election_governance_assurance_report_distributions enable row level security;


-- ========================================
-- phase59_assurance_finding_escalation.sql
-- ========================================

alter table public.award_spaces add column if not exists assurance_finding_due_alert_days integer not null default 3 check(assurance_finding_due_alert_days between 0 and 30);
alter table public.election_governance_assurance_findings add column if not exists escalation_level integer not null default 0 check(escalation_level between 0 and 3);
alter table public.election_governance_assurance_findings add column if not exists escalated_at timestamptz;
alter table public.election_governance_assurance_findings add column if not exists escalation_acknowledged_at timestamptz;
alter table public.election_governance_assurance_findings add column if not exists escalation_acknowledged_by uuid references public.admins(id) on delete set null;
create table if not exists public.election_governance_assurance_finding_escalations(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,finding_id uuid not null references public.election_governance_assurance_findings(id) on delete cascade,escalation_level integer not null check(escalation_level between 1 and 3),days_overdue integer not null default 0,reason text not null,created_at timestamptz not null default now());
create index if not exists election_assurance_finding_escalations_idx on public.election_governance_assurance_finding_escalations(award_space_id,finding_id,created_at desc);
alter table public.election_governance_assurance_finding_escalations enable row level security;


-- ========================================
-- phase60_assurance_report_versioning.sql
-- ========================================

alter table public.award_spaces add column if not exists assurance_reporting_enabled boolean not null default true;
alter table public.award_spaces add column if not exists assurance_reporting_frequency text not null default 'quarterly' check(assurance_reporting_frequency in('monthly','quarterly','annual'));
alter table public.award_spaces add column if not exists assurance_next_report_date date;
alter table public.election_governance_assurance_reports add column if not exists report_version integer;
alter table public.election_governance_assurance_reports add column if not exists reporting_period_start date;
alter table public.election_governance_assurance_reports add column if not exists reporting_period_end date;
alter table public.election_governance_assurance_reports add column if not exists supersedes_report_id uuid references public.election_governance_assurance_reports(id) on delete set null;
create unique index if not exists election_assurance_report_version_idx on public.election_governance_assurance_reports(award_space_id,report_version) where report_version is not null;


-- ========================================
-- phase61_assurance_reporting_compliance.sql
-- ========================================

alter table public.award_spaces add column if not exists assurance_report_alert_days integer not null default 7 check(assurance_report_alert_days between 0 and 60);
create table if not exists public.election_governance_assurance_reporting_compliance(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,due_date date not null,status text not null default 'pending' check(status in('pending','due','overdue','submitted','approved','distributed')),report_id uuid references public.election_governance_assurance_reports(id) on delete set null,first_alerted_at timestamptz,last_alerted_at timestamptz,created_at timestamptz not null default now(),unique(award_space_id,due_date));
create index if not exists election_assurance_reporting_compliance_idx on public.election_governance_assurance_reporting_compliance(award_space_id,due_date,status);
alter table public.election_governance_assurance_reporting_compliance enable row level security;


-- ========================================
-- phase62_assurance_reporting_accountability.sql
-- ========================================

alter table public.election_governance_assurance_reporting_compliance add column if not exists owner_id uuid references public.admins(id) on delete set null;
alter table public.election_governance_assurance_reporting_compliance add column if not exists escalation_level integer not null default 0 check(escalation_level between 0 and 3);
alter table public.election_governance_assurance_reporting_compliance add column if not exists escalated_at timestamptz;
alter table public.election_governance_assurance_reporting_compliance add column if not exists escalation_acknowledged_at timestamptz;
alter table public.election_governance_assurance_reporting_compliance add column if not exists escalation_acknowledged_by uuid references public.admins(id) on delete set null;
create table if not exists public.election_governance_assurance_reporting_escalations(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,compliance_id uuid not null references public.election_governance_assurance_reporting_compliance(id) on delete cascade,escalation_level integer not null check(escalation_level between 1 and 3),days_overdue integer not null,created_at timestamptz not null default now());
create index if not exists assurance_reporting_escalations_idx on public.election_governance_assurance_reporting_escalations(award_space_id,created_at desc);
alter table public.election_governance_assurance_reporting_escalations enable row level security;


-- ========================================
-- phase63_assurance_reporting_metrics.sql
-- ========================================

create table if not exists public.election_governance_assurance_reporting_metrics(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,report_id uuid references public.election_governance_assurance_reports(id) on delete set null,report_version integer,open_findings integer not null default 0,high_critical_findings integer not null default 0,overdue_findings integer not null default 0,verified_findings integer not null default 0,closure_rate integer not null default 0 check(closure_rate between 0 and 100),active_reviews integer not null default 0,reporting_status text,recorded_at timestamptz not null default now());
create index if not exists assurance_reporting_metrics_idx on public.election_governance_assurance_reporting_metrics(award_space_id,recorded_at desc);
alter table public.election_governance_assurance_reporting_metrics enable row level security;


-- ========================================
-- phase64_assurance_management_attestation.sql
-- ========================================

create table if not exists public.election_governance_assurance_attestations(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,report_id uuid not null references public.election_governance_assurance_reports(id) on delete cascade,attestation_type text not null check(attestation_type in('management','oversight')),statement text not null,status text not null default 'attested' check(status in('attested','withdrawn')),attested_by uuid not null references public.admins(id),attested_at timestamptz not null default now(),withdrawn_at timestamptz,withdrawal_reason text,unique(report_id,attestation_type,attested_by));
create index if not exists assurance_attestations_idx on public.election_governance_assurance_attestations(award_space_id,report_id,attested_at desc);
alter table public.election_governance_assurance_attestations enable row level security;


-- ========================================
-- phase65_assurance_cycle_closure.sql
-- ========================================

alter table public.election_governance_assurance_reports add column if not exists cycle_closed_at timestamptz;
alter table public.election_governance_assurance_reports add column if not exists cycle_closed_by uuid references public.admins(id) on delete set null;
alter table public.election_governance_assurance_reports add column if not exists cycle_closure_note text;
create table if not exists public.election_governance_assurance_cycle_closures(id uuid primary key default gen_random_uuid(),award_space_id uuid not null references public.award_spaces(id) on delete cascade,report_id uuid not null unique references public.election_governance_assurance_reports(id) on delete cascade,closure_note text not null,next_report_date date,closed_by uuid not null references public.admins(id),closed_at timestamptz not null default now());
create index if not exists assurance_cycle_closures_idx on public.election_governance_assurance_cycle_closures(award_space_id,closed_at desc);
alter table public.election_governance_assurance_cycle_closures enable row level security;
ROLLBACK;