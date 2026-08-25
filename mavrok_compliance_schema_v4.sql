-- Mavrok Strategic Advisors - Compliance Portal Database Schema v4
-- Portal model: Administrator Portal, Client Portal, Employee Portal
-- Application stack: React frontend + Node.js API + PostgreSQL 15+
-- Auth: custom, owned by the Node.js API (bcrypt password hashes + JWT sessions) — no third-party auth provider
-- Circular intake: both automated ingestion and manual entry
-- Design goals:
--   * Multi-tenant firms
--   * One user identity can access multiple firms
--   * Portals are chosen at login and are visibility-gated per user (default-deny)
--   * Administrator Portal sees and edits every client firm
--   * Client Portal: a client head appoints people from their own org to sections and makes them section heads
--   * Employee Portal: an employee only sees what their section head assigned them
--   * Circular -> applicability -> deadline -> task workflow
--   * Immutable audit trail
--   * Storage metadata only; file bytes belong in object storage (S3-compatible)
--
-- v4 additions (from a gap check against the live product screens):
--   * Self-service firm signup gets a pending_verify status before an administrator approves it
--   * Firm-level licence renewals (fixed-term expiry or perpetual + recurring fee) are now tracked
--   * A shared entity-type taxonomy backs the "intermediary category" dropdown (signup, lead form, applicability)
--   * Tasks carry a progress_percent independent of their status
--   * Task-level extension requests get their own request/approve workflow
--   * Circulars can be personally saved and forwarded to a colleague, separate from firm-wide relevance review
--   * AI-generated circular interpretations are now persisted (versioned, so "not generated yet" is representable)
--   * circular_type recognises consultation papers; deadlines carry a deadline_kind (compliance/comment_period/renewal/other)

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ============================================================
-- 1. CORE TENANCY AND IDENTITIES
-- ============================================================

CREATE TABLE firms (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    parent_firm_id      uuid REFERENCES firms(id) ON DELETE SET NULL,
    name                text NOT NULL,
    legal_name          text,
    slug                text NOT NULL UNIQUE,
    firm_type           text NOT NULL DEFAULT 'client'
                        CHECK (firm_type IN ('internal','client','partner')),
    registration_no     text,
    country_code        char(2),
    state_region        text,
    timezone            text NOT NULL DEFAULT 'UTC',
    -- 'pending_verify' = came through self-service signup and is awaiting an
    -- administrator's approval on the Onboarding desk; not yet a working firm.
    status              text NOT NULL DEFAULT 'active'
                        CHECK (status IN ('pending_verify','active','suspended','archived')),
    metadata            jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    archived_at         timestamptz
);

CREATE INDEX firms_parent_idx ON firms(parent_firm_id);
CREATE INDEX firms_status_idx ON firms(status);

-- ============================================================
-- 1B. ENTITY TYPE TAXONOMY
-- ============================================================

-- The "intermediary category" a firm operates as — the same dropdown reused on
-- the public contact form, self-service signup, and (via criteria->>'entity_type_codes'
-- in circular_applicability_rules) circular applicability matching.
CREATE TABLE entity_types (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code                text NOT NULL UNIQUE,
    name                text NOT NULL,
    description         text,
    sort_order          integer NOT NULL DEFAULT 100,
    is_active           boolean NOT NULL DEFAULT true,
    created_at          timestamptz NOT NULL DEFAULT now()
);

INSERT INTO entity_types (code, name, sort_order) VALUES
('aif',          'Alternative Investment Funds', 10),
('pms',          'Portfolio Managers', 20),
('ia',           'Investment Advisers', 30),
('ra',           'Research Analysts', 40),
('stock_broker', 'Stock Brokers / Trading Members', 50),
('cmi',          'GIFT City / IFSC Capital Market Intermediaries', 60),
('advisor',      'Mavrok Advisory (internal)', 70),
('other',        'Other', 100)
ON CONFLICT (code) DO NOTHING;

-- One login identity. A user's password lives here; the Node.js API is the only
-- thing that ever reads/writes password_hash, and it always hashes with bcrypt/argon2
-- before it reaches this table.
CREATE TABLE users (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    email               text NOT NULL,
    password_hash       text NOT NULL,
    full_name           text NOT NULL,
    phone               text,
    status              text NOT NULL DEFAULT 'invited'
                        CHECK (status IN ('invited','active','locked','disabled')),
    email_verified_at   timestamptz,
    mfa_enabled         boolean NOT NULL DEFAULT false,
    mfa_secret          text,
    failed_login_count  integer NOT NULL DEFAULT 0,
    locked_until        timestamptz,
    last_login_at       timestamptz,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX users_email_lower_uq ON users(lower(email));
CREATE INDEX users_status_idx ON users(status);

-- One row per issued refresh token, so the API can rotate and revoke sessions
-- (sign-out, sign-out-everywhere, stolen-token response) instead of trusting JWTs blindly.
CREATE TABLE user_sessions (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id             uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    refresh_token_hash  text NOT NULL UNIQUE,
    user_agent          text,
    ip_address          inet,
    created_at          timestamptz NOT NULL DEFAULT now(),
    expires_at          timestamptz NOT NULL,
    revoked_at          timestamptz
);

CREATE INDEX user_sessions_user_idx ON user_sessions(user_id, revoked_at, expires_at);

-- Short-lived codes for the flows that need one: verifying an email, a passwordless
-- login OTP, or a "forgot password" reset. One table, distinguished by purpose,
-- instead of three near-identical ones.
CREATE TABLE verification_codes (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id             uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    purpose             text NOT NULL
                        CHECK (purpose IN ('email_verify','login_otp','password_reset')),
    code_hash           text NOT NULL,
    expires_at          timestamptz NOT NULL,
    consumed_at         timestamptz,
    attempt_count        integer NOT NULL DEFAULT 0,
    created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX verification_codes_user_idx ON verification_codes(user_id, purpose, consumed_at);

-- Platform roles are deliberately separate from firm roles.
-- An Administrator is a Mavrok/platform-level user who can work across every client firm.
CREATE TABLE platform_roles (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code                text NOT NULL UNIQUE,
    name                text NOT NULL,
    description         text,
    created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE user_platform_roles (
    user_id             uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    platform_role_id    uuid NOT NULL REFERENCES platform_roles(id) ON DELETE CASCADE,
    assigned_by_user_id uuid REFERENCES users(id) ON DELETE SET NULL,
    assigned_at         timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (user_id, platform_role_id)
);

CREATE TABLE firm_memberships (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    firm_id             uuid NOT NULL REFERENCES firms(id) ON DELETE CASCADE,
    user_id             uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    job_title           text,
    status              text NOT NULL DEFAULT 'active'
                        CHECK (status IN ('invited','active','suspended','removed')),
    invited_by_user_id  uuid REFERENCES users(id) ON DELETE SET NULL,
    joined_at           timestamptz,
    removed_at          timestamptz,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    UNIQUE (firm_id, user_id)
);

CREATE INDEX firm_memberships_user_idx ON firm_memberships(user_id, status);
CREATE INDEX firm_memberships_firm_idx ON firm_memberships(firm_id, status);

-- Added now that `users` exists, so this FK is valid. Set when an administrator
-- approves a self-registered firm and moves it out of 'pending_verify'.
ALTER TABLE firms ADD COLUMN verified_at timestamptz;
ALTER TABLE firms ADD COLUMN verified_by_user_id uuid REFERENCES users(id) ON DELETE SET NULL;

-- ============================================================
-- 2. ROLES, PERMISSIONS, AND PORTAL VISIBILITY
-- ============================================================

CREATE TABLE roles (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    -- NULL = reusable system role template. Non-NULL = custom role owned by a firm.
    firm_id             uuid REFERENCES firms(id) ON DELETE CASCADE,
    code                text NOT NULL,
    name                text NOT NULL,
    description         text,
    is_system           boolean NOT NULL DEFAULT false,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX roles_global_code_uq ON roles(code) WHERE firm_id IS NULL;
CREATE UNIQUE INDEX roles_firm_code_uq ON roles(firm_id, code) WHERE firm_id IS NOT NULL;

CREATE TABLE membership_roles (
    membership_id       uuid NOT NULL REFERENCES firm_memberships(id) ON DELETE CASCADE,
    role_id             uuid NOT NULL REFERENCES roles(id) ON DELETE CASCADE,
    assigned_by_user_id uuid REFERENCES users(id) ON DELETE SET NULL,
    assigned_at         timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (membership_id, role_id)
);

CREATE TABLE permissions (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code                text NOT NULL UNIQUE,
    name                text NOT NULL,
    description         text,
    created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE role_permissions (
    role_id             uuid NOT NULL REFERENCES roles(id) ON DELETE CASCADE,
    permission_id       uuid NOT NULL REFERENCES permissions(id) ON DELETE CASCADE,
    PRIMARY KEY (role_id, permission_id)
);

CREATE TABLE portals (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code                text NOT NULL UNIQUE,
    name                text NOT NULL,
    route               text NOT NULL,
    portal_scope        text NOT NULL DEFAULT 'firm'
                        CHECK (portal_scope IN ('platform','firm')),
    description         text,
    is_active           boolean NOT NULL DEFAULT true,
    sort_order          integer NOT NULL DEFAULT 100,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

-- Firm-level module entitlement. If no active row exists, the portal is hidden
-- for that firm no matter what any role grants.
CREATE TABLE firm_portal_entitlements (
    firm_id             uuid NOT NULL REFERENCES firms(id) ON DELETE CASCADE,
    portal_id           uuid NOT NULL REFERENCES portals(id) ON DELETE CASCADE,
    enabled             boolean NOT NULL DEFAULT true,
    starts_at           timestamptz,
    ends_at             timestamptz,
    granted_by_user_id  uuid REFERENCES users(id) ON DELETE SET NULL,
    created_at          timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (firm_id, portal_id)
);

-- Role-level visibility inside an entitled firm.
CREATE TABLE role_portal_access (
    role_id             uuid NOT NULL REFERENCES roles(id) ON DELETE CASCADE,
    portal_id           uuid NOT NULL REFERENCES portals(id) ON DELETE CASCADE,
    can_view            boolean NOT NULL DEFAULT true,
    PRIMARY KEY (role_id, portal_id)
);

CREATE TABLE platform_role_portal_access (
    platform_role_id    uuid NOT NULL REFERENCES platform_roles(id) ON DELETE CASCADE,
    portal_id           uuid NOT NULL REFERENCES portals(id) ON DELETE CASCADE,
    can_view            boolean NOT NULL DEFAULT true,
    PRIMARY KEY (platform_role_id, portal_id)
);

-- Exceptional per-user override. Explicit DENY wins over every firm-role grant.
-- This is mainly for temporary exceptions; normal access should come from roles.
CREATE TABLE user_portal_overrides (
    membership_id       uuid NOT NULL REFERENCES firm_memberships(id) ON DELETE CASCADE,
    portal_id           uuid NOT NULL REFERENCES portals(id) ON DELETE CASCADE,
    decision            text NOT NULL CHECK (decision IN ('allow','deny')),
    reason              text,
    expires_at          timestamptz,
    granted_by_user_id  uuid REFERENCES users(id) ON DELETE SET NULL,
    created_at          timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (membership_id, portal_id)
);

-- ============================================================
-- 2B. CLIENT SECTIONS / DEPARTMENTS
-- ============================================================

-- A client can divide compliance work by section, e.g. Finance, HR, Legal, Secretarial.
CREATE TABLE sections (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    firm_id             uuid NOT NULL REFERENCES firms(id) ON DELETE CASCADE,
    parent_section_id   uuid REFERENCES sections(id) ON DELETE SET NULL,
    code                text,
    name                text NOT NULL,
    description         text,
    status              text NOT NULL DEFAULT 'active'
                        CHECK (status IN ('active','inactive','archived')),
    created_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX sections_firm_name_uq ON sections(firm_id, lower(name)) WHERE status <> 'archived';
CREATE INDEX sections_firm_idx ON sections(firm_id, status);

-- A person can belong to many sections. section_role='head' means the client owner
-- appointed them to manage that section (assign employees, create tasks in it).
CREATE TABLE section_members (
    section_id          uuid NOT NULL REFERENCES sections(id) ON DELETE CASCADE,
    membership_id       uuid NOT NULL REFERENCES firm_memberships(id) ON DELETE CASCADE,
    section_role        text NOT NULL DEFAULT 'member'
                        CHECK (section_role IN ('head','member')),
    assigned_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    assigned_at         timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (section_id, membership_id)
);

CREATE INDEX section_members_membership_idx ON section_members(membership_id, section_role);

-- ============================================================
-- 3. REGULATORY PROFILE AND CIRCULARS
-- ============================================================

CREATE TABLE regulators (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code                text NOT NULL UNIQUE,
    name                text NOT NULL,
    country_code        char(2),
    jurisdiction        text,
    website_url         text,
    is_active           boolean NOT NULL DEFAULT true,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

-- Describes why/how a firm is regulated; one firm may have many profiles —
-- e.g. one for its SEBI AIF registration and a separate one for an IFSCA CMI licence.
-- This is also where each registration's renewal is tracked (see the view below).
CREATE TABLE firm_regulatory_profiles (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    firm_id             uuid NOT NULL REFERENCES firms(id) ON DELETE CASCADE,
    regulator_id        uuid REFERENCES regulators(id) ON DELETE SET NULL,
    -- Broad category (drives the shared dropdown); profile_type/licence_category
    -- remain free text for finer-grained sub-classification (e.g. "Category II AIF").
    entity_type_id      uuid REFERENCES entity_types(id) ON DELETE SET NULL,
    profile_type        text,
    licence_category    text,
    -- The structured SEBI/IFSCA registration number, e.g. INP000001234, INA000004444.
    licence_no          text,
    jurisdiction        text,
    industry_code       text,
    -- 'fixed_term' registrations expire on valid_until and must be formally renewed.
    -- 'perpetual' registrations never expire but need a recurring fee to stay active.
    registration_kind   text NOT NULL DEFAULT 'fixed_term'
                        CHECK (registration_kind IN ('fixed_term','perpetual')),
    valid_until         date,
    next_fee_due_at     date,
    attributes          jsonb NOT NULL DEFAULT '{}'::jsonb,
    is_active           boolean NOT NULL DEFAULT true,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX firm_reg_profiles_firm_idx ON firm_regulatory_profiles(firm_id, is_active);
CREATE INDEX firm_reg_profiles_regulator_idx ON firm_regulatory_profiles(regulator_id, is_active);
CREATE INDEX firm_reg_profiles_renewal_idx ON firm_regulatory_profiles(valid_until) WHERE registration_kind = 'fixed_term';
CREATE INDEX firm_reg_profiles_fee_idx ON firm_regulatory_profiles(next_fee_due_at) WHERE registration_kind = 'perpetual';

-- UI-friendly renewal state, computed the same way deadline_dashboard computes due_state:
-- fixed-term registrations watch valid_until, perpetual ones watch next_fee_due_at.
CREATE OR REPLACE VIEW firm_renewal_dashboard AS
SELECT
    frp.*,
    f.name AS firm_name,
    CASE frp.registration_kind
        WHEN 'fixed_term' THEN frp.valid_until
        WHEN 'perpetual' THEN frp.next_fee_due_at
    END AS renewal_due_on,
    CASE
        WHEN frp.registration_kind = 'fixed_term' AND frp.valid_until IS NOT NULL THEN
            CASE
                WHEN frp.valid_until < current_date THEN 'overdue'
                WHEN frp.valid_until <= current_date + 30 THEN 'due_soon'
                ELSE 'current'
            END
        WHEN frp.registration_kind = 'perpetual' AND frp.next_fee_due_at IS NOT NULL THEN
            CASE
                WHEN frp.next_fee_due_at < current_date THEN 'overdue'
                WHEN frp.next_fee_due_at <= current_date + 30 THEN 'due_soon'
                ELSE 'current'
            END
        ELSE 'unknown'
    END AS renewal_state
FROM firm_regulatory_profiles frp
JOIN firms f ON f.id = frp.firm_id
WHERE frp.is_active = true;

CREATE TABLE files (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    -- NULL means platform/global file (e.g. an official circular PDF).
    firm_id             uuid REFERENCES firms(id) ON DELETE CASCADE,
    storage_provider    text NOT NULL DEFAULT 's3',
    storage_key         text NOT NULL UNIQUE,
    original_name       text NOT NULL,
    mime_type           text,
    byte_size           bigint CHECK (byte_size IS NULL OR byte_size >= 0),
    checksum_sha256     text,
    uploaded_by_user_id uuid REFERENCES users(id) ON DELETE SET NULL,
    created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX files_firm_idx ON files(firm_id, created_at DESC);
CREATE INDEX files_checksum_idx ON files(checksum_sha256);

-- Sources can be polled automatically (scheduled scraper/API job), while manual
-- entry remains available to administrators for anything a source job misses.
CREATE TABLE circular_sources (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    regulator_id        uuid REFERENCES regulators(id) ON DELETE SET NULL,
    name                text NOT NULL,
    source_type         text NOT NULL
                        CHECK (source_type IN ('website','api','rss','email','manual','other')),
    base_url            text,
    config              jsonb NOT NULL DEFAULT '{}'::jsonb,
    is_active           boolean NOT NULL DEFAULT true,
    last_checked_at     timestamptz,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE circular_ingestion_runs (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    source_id           uuid NOT NULL REFERENCES circular_sources(id) ON DELETE CASCADE,
    run_type            text NOT NULL DEFAULT 'scheduled'
                        CHECK (run_type IN ('scheduled','manual')),
    status              text NOT NULL DEFAULT 'running'
                        CHECK (status IN ('running','succeeded','partial','failed')),
    items_found         integer NOT NULL DEFAULT 0,
    items_created       integer NOT NULL DEFAULT 0,
    items_updated       integer NOT NULL DEFAULT 0,
    error_message       text,
    started_at          timestamptz NOT NULL DEFAULT now(),
    finished_at         timestamptz
);

CREATE TABLE circulars (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    regulator_id        uuid NOT NULL REFERENCES regulators(id) ON DELETE RESTRICT,
    circular_number     text,
    title               text NOT NULL,
    summary             text,
    circular_type       text NOT NULL DEFAULT 'circular'
                        CHECK (circular_type IN ('circular','notification','order','guideline','master_circular','press_release','consultation_paper','other')),
    issue_date          date NOT NULL,
    effective_date      date,
    source_url          text NOT NULL,
    source_id            uuid REFERENCES circular_sources(id) ON DELETE SET NULL,
    -- 'automatic' = created by an ingestion run; 'manual' = typed in by an administrator;
    -- 'import' = bulk-loaded (e.g. a spreadsheet backfill).
    intake_method       text NOT NULL DEFAULT 'manual'
                        CHECK (intake_method IN ('manual','automatic','import')),
    external_source_key text,
    status              text NOT NULL DEFAULT 'active'
                        CHECK (status IN ('draft','active','superseded','withdrawn','archived')),
    impact_level        text NOT NULL DEFAULT 'medium'
                        CHECK (impact_level IN ('low','medium','high','critical')),
    applicability_text  text,
    metadata            jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_by_user_id  uuid REFERENCES users(id) ON DELETE SET NULL,
    published_at        timestamptz,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX circular_number_issue_uq
    ON circulars(regulator_id, circular_number, issue_date)
    WHERE circular_number IS NOT NULL;
CREATE INDEX circulars_regulator_date_idx ON circulars(regulator_id, issue_date DESC);
CREATE INDEX circulars_status_date_idx ON circulars(status, issue_date DESC);
CREATE INDEX circulars_effective_date_idx ON circulars(effective_date);
CREATE UNIQUE INDEX circulars_source_external_uq ON circulars(source_id, external_source_key) WHERE external_source_key IS NOT NULL;

-- Immutable snapshots of the circular as source content changes or is re-processed.
CREATE TABLE circular_versions (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    circular_id         uuid NOT NULL REFERENCES circulars(id) ON DELETE CASCADE,
    version_no          integer NOT NULL CHECK (version_no > 0),
    title               text NOT NULL,
    summary             text,
    extracted_text      text,
    source_url          text NOT NULL,
    source_hash         text,
    captured_at         timestamptz NOT NULL DEFAULT now(),
    created_by_user_id  uuid REFERENCES users(id) ON DELETE SET NULL,
    UNIQUE (circular_id, version_no)
);

CREATE INDEX circular_versions_circular_idx ON circular_versions(circular_id, version_no DESC);

-- AI-generated plain-English breakdown of a circular. Kept versioned (like
-- circular_versions) rather than a single column, so re-running the interpreter
-- doesn't destroy the previous read, and "no rows yet" cleanly means "not generated".
CREATE TABLE circular_interpretations (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    circular_id         uuid NOT NULL REFERENCES circulars(id) ON DELETE CASCADE,
    version_no          integer NOT NULL DEFAULT 1 CHECK (version_no > 0),
    summary             text NOT NULL,
    key_highlights      jsonb NOT NULL DEFAULT '[]'::jsonb,
    model_name          text,
    generated_at        timestamptz NOT NULL DEFAULT now(),
    generated_by_user_id uuid REFERENCES users(id) ON DELETE SET NULL,
    UNIQUE (circular_id, version_no)
);

CREATE INDEX circular_interpretations_circular_idx ON circular_interpretations(circular_id, version_no DESC);

-- The one interpretation the UI actually shows per circular — latest version only.
CREATE OR REPLACE VIEW circular_current_interpretations AS
SELECT DISTINCT ON (circular_id) *
FROM circular_interpretations
ORDER BY circular_id, version_no DESC;

CREATE TABLE circular_files (
    circular_id         uuid NOT NULL REFERENCES circulars(id) ON DELETE CASCADE,
    file_id             uuid NOT NULL REFERENCES files(id) ON DELETE CASCADE,
    file_role           text NOT NULL DEFAULT 'source'
                        CHECK (file_role IN ('source','annexure','working_copy','other')),
    PRIMARY KEY (circular_id, file_id)
);

-- Regulatory lineage: a circular can amend, clarify, supersede, or reference another.
CREATE TABLE circular_relations (
    source_circular_id  uuid NOT NULL REFERENCES circulars(id) ON DELETE CASCADE,
    target_circular_id  uuid NOT NULL REFERENCES circulars(id) ON DELETE CASCADE,
    relation_type       text NOT NULL
                        CHECK (relation_type IN ('amends','supersedes','clarifies','references','withdraws','replaces')),
    notes               text,
    created_at          timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (source_circular_id, target_circular_id, relation_type),
    CHECK (source_circular_id <> target_circular_id)
);

CREATE TABLE tags (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    name                text NOT NULL,
    category            text,
    created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE UNIQUE INDEX tags_name_lower_uq ON tags(lower(name));

CREATE TABLE circular_tags (
    circular_id         uuid NOT NULL REFERENCES circulars(id) ON DELETE CASCADE,
    tag_id              uuid NOT NULL REFERENCES tags(id) ON DELETE CASCADE,
    PRIMARY KEY (circular_id, tag_id)
);

-- Machine-readable rules used to determine whether a circular may apply to a firm.
-- Example criteria JSON: {"country":"IN","firm_types":["client"],"licences":["IA"]}
CREATE TABLE circular_applicability_rules (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    circular_id         uuid NOT NULL REFERENCES circulars(id) ON DELETE CASCADE,
    priority            integer NOT NULL DEFAULT 100,
    decision            text NOT NULL DEFAULT 'include'
                        CHECK (decision IN ('include','exclude')),
    criteria            jsonb NOT NULL DEFAULT '{}'::jsonb,
    explanation         text,
    is_active           boolean NOT NULL DEFAULT true,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX circular_app_rules_idx ON circular_applicability_rules(circular_id, is_active, priority);
CREATE INDEX circular_app_rules_criteria_gin ON circular_applicability_rules USING gin(criteria);

-- Per-firm review state for a global circular.
CREATE TABLE firm_circulars (
    firm_id                 uuid NOT NULL REFERENCES firms(id) ON DELETE CASCADE,
    circular_id             uuid NOT NULL REFERENCES circulars(id) ON DELETE CASCADE,
    relevance_status        text NOT NULL DEFAULT 'unreviewed'
                            CHECK (relevance_status IN ('unreviewed','applicable','not_applicable','monitor','closed')),
    match_source            text NOT NULL DEFAULT 'manual'
                            CHECK (match_source IN ('manual','rule','import','advisor')),
    match_score             numeric(5,2) CHECK (match_score IS NULL OR (match_score >= 0 AND match_score <= 100)),
    relevance_reason        text,
    owner_membership_id     uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    reviewed_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    reviewed_at             timestamptz,
    acknowledged_at         timestamptz,
    created_at              timestamptz NOT NULL DEFAULT now(),
    updated_at              timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (firm_id, circular_id)
);

CREATE INDEX firm_circulars_queue_idx ON firm_circulars(firm_id, relevance_status, updated_at DESC);

-- Personal bookmark, independent of firm_circulars' firm-wide relevance review —
-- "I want to find this again," not "this applies to us."
CREATE TABLE saved_circulars (
    membership_id       uuid NOT NULL REFERENCES firm_memberships(id) ON DELETE CASCADE,
    circular_id         uuid NOT NULL REFERENCES circulars(id) ON DELETE CASCADE,
    created_at          timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (membership_id, circular_id)
);

CREATE INDEX saved_circulars_membership_idx ON saved_circulars(membership_id, created_at DESC);

-- "Forward this to a colleague" without creating a task — a nudge, not an assignment.
CREATE TABLE circular_forwards (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    circular_id         uuid NOT NULL REFERENCES circulars(id) ON DELETE CASCADE,
    firm_id             uuid NOT NULL REFERENCES firms(id) ON DELETE CASCADE,
    forwarded_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    forwarded_to_membership_id uuid NOT NULL REFERENCES firm_memberships(id) ON DELETE CASCADE,
    note                text,
    read_at             timestamptz,
    created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX circular_forwards_recipient_idx ON circular_forwards(forwarded_to_membership_id, read_at, created_at DESC);

-- ============================================================
-- 4. FIRM EVENTS, DEADLINE RULES, AND DEADLINE INSTANCES
-- ============================================================

-- Used when a deadline is relative to a firm event, e.g. "30 days after AGM".
CREATE TABLE firm_events (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    firm_id             uuid NOT NULL REFERENCES firms(id) ON DELETE CASCADE,
    event_type          text NOT NULL,
    title               text NOT NULL,
    occurred_at         timestamptz NOT NULL,
    source              text,
    metadata            jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX firm_events_firm_date_idx ON firm_events(firm_id, occurred_at DESC);
CREATE INDEX firm_events_type_idx ON firm_events(firm_id, event_type, occurred_at DESC);

-- Regulatory rule/template that can generate concrete deadlines for firms.
CREATE TABLE deadline_rules (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code                text NOT NULL UNIQUE,
    regulator_id        uuid REFERENCES regulators(id) ON DELETE SET NULL,
    circular_id         uuid REFERENCES circulars(id) ON DELETE SET NULL,
    title               text NOT NULL,
    description         text,
    rule_kind           text NOT NULL
                        CHECK (rule_kind IN ('fixed','recurring','relative_event','manual')),
    recurrence_rrule    text,
    anchor_event_type   text,
    offset_days         integer,
    fixed_month         smallint CHECK (fixed_month IS NULL OR fixed_month BETWEEN 1 AND 12),
    fixed_day           smallint CHECK (fixed_day IS NULL OR fixed_day BETWEEN 1 AND 31),
    business_day_policy text NOT NULL DEFAULT 'none'
                        CHECK (business_day_policy IN ('none','previous_business_day','next_business_day')),
    applicability       jsonb NOT NULL DEFAULT '{}'::jsonb,
    is_active           boolean NOT NULL DEFAULT true,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX deadline_rules_regulator_idx ON deadline_rules(regulator_id, is_active);
CREATE INDEX deadline_rules_applicability_gin ON deadline_rules USING gin(applicability);

-- Actual firm-specific obligation occurrence for a period/year/event.
CREATE TABLE deadlines (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    firm_id             uuid NOT NULL REFERENCES firms(id) ON DELETE CASCADE,
    section_id          uuid REFERENCES sections(id) ON DELETE SET NULL,
    deadline_rule_id    uuid REFERENCES deadline_rules(id) ON DELETE SET NULL,
    circular_id         uuid REFERENCES circulars(id) ON DELETE SET NULL,
    source_event_id     uuid REFERENCES firm_events(id) ON DELETE SET NULL,
    title               text NOT NULL,
    description         text,
    -- Distinguishes an ordinary compliance filing from a consultation paper's
    -- comment-period deadline or a firm's own registration renewal.
    deadline_kind       text NOT NULL DEFAULT 'compliance'
                        CHECK (deadline_kind IN ('compliance','comment_period','renewal','other')),
    period_start        date,
    period_end          date,
    original_due_at     timestamptz NOT NULL,
    due_at              timestamptz NOT NULL,
    status              text NOT NULL DEFAULT 'open'
                        CHECK (status IN ('open','completed','waived','not_applicable')),
    severity            text NOT NULL DEFAULT 'medium'
                        CHECK (severity IN ('low','medium','high','critical')),
    assigned_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    completed_at        timestamptz,
    completed_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    created_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    metadata            jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now(),
    CHECK (period_end IS NULL OR period_start IS NULL OR period_end >= period_start)
);

CREATE INDEX deadlines_firm_due_idx ON deadlines(firm_id, due_at, status);
CREATE INDEX deadlines_rule_idx ON deadlines(deadline_rule_id, due_at);
CREATE INDEX deadlines_circular_idx ON deadlines(circular_id);
CREATE UNIQUE INDEX deadlines_rule_period_uq
    ON deadlines(firm_id, deadline_rule_id, period_start, period_end)
    WHERE deadline_rule_id IS NOT NULL;

-- UI-friendly due state is derived so it never becomes stale in storage.
CREATE OR REPLACE VIEW deadline_dashboard AS
SELECT
    d.*,
    CASE
        WHEN d.status <> 'open' THEN d.status
        WHEN d.due_at < now() THEN 'overdue'
        WHEN d.due_at <= now() + interval '7 days' THEN 'due_soon'
        ELSE 'upcoming'
    END AS due_state
FROM deadlines d;

-- Every extension/correction is preserved; original_due_at never gets overwritten.
CREATE TABLE deadline_adjustments (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    deadline_id         uuid NOT NULL REFERENCES deadlines(id) ON DELETE CASCADE,
    circular_id         uuid REFERENCES circulars(id) ON DELETE SET NULL,
    adjustment_type     text NOT NULL
                        CHECK (adjustment_type IN ('extension','correction','firm_override','waiver','other')),
    old_due_at          timestamptz NOT NULL,
    new_due_at          timestamptz,
    reason              text NOT NULL,
    changed_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX deadline_adjustments_deadline_idx ON deadline_adjustments(deadline_id, created_at DESC);

-- ============================================================
-- 5. TASKS AND EVIDENCE
-- ============================================================

CREATE TABLE tasks (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    firm_id             uuid NOT NULL REFERENCES firms(id) ON DELETE CASCADE,
    section_id          uuid REFERENCES sections(id) ON DELETE SET NULL,
    circular_id         uuid REFERENCES circulars(id) ON DELETE SET NULL,
    deadline_id         uuid REFERENCES deadlines(id) ON DELETE SET NULL,
    parent_task_id      uuid REFERENCES tasks(id) ON DELETE SET NULL,
    task_type           text NOT NULL DEFAULT 'compliance',
    title               text NOT NULL,
    description         text,
    status              text NOT NULL DEFAULT 'todo'
                        CHECK (status IN ('todo','in_progress','blocked','in_review','completed','cancelled')),
    -- Independent of status: a task can sit 'in_progress' at any completeness.
    progress_percent    smallint NOT NULL DEFAULT 0
                        CHECK (progress_percent BETWEEN 0 AND 100),
    priority            text NOT NULL DEFAULT 'medium'
                        CHECK (priority IN ('low','medium','high','urgent')),
    owner_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    created_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    start_at            timestamptz,
    due_at              timestamptz,
    completed_at        timestamptz,
    completion_notes    text,
    requires_evidence   boolean NOT NULL DEFAULT false,
    metadata            jsonb NOT NULL DEFAULT '{}'::jsonb,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX tasks_firm_status_due_idx ON tasks(firm_id, status, due_at);
CREATE INDEX tasks_section_idx ON tasks(section_id, status, due_at);
CREATE INDEX tasks_owner_idx ON tasks(owner_membership_id, status, due_at);
CREATE INDEX tasks_deadline_idx ON tasks(deadline_id);
CREATE INDEX tasks_circular_idx ON tasks(circular_id);

-- The bridge for "employee portal is assigned to the employee by the head":
-- a section head (or client owner) creates a task and adds an employee here.
CREATE TABLE task_assignees (
    task_id             uuid NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    membership_id       uuid NOT NULL REFERENCES firm_memberships(id) ON DELETE CASCADE,
    assignment_role     text NOT NULL DEFAULT 'assignee'
                        CHECK (assignment_role IN ('assignee','reviewer','watcher')),
    assigned_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    assigned_at         timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (task_id, membership_id, assignment_role)
);

CREATE INDEX task_assignees_member_idx ON task_assignees(membership_id, assignment_role);

CREATE TABLE task_dependencies (
    task_id             uuid NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    depends_on_task_id  uuid NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    dependency_type     text NOT NULL DEFAULT 'finish_to_start'
                        CHECK (dependency_type IN ('finish_to_start','finish_to_finish','related')),
    created_at          timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (task_id, depends_on_task_id),
    CHECK (task_id <> depends_on_task_id)
);

-- "Request extension" on a task: a request/approve workflow, distinct from
-- deadline_adjustments (which is a manager editing a deadline directly, not a request).
CREATE TABLE task_extension_requests (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    task_id             uuid NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    requested_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    requested_due_at    timestamptz NOT NULL,
    reason              text NOT NULL,
    status              text NOT NULL DEFAULT 'pending'
                        CHECK (status IN ('pending','approved','rejected','withdrawn')),
    decided_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    decided_at          timestamptz,
    decision_note       text,
    created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX task_extension_requests_task_idx ON task_extension_requests(task_id, status);

CREATE TABLE task_comments (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    task_id             uuid NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    author_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    body                text NOT NULL,
    internal_only       boolean NOT NULL DEFAULT false,
    created_at          timestamptz NOT NULL DEFAULT now(),
    edited_at           timestamptz
);

CREATE INDEX task_comments_task_idx ON task_comments(task_id, created_at);

-- Purpose-built workflow history; audit_logs below still records the raw data change.
CREATE TABLE task_status_history (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    task_id             uuid NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    from_status         text,
    to_status           text NOT NULL,
    changed_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    note                text,
    changed_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX task_status_history_task_idx ON task_status_history(task_id, changed_at DESC);

CREATE TABLE task_files (
    task_id             uuid NOT NULL REFERENCES tasks(id) ON DELETE CASCADE,
    file_id             uuid NOT NULL REFERENCES files(id) ON DELETE CASCADE,
    file_role           text NOT NULL DEFAULT 'evidence'
                        CHECK (file_role IN ('evidence','working','submission','approval','other')),
    attached_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    attached_at         timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (task_id, file_id)
);

CREATE TABLE deadline_files (
    deadline_id         uuid NOT NULL REFERENCES deadlines(id) ON DELETE CASCADE,
    file_id             uuid NOT NULL REFERENCES files(id) ON DELETE CASCADE,
    file_role           text NOT NULL DEFAULT 'evidence',
    attached_by_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    attached_at         timestamptz NOT NULL DEFAULT now(),
    PRIMARY KEY (deadline_id, file_id)
);

-- ============================================================
-- 6. REMINDERS AND NOTIFICATIONS
-- ============================================================

CREATE TABLE reminder_rules (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    firm_id             uuid NOT NULL REFERENCES firms(id) ON DELETE CASCADE,
    membership_id       uuid REFERENCES firm_memberships(id) ON DELETE CASCADE,
    target_type         text NOT NULL CHECK (target_type IN ('deadline','task')),
    days_before         integer[] NOT NULL DEFAULT ARRAY[30,14,7,3,1,0],
    channels            text[] NOT NULL DEFAULT ARRAY['in_app'],
    is_active           boolean NOT NULL DEFAULT true,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX reminder_rules_firm_idx ON reminder_rules(firm_id, is_active);

CREATE TABLE notifications (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id             uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
    firm_id             uuid REFERENCES firms(id) ON DELETE CASCADE,
    portal_id           uuid REFERENCES portals(id) ON DELETE SET NULL,
    notification_type   text NOT NULL,
    title               text NOT NULL,
    body                text NOT NULL,
    entity_type         text,
    entity_id           uuid,
    channel             text NOT NULL DEFAULT 'in_app'
                        CHECK (channel IN ('in_app','email','sms','whatsapp','push')),
    status              text NOT NULL DEFAULT 'queued'
                        CHECK (status IN ('queued','sent','failed','cancelled')),
    scheduled_for       timestamptz,
    sent_at             timestamptz,
    read_at             timestamptz,
    error_message       text,
    created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX notifications_user_idx ON notifications(user_id, read_at, created_at DESC);
CREATE INDEX notifications_queue_idx ON notifications(status, scheduled_for);

-- ============================================================
-- 7. INVITATIONS / ACCESS ONBOARDING
-- ============================================================

-- How a client head "appoints people from their organisation" who don't have an
-- account yet: an invitation row + emailed token; accepting it creates the user
-- (with a password they set) and the firm_membership in the same transaction.
CREATE TABLE invitations (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    firm_id             uuid NOT NULL REFERENCES firms(id) ON DELETE CASCADE,
    email               text NOT NULL,
    intended_role_id    uuid REFERENCES roles(id) ON DELETE SET NULL,
    intended_section_id uuid REFERENCES sections(id) ON DELETE SET NULL,
    token_hash          text NOT NULL UNIQUE,
    status              text NOT NULL DEFAULT 'pending'
                        CHECK (status IN ('pending','accepted','expired','revoked')),
    invited_by_user_id  uuid REFERENCES users(id) ON DELETE SET NULL,
    expires_at          timestamptz NOT NULL,
    accepted_at         timestamptz,
    created_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX invitations_firm_email_idx ON invitations(firm_id, lower(email), status);

-- ============================================================
-- 8. IMMUTABLE AUDIT TRAIL
-- ============================================================

CREATE TABLE audit_logs (
    id                  bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    event_uuid          uuid NOT NULL UNIQUE DEFAULT gen_random_uuid(),
    firm_id             uuid REFERENCES firms(id) ON DELETE SET NULL,
    actor_user_id       uuid REFERENCES users(id) ON DELETE SET NULL,
    actor_membership_id uuid REFERENCES firm_memberships(id) ON DELETE SET NULL,
    action              text NOT NULL,
    entity_type         text NOT NULL,
    entity_id           uuid,
    before_data         jsonb,
    after_data          jsonb,
    metadata            jsonb NOT NULL DEFAULT '{}'::jsonb,
    request_id          uuid,
    ip_address          inet,
    user_agent          text,
    occurred_at         timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX audit_logs_firm_time_idx ON audit_logs(firm_id, occurred_at DESC);
CREATE INDEX audit_logs_entity_idx ON audit_logs(entity_type, entity_id, occurred_at DESC);
CREATE INDEX audit_logs_actor_idx ON audit_logs(actor_user_id, occurred_at DESC);
CREATE INDEX audit_logs_request_idx ON audit_logs(request_id) WHERE request_id IS NOT NULL;

CREATE OR REPLACE FUNCTION prevent_audit_log_mutation()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'audit_logs is append-only; UPDATE/DELETE is not allowed';
END;
$$;

CREATE TRIGGER audit_logs_no_update
BEFORE UPDATE ON audit_logs
FOR EACH ROW EXECUTE FUNCTION prevent_audit_log_mutation();

CREATE TRIGGER audit_logs_no_delete
BEFORE DELETE ON audit_logs
FOR EACH ROW EXECUTE FUNCTION prevent_audit_log_mutation();

-- ============================================================
-- 9. OPTIONAL PUBLIC WEBSITE LEAD CAPTURE
-- ============================================================

CREATE TABLE contact_enquiries (
    id                  uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    full_name           text NOT NULL,
    email               text NOT NULL,
    phone               text,
    company_name        text,
    entity_type_id      uuid REFERENCES entity_types(id) ON DELETE SET NULL,
    subject             text,
    message             text NOT NULL,
    status              text NOT NULL DEFAULT 'new'
                        CHECK (status IN ('new','contacted','qualified','closed','spam')),
    source_page         text,
    assigned_to_user_id uuid REFERENCES users(id) ON DELETE SET NULL,
    created_at          timestamptz NOT NULL DEFAULT now(),
    updated_at          timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX contact_enquiries_status_idx ON contact_enquiries(status, created_at DESC);

-- ============================================================
-- 9B. CROSS-TENANT INTEGRITY GUARDS
-- ============================================================

-- A firm-owned custom role may only be assigned to a membership in that same firm.
CREATE OR REPLACE FUNCTION validate_membership_role_scope()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    membership_firm_id uuid;
    role_firm_id uuid;
BEGIN
    SELECT firm_id INTO membership_firm_id
    FROM firm_memberships
    WHERE id = NEW.membership_id;

    SELECT firm_id INTO role_firm_id
    FROM roles
    WHERE id = NEW.role_id;

    IF role_firm_id IS NOT NULL AND role_firm_id <> membership_firm_id THEN
        RAISE EXCEPTION 'Custom role belongs to a different firm';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER membership_roles_scope_guard
BEFORE INSERT OR UPDATE ON membership_roles
FOR EACH ROW EXECUTE FUNCTION validate_membership_role_scope();

-- Generic guard for tables that contain both firm_id and a membership-id column.
CREATE OR REPLACE FUNCTION ensure_membership_matches_firm()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    member_id uuid;
    target_firm_id uuid;
BEGIN
    member_id := NULLIF(to_jsonb(NEW) ->> TG_ARGV[0], '')::uuid;
    target_firm_id := NULLIF(to_jsonb(NEW) ->> 'firm_id', '')::uuid;

    IF member_id IS NULL THEN
        RETURN NEW;
    END IF;

    IF NOT EXISTS (
        SELECT 1
        FROM firm_memberships fm
        WHERE fm.id = member_id
          AND fm.firm_id = target_firm_id
    ) THEN
        RAISE EXCEPTION 'Membership % does not belong to firm %', member_id, target_firm_id;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER firm_circulars_owner_firm_guard
BEFORE INSERT OR UPDATE ON firm_circulars
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_firm('owner_membership_id');
CREATE TRIGGER firm_circulars_reviewer_firm_guard
BEFORE INSERT OR UPDATE ON firm_circulars
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_firm('reviewed_by_membership_id');
CREATE TRIGGER firm_events_creator_firm_guard
BEFORE INSERT OR UPDATE ON firm_events
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_firm('created_by_membership_id');
CREATE TRIGGER deadlines_assignee_firm_guard
BEFORE INSERT OR UPDATE ON deadlines
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_firm('assigned_membership_id');
CREATE TRIGGER deadlines_completer_firm_guard
BEFORE INSERT OR UPDATE ON deadlines
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_firm('completed_by_membership_id');
CREATE TRIGGER deadlines_creator_firm_guard
BEFORE INSERT OR UPDATE ON deadlines
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_firm('created_by_membership_id');
CREATE TRIGGER tasks_owner_firm_guard
BEFORE INSERT OR UPDATE ON tasks
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_firm('owner_membership_id');
CREATE TRIGGER tasks_creator_firm_guard
BEFORE INSERT OR UPDATE ON tasks
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_firm('created_by_membership_id');
CREATE TRIGGER reminder_rules_member_firm_guard
BEFORE INSERT OR UPDATE ON reminder_rules
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_firm('membership_id');
CREATE TRIGGER circular_forwards_from_firm_guard
BEFORE INSERT OR UPDATE ON circular_forwards
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_firm('forwarded_by_membership_id');
CREATE TRIGGER circular_forwards_to_firm_guard
BEFORE INSERT OR UPDATE ON circular_forwards
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_firm('forwarded_to_membership_id');

-- Guard membership references in task child tables against the task's firm.
CREATE OR REPLACE FUNCTION ensure_membership_matches_task()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    member_id uuid;
    target_task_id uuid;
    target_firm_id uuid;
BEGIN
    member_id := NULLIF(to_jsonb(NEW) ->> TG_ARGV[0], '')::uuid;
    target_task_id := NULLIF(to_jsonb(NEW) ->> 'task_id', '')::uuid;

    IF member_id IS NULL THEN
        RETURN NEW;
    END IF;

    SELECT firm_id INTO target_firm_id FROM tasks WHERE id = target_task_id;

    IF NOT EXISTS (
        SELECT 1 FROM firm_memberships fm
        WHERE fm.id = member_id AND fm.firm_id = target_firm_id
    ) THEN
        RAISE EXCEPTION 'Membership % does not belong to the task firm', member_id;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER task_assignees_member_guard
BEFORE INSERT OR UPDATE ON task_assignees
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_task('membership_id');
CREATE TRIGGER task_assignees_assigner_guard
BEFORE INSERT OR UPDATE ON task_assignees
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_task('assigned_by_membership_id');
CREATE TRIGGER task_comments_author_guard
BEFORE INSERT OR UPDATE ON task_comments
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_task('author_membership_id');
CREATE TRIGGER task_status_actor_guard
BEFORE INSERT OR UPDATE ON task_status_history
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_task('changed_by_membership_id');
CREATE TRIGGER task_files_actor_guard
BEFORE INSERT OR UPDATE ON task_files
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_task('attached_by_membership_id');
CREATE TRIGGER task_extension_requester_guard
BEFORE INSERT OR UPDATE ON task_extension_requests
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_task('requested_by_membership_id');
CREATE TRIGGER task_extension_decider_guard
BEFORE INSERT OR UPDATE ON task_extension_requests
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_task('decided_by_membership_id');

-- Guard membership references in deadline child tables against the deadline's firm.
CREATE OR REPLACE FUNCTION ensure_membership_matches_deadline()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    member_id uuid;
    target_deadline_id uuid;
    target_firm_id uuid;
BEGIN
    member_id := NULLIF(to_jsonb(NEW) ->> TG_ARGV[0], '')::uuid;
    target_deadline_id := NULLIF(to_jsonb(NEW) ->> 'deadline_id', '')::uuid;

    IF member_id IS NULL THEN
        RETURN NEW;
    END IF;

    SELECT firm_id INTO target_firm_id FROM deadlines WHERE id = target_deadline_id;

    IF NOT EXISTS (
        SELECT 1 FROM firm_memberships fm
        WHERE fm.id = member_id AND fm.firm_id = target_firm_id
    ) THEN
        RAISE EXCEPTION 'Membership % does not belong to the deadline firm', member_id;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER deadline_adjustments_actor_guard
BEFORE INSERT OR UPDATE ON deadline_adjustments
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_deadline('changed_by_membership_id');
CREATE TRIGGER deadline_files_actor_guard
BEFORE INSERT OR UPDATE ON deadline_files
FOR EACH ROW EXECUTE FUNCTION ensure_membership_matches_deadline('attached_by_membership_id');

-- Guard that a section belongs to the same firm as a parent row (tasks/deadlines).
CREATE OR REPLACE FUNCTION ensure_section_matches_firm()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    target_section_id uuid;
    target_firm_id uuid;
BEGIN
    target_section_id := NULLIF(to_jsonb(NEW) ->> 'section_id', '')::uuid;
    target_firm_id := NULLIF(to_jsonb(NEW) ->> 'firm_id', '')::uuid;

    IF target_section_id IS NULL THEN
        RETURN NEW;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM sections s
        WHERE s.id = target_section_id AND s.firm_id = target_firm_id
    ) THEN
        RAISE EXCEPTION 'Section % does not belong to firm %', target_section_id, target_firm_id;
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER tasks_section_firm_guard
BEFORE INSERT OR UPDATE ON tasks
FOR EACH ROW EXECUTE FUNCTION ensure_section_matches_firm();

CREATE TRIGGER deadlines_section_firm_guard
BEFORE INSERT OR UPDATE ON deadlines
FOR EACH ROW EXECUTE FUNCTION ensure_section_matches_firm();

-- Section membership targets and assigners must belong to the section's firm.
CREATE OR REPLACE FUNCTION ensure_section_member_scope()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
    section_firm_id uuid;
BEGIN
    SELECT firm_id INTO section_firm_id FROM sections WHERE id = NEW.section_id;

    IF NOT EXISTS (
        SELECT 1 FROM firm_memberships fm
        WHERE fm.id = NEW.membership_id AND fm.firm_id = section_firm_id
    ) THEN
        RAISE EXCEPTION 'Section member belongs to a different firm';
    END IF;

    IF NEW.assigned_by_membership_id IS NOT NULL AND NOT EXISTS (
        SELECT 1 FROM firm_memberships fm
        WHERE fm.id = NEW.assigned_by_membership_id AND fm.firm_id = section_firm_id
    ) THEN
        RAISE EXCEPTION 'Section assigner belongs to a different firm';
    END IF;

    RETURN NEW;
END;
$$;

CREATE TRIGGER section_members_scope_guard
BEFORE INSERT OR UPDATE ON section_members
FOR EACH ROW EXECUTE FUNCTION ensure_section_member_scope();

-- Parent section, when used, must belong to the same firm and cannot reference itself.
CREATE OR REPLACE FUNCTION ensure_parent_section_scope()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF NEW.parent_section_id IS NULL THEN
        RETURN NEW;
    END IF;
    IF NEW.parent_section_id = NEW.id THEN
        RAISE EXCEPTION 'A section cannot be its own parent';
    END IF;
    IF NOT EXISTS (
        SELECT 1 FROM sections parent
        WHERE parent.id = NEW.parent_section_id AND parent.firm_id = NEW.firm_id
    ) THEN
        RAISE EXCEPTION 'Parent section belongs to a different firm';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER sections_parent_scope_guard
BEFORE INSERT OR UPDATE ON sections
FOR EACH ROW EXECUTE FUNCTION ensure_parent_section_scope();

-- Automatically maintain updated_at on mutable tables.
CREATE OR REPLACE FUNCTION set_updated_at()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$;

DO $$
DECLARE
    table_name text;
BEGIN
    FOREACH table_name IN ARRAY ARRAY[
        'firms','users','firm_memberships','roles','portals','sections','regulators',
        'firm_regulatory_profiles','circular_sources','circulars','circular_applicability_rules',
        'firm_circulars','firm_events','deadline_rules','deadlines','tasks',
        'reminder_rules','contact_enquiries'
    ]
    LOOP
        EXECUTE format(
            'CREATE TRIGGER %I_set_updated_at BEFORE UPDATE ON %I FOR EACH ROW EXECUTE FUNCTION set_updated_at()',
            table_name,
            table_name
        );
    END LOOP;
END;
$$;

-- ============================================================
-- 10. MAVROK PORTALS, ROLES, AND PERMISSION CATALOG
-- ============================================================

-- Exact portal names requested for the product.
INSERT INTO portals (code, name, route, portal_scope, description, sort_order) VALUES
('administrator', 'Administrator Portal', '/administrator', 'platform', 'Mavrok-wide administration across every client', 10),
('client',        'Client Portal',        '/client',        'firm',     'Client heads manage their organisation, sections, people and compliance work', 20),
('employee',      'Employee Portal',      '/employee',      'firm',     'Employees work on the sections and tasks assigned to them', 30)
ON CONFLICT (code) DO UPDATE SET
    name = EXCLUDED.name,
    route = EXCLUDED.route,
    portal_scope = EXCLUDED.portal_scope,
    description = EXCLUDED.description,
    sort_order = EXCLUDED.sort_order;

INSERT INTO platform_roles (code, name, description) VALUES
('administrator', 'Administrator', 'Mavrok platform administrator with full access to every client firm')
ON CONFLICT (code) DO NOTHING;

INSERT INTO permissions (code, name, description) VALUES
('firm.view',              'View client organisation',        'View the client firm profile'),
('firm.manage',            'Manage client organisation',      'Edit the client firm profile and configuration'),
('members.view',           'View organisation people',        'View people belonging to the client organisation'),
('members.manage',         'Manage organisation people',      'Invite, suspend and change client user roles'),
('sections.view',          'View sections',                   'View sections/departments'),
('sections.manage_all',    'Manage all sections',             'Create/edit sections and appoint heads/members anywhere in the firm'),
('sections.manage_assigned','Manage assigned sections',       'A section head can manage membership of the sections they head'),
('portals.manage',         'Manage portal access',            'Grant/revoke firm portal roles and exceptional portal overrides'),
('circulars.view',         'View circulars',                  'View circulars relevant to the client'),
('circulars.review',       'Review circulars',                'Review/acknowledge applicability for the client'),
('circulars.manage',       'Manage circular library',         'Create/edit global circulars, sources and applicability rules'),
('tasks.view_all',         'View all client tasks',           'View every task in the client organisation'),
('tasks.manage_all',       'Manage all client tasks',         'Create, assign, update and close any client task'),
('tasks.view_section',     'View section tasks',              'View tasks in sections assigned to the user'),
('tasks.manage_section',   'Manage section tasks',            'Section heads can create/assign/manage tasks in sections they head'),
('tasks.view_assigned',    'View assigned tasks',             'Employees can view tasks assigned to them'),
('tasks.update_assigned',  'Update assigned tasks',           'Employees can update progress/evidence on tasks assigned to them'),
('deadlines.view_all',     'View all client deadlines',       'View every deadline in the client organisation'),
('deadlines.manage_all',   'Manage all client deadlines',     'Create/adjust/complete any deadline in the client organisation'),
('deadlines.view_section', 'View section deadlines',          'View deadlines for assigned sections'),
('files.view',             'View permitted files',            'View files the user is authorised to access'),
('files.manage',           'Manage permitted files',          'Upload/attach/remove files within authorised work'),
('audit.view',             'View audit trail',                'View immutable client audit activity'),
('notifications.manage',   'Manage notifications',            'Configure reminders and notification rules')
ON CONFLICT (code) DO NOTHING;

-- Firm roles. client_owner and section_head both use Client Portal; employee uses Employee Portal.
INSERT INTO roles (firm_id, code, name, description, is_system) VALUES
(NULL, 'client_owner', 'Client Head', 'Organisation-level client head; can manage people, sections and all client compliance work', true),
(NULL, 'section_head', 'Section Head', 'Head of one or more assigned sections; manages employees and work inside those sections', true),
(NULL, 'employee',     'Employee',     'Works only on authorised sections and assigned tasks', true)
ON CONFLICT DO NOTHING;

INSERT INTO role_permissions (role_id, permission_id)
SELECT r.id, p.id
FROM roles r
JOIN permissions p ON p.code = ANY (ARRAY[
    'firm.view','firm.manage','members.view','members.manage','sections.view','sections.manage_all','portals.manage',
    'circulars.view','circulars.review','tasks.view_all','tasks.manage_all',
    'deadlines.view_all','deadlines.manage_all','files.view','files.manage','audit.view','notifications.manage'
])
WHERE r.code = 'client_owner' AND r.firm_id IS NULL
ON CONFLICT DO NOTHING;

INSERT INTO role_permissions (role_id, permission_id)
SELECT r.id, p.id
FROM roles r
JOIN permissions p ON p.code = ANY (ARRAY[
    'firm.view','members.view','sections.view','sections.manage_assigned',
    'circulars.view','tasks.view_section','tasks.manage_section',
    'deadlines.view_section','files.view','files.manage','notifications.manage'
])
WHERE r.code = 'section_head' AND r.firm_id IS NULL
ON CONFLICT DO NOTHING;

INSERT INTO role_permissions (role_id, permission_id)
SELECT r.id, p.id
FROM roles r
JOIN permissions p ON p.code = ANY (ARRAY[
    'firm.view','sections.view','tasks.view_assigned','tasks.update_assigned','files.view','files.manage'
])
WHERE r.code = 'employee' AND r.firm_id IS NULL
ON CONFLICT DO NOTHING;

-- Portal grants.
INSERT INTO platform_role_portal_access (platform_role_id, portal_id, can_view)
SELECT pr.id, p.id, true
FROM platform_roles pr
JOIN portals p ON p.code = 'administrator'
WHERE pr.code = 'administrator'
ON CONFLICT DO NOTHING;

INSERT INTO role_portal_access (role_id, portal_id, can_view)
SELECT r.id, p.id, true
FROM roles r
JOIN portals p ON p.code = 'client'
WHERE r.code IN ('client_owner','section_head') AND r.firm_id IS NULL
ON CONFLICT DO NOTHING;

INSERT INTO role_portal_access (role_id, portal_id, can_view)
SELECT r.id, p.id, true
FROM roles r
JOIN portals p ON p.code = 'employee'
WHERE r.code = 'employee' AND r.firm_id IS NULL
ON CONFLICT DO NOTHING;

-- Call this when provisioning a new client so the Client and Employee portals are enabled for the firm.
CREATE OR REPLACE FUNCTION enable_default_client_portals(target_firm_id uuid, granted_by uuid DEFAULT NULL)
RETURNS void
LANGUAGE sql
AS $$
    INSERT INTO firm_portal_entitlements (firm_id, portal_id, enabled, granted_by_user_id)
    SELECT target_firm_id, p.id, true, granted_by
    FROM portals p
    WHERE p.code IN ('client','employee') AND p.portal_scope = 'firm'
    ON CONFLICT (firm_id, portal_id) DO UPDATE SET enabled = true;
$$;

-- ============================================================
-- 11. EFFECTIVE PORTAL ACCESS VIEW
-- ============================================================

-- Returns both platform and firm portals available to a user. This is what the
-- Node.js API queries right after login to decide which portal tiles to show
-- on the "choose your portal" screen.
-- Administrator Portal is platform-scoped (firm_id/membership_id are NULL).
-- Client and Employee portals are firm-scoped and require an active membership + firm entitlement + role grant.
CREATE OR REPLACE VIEW user_effective_portals AS
SELECT DISTINCT
    u.id AS user_id,
    NULL::uuid AS firm_id,
    NULL::uuid AS membership_id,
    p.id AS portal_id,
    p.code AS portal_code,
    p.name AS portal_name,
    p.route,
    p.sort_order
FROM users u
JOIN user_platform_roles upr ON upr.user_id = u.id
JOIN platform_roles pr ON pr.id = upr.platform_role_id
JOIN platform_role_portal_access prpa ON prpa.platform_role_id = pr.id AND prpa.can_view = true
JOIN portals p ON p.id = prpa.portal_id AND p.is_active = true AND p.portal_scope = 'platform'
WHERE u.status = 'active'

UNION ALL

SELECT DISTINCT
    fm.user_id,
    fm.firm_id,
    fm.id AS membership_id,
    p.id AS portal_id,
    p.code AS portal_code,
    p.name AS portal_name,
    p.route,
    p.sort_order
FROM firm_memberships fm
JOIN users u ON u.id = fm.user_id
JOIN firms f ON f.id = fm.firm_id
JOIN portals p ON p.is_active = true AND p.portal_scope = 'firm'
JOIN firm_portal_entitlements fpe
  ON fpe.firm_id = fm.firm_id
 AND fpe.portal_id = p.id
 AND fpe.enabled = true
 AND (fpe.starts_at IS NULL OR fpe.starts_at <= now())
 AND (fpe.ends_at IS NULL OR fpe.ends_at > now())
WHERE fm.status = 'active'
  AND u.status = 'active'
  AND f.status = 'active'
  AND NOT EXISTS (
      SELECT 1
      FROM user_portal_overrides upo
      WHERE upo.membership_id = fm.id
        AND upo.portal_id = p.id
        AND upo.decision = 'deny'
        AND (upo.expires_at IS NULL OR upo.expires_at > now())
  )
  AND (
      EXISTS (
          SELECT 1
          FROM user_portal_overrides upo
          WHERE upo.membership_id = fm.id
            AND upo.portal_id = p.id
            AND upo.decision = 'allow'
            AND (upo.expires_at IS NULL OR upo.expires_at > now())
      )
      OR EXISTS (
          SELECT 1
          FROM membership_roles mr
          JOIN role_portal_access rpa
            ON rpa.role_id = mr.role_id
           AND rpa.portal_id = p.id
           AND rpa.can_view = true
          WHERE mr.membership_id = fm.id
      )
  );

-- ============================================================
-- 12. HELPERS FOR APPLICATION/RLS AUTHORIZATION
-- ============================================================

-- Node.js sets this once per request/transaction after verifying the JWT:
--   SET LOCAL app.user_id = '<users.id>';
-- Every RLS policy below reads it through this function.
CREATE OR REPLACE FUNCTION app_current_user_id()
RETURNS uuid
LANGUAGE sql
STABLE
AS $$
    SELECT NULLIF(current_setting('app.user_id', true), '')::uuid;
$$;

CREATE OR REPLACE FUNCTION is_platform_administrator()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM user_platform_roles upr
        JOIN platform_roles pr ON pr.id = upr.platform_role_id
        JOIN users u ON u.id = upr.user_id
        WHERE upr.user_id = app_current_user_id()
          AND pr.code = 'administrator'
          AND u.status = 'active'
    );
$$;

CREATE OR REPLACE FUNCTION user_has_firm_access(target_firm_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT is_platform_administrator() OR EXISTS (
        SELECT 1
        FROM firm_memberships fm
        JOIN users u ON u.id = fm.user_id
        JOIN firms f ON f.id = fm.firm_id
        WHERE fm.user_id = app_current_user_id()
          AND fm.firm_id = target_firm_id
          AND fm.status = 'active'
          AND u.status = 'active'
          AND f.status = 'active'
    );
$$;

CREATE OR REPLACE FUNCTION user_has_permission(target_firm_id uuid, required_permission text)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT is_platform_administrator() OR EXISTS (
        SELECT 1
        FROM firm_memberships fm
        JOIN membership_roles mr ON mr.membership_id = fm.id
        JOIN role_permissions rp ON rp.role_id = mr.role_id
        JOIN permissions p ON p.id = rp.permission_id
        JOIN users u ON u.id = fm.user_id
        JOIN firms f ON f.id = fm.firm_id
        WHERE fm.user_id = app_current_user_id()
          AND fm.firm_id = target_firm_id
          AND fm.status = 'active'
          AND u.status = 'active'
          AND f.status = 'active'
          AND p.code = required_permission
    );
$$;

CREATE OR REPLACE FUNCTION user_heads_section(target_section_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT is_platform_administrator() OR EXISTS (
        SELECT 1
        FROM section_members sm
        JOIN firm_memberships fm ON fm.id = sm.membership_id
        JOIN sections s ON s.id = sm.section_id
        WHERE sm.section_id = target_section_id
          AND sm.section_role = 'head'
          AND fm.user_id = app_current_user_id()
          AND fm.firm_id = s.firm_id
          AND fm.status = 'active'
          AND s.status = 'active'
    );
$$;

CREATE OR REPLACE FUNCTION user_can_manage_section(target_section_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1 FROM sections s
        WHERE s.id = target_section_id
          AND (
              is_platform_administrator()
              OR user_has_permission(s.firm_id, 'sections.manage_all')
              OR (user_has_permission(s.firm_id, 'sections.manage_assigned') AND user_heads_section(s.id))
          )
    );
$$;

CREATE OR REPLACE FUNCTION user_can_create_task(target_firm_id uuid, target_section_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT is_platform_administrator()
        OR user_has_permission(target_firm_id, 'tasks.manage_all')
        OR (
            target_section_id IS NOT NULL
            AND user_has_permission(target_firm_id, 'tasks.manage_section')
            AND user_heads_section(target_section_id)
            AND EXISTS (SELECT 1 FROM sections s WHERE s.id = target_section_id AND s.firm_id = target_firm_id)
        );
$$;

CREATE OR REPLACE FUNCTION user_can_view_task(target_task_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM tasks t
        WHERE t.id = target_task_id
          AND (
              is_platform_administrator()
              OR user_has_permission(t.firm_id, 'tasks.view_all')
              OR user_has_permission(t.firm_id, 'tasks.manage_all')
              OR (
                  t.section_id IS NOT NULL
                  AND user_has_permission(t.firm_id, 'tasks.view_section')
                  AND EXISTS (
                      SELECT 1
                      FROM section_members sm
                      JOIN firm_memberships fm ON fm.id = sm.membership_id
                      WHERE sm.section_id = t.section_id
                        AND fm.user_id = app_current_user_id()
                        AND fm.status = 'active'
                  )
              )
              OR (
                  user_has_permission(t.firm_id, 'tasks.view_assigned')
                  AND EXISTS (
                      SELECT 1
                      FROM task_assignees ta
                      JOIN firm_memberships fm ON fm.id = ta.membership_id
                      WHERE ta.task_id = t.id
                        AND fm.user_id = app_current_user_id()
                        AND fm.status = 'active'
                  )
              )
          )
    );
$$;

CREATE OR REPLACE FUNCTION user_can_manage_task(target_task_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM tasks t
        WHERE t.id = target_task_id
          AND (
              is_platform_administrator()
              OR user_has_permission(t.firm_id, 'tasks.manage_all')
              OR (
                  t.section_id IS NOT NULL
                  AND user_has_permission(t.firm_id, 'tasks.manage_section')
                  AND user_heads_section(t.section_id)
              )
              OR (
                  user_has_permission(t.firm_id, 'tasks.update_assigned')
                  AND EXISTS (
                      SELECT 1
                      FROM task_assignees ta
                      JOIN firm_memberships fm ON fm.id = ta.membership_id
                      WHERE ta.task_id = t.id
                        AND ta.assignment_role = 'assignee'
                        AND fm.user_id = app_current_user_id()
                        AND fm.status = 'active'
                  )
              )
          )
    );
$$;

CREATE OR REPLACE FUNCTION user_can_view_deadline(target_deadline_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
    SELECT EXISTS (
        SELECT 1
        FROM deadlines d
        WHERE d.id = target_deadline_id
          AND (
              is_platform_administrator()
              OR user_has_permission(d.firm_id, 'deadlines.view_all')
              OR user_has_permission(d.firm_id, 'deadlines.manage_all')
              OR (
                  d.section_id IS NOT NULL
                  AND user_has_permission(d.firm_id, 'deadlines.view_section')
                  AND EXISTS (
                      SELECT 1
                      FROM section_members sm
                      JOIN firm_memberships fm ON fm.id = sm.membership_id
                      WHERE sm.section_id = d.section_id
                        AND fm.user_id = app_current_user_id()
                        AND fm.status = 'active'
                  )
              )
          )
    );
$$;

-- ============================================================
-- 13. RLS POLICIES FOR TENANT + SECTION + ASSIGNMENT SCOPING
-- ============================================================

ALTER TABLE sections ENABLE ROW LEVEL SECURITY;
ALTER TABLE section_members ENABLE ROW LEVEL SECURITY;
ALTER TABLE tasks ENABLE ROW LEVEL SECURITY;
ALTER TABLE deadlines ENABLE ROW LEVEL SECURITY;
ALTER TABLE firm_circulars ENABLE ROW LEVEL SECURITY;
ALTER TABLE firm_events ENABLE ROW LEVEL SECURITY;
ALTER TABLE audit_logs ENABLE ROW LEVEL SECURITY;

-- By default Postgres exempts a table's OWNER from its own RLS policies — meaning
-- if the app connects as the same role that ran this migration, every policy
-- above would silently do nothing. FORCE closes that hole for non-superuser
-- owners. It does NOT help if the app connects as an actual superuser: a
-- superuser bypasses RLS unconditionally, no matter what. The API's DATABASE_URL
-- must point at a plain, non-superuser role.
ALTER TABLE sections FORCE ROW LEVEL SECURITY;
ALTER TABLE section_members FORCE ROW LEVEL SECURITY;
ALTER TABLE tasks FORCE ROW LEVEL SECURITY;
ALTER TABLE deadlines FORCE ROW LEVEL SECURITY;
ALTER TABLE firm_circulars FORCE ROW LEVEL SECURITY;
ALTER TABLE firm_events FORCE ROW LEVEL SECURITY;
ALTER TABLE audit_logs FORCE ROW LEVEL SECURITY;

CREATE POLICY sections_select_policy ON sections
FOR SELECT USING (user_has_firm_access(firm_id));

CREATE POLICY sections_insert_policy ON sections
FOR INSERT WITH CHECK (
    is_platform_administrator() OR user_has_permission(firm_id, 'sections.manage_all')
);

CREATE POLICY sections_update_policy ON sections
FOR UPDATE USING (
    is_platform_administrator() OR user_has_permission(firm_id, 'sections.manage_all') OR user_can_manage_section(id)
)
WITH CHECK (user_has_firm_access(firm_id));

CREATE POLICY section_members_select_policy ON section_members
FOR SELECT USING (
    is_platform_administrator()
    OR EXISTS (
        SELECT 1
        FROM sections s
        WHERE s.id = section_id
          AND (
              user_has_permission(s.firm_id, 'sections.manage_all')
              OR user_can_manage_section(s.id)
          )
    )
    OR EXISTS (
        SELECT 1
        FROM firm_memberships fm
        WHERE fm.id = membership_id
          AND fm.user_id = app_current_user_id()
          AND fm.status = 'active'
    )
);

CREATE POLICY section_members_insert_policy ON section_members
FOR INSERT WITH CHECK (user_can_manage_section(section_id));

CREATE POLICY section_members_update_policy ON section_members
FOR UPDATE USING (user_can_manage_section(section_id))
WITH CHECK (user_can_manage_section(section_id));

CREATE POLICY section_members_delete_policy ON section_members
FOR DELETE USING (user_can_manage_section(section_id));

CREATE POLICY tasks_select_policy ON tasks
FOR SELECT USING (user_can_view_task(id));

CREATE POLICY tasks_insert_policy ON tasks
FOR INSERT WITH CHECK (user_can_create_task(firm_id, section_id));

CREATE POLICY tasks_update_policy ON tasks
FOR UPDATE USING (user_can_manage_task(id))
WITH CHECK (user_can_manage_task(id));

-- No DELETE policy: compliance tasks should be cancelled, not hard-deleted.

CREATE POLICY deadlines_select_policy ON deadlines
FOR SELECT USING (user_can_view_deadline(id));

CREATE POLICY deadlines_insert_policy ON deadlines
FOR INSERT WITH CHECK (
    is_platform_administrator() OR user_has_permission(firm_id, 'deadlines.manage_all')
);

CREATE POLICY deadlines_update_policy ON deadlines
FOR UPDATE USING (
    is_platform_administrator() OR user_has_permission(firm_id, 'deadlines.manage_all')
)
WITH CHECK (
    is_platform_administrator() OR user_has_permission(firm_id, 'deadlines.manage_all')
);

CREATE POLICY firm_circulars_select_policy ON firm_circulars
FOR SELECT USING (
    is_platform_administrator()
    OR user_has_permission(firm_id, 'circulars.view')
    OR user_has_permission(firm_id, 'circulars.review')
);

CREATE POLICY firm_circulars_insert_policy ON firm_circulars
FOR INSERT WITH CHECK (
    is_platform_administrator() OR user_has_permission(firm_id, 'circulars.review')
);

CREATE POLICY firm_circulars_update_policy ON firm_circulars
FOR UPDATE USING (
    is_platform_administrator() OR user_has_permission(firm_id, 'circulars.review')
)
WITH CHECK (
    is_platform_administrator() OR user_has_permission(firm_id, 'circulars.review')
);

CREATE POLICY firm_events_select_policy ON firm_events
FOR SELECT USING (user_has_firm_access(firm_id));

CREATE POLICY firm_events_write_policy ON firm_events
FOR ALL USING (
    is_platform_administrator() OR user_has_permission(firm_id, 'deadlines.manage_all')
)
WITH CHECK (
    is_platform_administrator() OR user_has_permission(firm_id, 'deadlines.manage_all')
);

CREATE POLICY audit_logs_select_policy ON audit_logs
FOR SELECT USING (
    is_platform_administrator()
    OR (firm_id IS NOT NULL AND user_has_permission(firm_id, 'audit.view'))
);

-- No ordinary INSERT/UPDATE/DELETE policy for audit_logs.
-- Trusted Node.js service code writes audit entries; UPDATE/DELETE remain blocked by trigger.

COMMIT;
