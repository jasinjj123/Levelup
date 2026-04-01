-- =============================================================================
-- LevelUp — Initial Schema Migration
-- Version: 0001
-- Description: Core tables for MVP. See ARCHITECTURE.md for table purposes
--              and DECISIONS.md for key design decisions.
-- =============================================================================

-- ---------------------------------------------------------------------------
-- EXTENSIONS
-- ---------------------------------------------------------------------------

CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS "pgcrypto";

-- ---------------------------------------------------------------------------
-- ENUMS
-- ---------------------------------------------------------------------------

CREATE TYPE domain_type AS ENUM (
  'fitness',
  'career',
  'leadership',
  'mental_health',
  'relationships',
  'accountability'
);

CREATE TYPE ai_proposal_status AS ENUM (
  'pending',
  'approved',
  'dismissed',
  'expired'
);

CREATE TYPE ai_proposal_type AS ENUM (
  'daily_plan',
  'workout_suggestion',
  'relationship_prompts',
  'weekly_review',
  'learning_plan',
  'leadership_suggestions'
);

CREATE TYPE health_metric_type AS ENUM (
  'steps',
  'active_energy',
  'sleep_duration',
  'workout'
);

CREATE TYPE health_source AS ENUM (
  'healthkit',
  'health_connect'
);

CREATE TYPE sync_status AS ENUM (
  'success',
  'partial',
  'failed'
);

CREATE TYPE quest_priority AS ENUM (
  'high',
  'medium',
  'low'
);

-- ---------------------------------------------------------------------------
-- HELPERS
-- ---------------------------------------------------------------------------

-- Automatically update updated_at on row modification.
CREATE OR REPLACE FUNCTION update_updated_at()
RETURNS TRIGGER AS $$
BEGIN
  NEW.updated_at = NOW();
  RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Macro to attach the trigger to any table with an updated_at column.
CREATE OR REPLACE FUNCTION attach_updated_at_trigger(tbl TEXT)
RETURNS VOID AS $$
BEGIN
  EXECUTE format(
    'CREATE TRIGGER trg_updated_at
     BEFORE UPDATE ON %I
     FOR EACH ROW EXECUTE FUNCTION update_updated_at()',
    tbl
  );
END;
$$ LANGUAGE plpgsql;

-- ---------------------------------------------------------------------------
-- TABLE: users
-- Purpose: Profile extension of auth.users. One row per authenticated user.
-- ---------------------------------------------------------------------------

CREATE TABLE users (
  id            UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  display_name  TEXT,
  avatar_url    TEXT,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

SELECT attach_updated_at_trigger('users');

ALTER TABLE users ENABLE ROW LEVEL SECURITY;

CREATE POLICY "users_read_own"   ON users FOR SELECT USING (auth.uid() = id);
CREATE POLICY "users_update_own" ON users FOR UPDATE USING (auth.uid() = id);

-- ---------------------------------------------------------------------------
-- TABLE: user_preferences
-- Purpose: Per-user settings: timezone, notification prefs, AI opt-ins.
-- One row per user. Created during onboarding.
-- ---------------------------------------------------------------------------

CREATE TABLE user_preferences (
  id                          UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id                     UUID NOT NULL UNIQUE REFERENCES users(id) ON DELETE CASCADE,
  timezone                    TEXT NOT NULL DEFAULT 'UTC',
  -- AI opt-ins (false = do not send to AI by default)
  ai_use_journal              BOOLEAN NOT NULL DEFAULT FALSE,
  ai_use_relationship_notes   BOOLEAN NOT NULL DEFAULT FALSE,
  -- Notification preferences
  notifications_enabled       BOOLEAN NOT NULL DEFAULT TRUE,
  notification_time           TIME,           -- preferred daily reminder time
  -- Timestamps
  created_at                  TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at                  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

SELECT attach_updated_at_trigger('user_preferences');

ALTER TABLE user_preferences ENABLE ROW LEVEL SECURITY;

CREATE POLICY "prefs_read_own"   ON user_preferences FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "prefs_update_own" ON user_preferences FOR UPDATE USING (auth.uid() = user_id);
CREATE POLICY "prefs_insert_own" ON user_preferences FOR INSERT WITH CHECK (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: goals
-- Purpose: User-defined goals per life domain.
-- ---------------------------------------------------------------------------

CREATE TABLE goals (
  id            UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id       UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  domain        domain_type NOT NULL,
  title         TEXT NOT NULL,
  description   TEXT,
  target_date   DATE,
  is_active     BOOLEAN NOT NULL DEFAULT TRUE,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

SELECT attach_updated_at_trigger('goals');

CREATE INDEX idx_goals_user_id ON goals(user_id);
CREATE INDEX idx_goals_user_domain ON goals(user_id, domain);

ALTER TABLE goals ENABLE ROW LEVEL SECURITY;

CREATE POLICY "goals_read_own"   ON goals FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "goals_insert_own" ON goals FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "goals_update_own" ON goals FOR UPDATE USING (auth.uid() = user_id);
CREATE POLICY "goals_delete_own" ON goals FOR DELETE USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: quest_templates
-- Purpose: Reusable quest definitions. Used as fallback when AI is unavailable.
--          Global templates (user_id IS NULL) or user-created.
-- ---------------------------------------------------------------------------

CREATE TABLE quest_templates (
  id            UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id       UUID REFERENCES users(id) ON DELETE CASCADE,  -- NULL = global template
  domain        domain_type NOT NULL,
  title         TEXT NOT NULL,
  description   TEXT,
  duration_min  INTEGER,   -- suggested duration in minutes
  priority      quest_priority NOT NULL DEFAULT 'medium',
  is_active     BOOLEAN NOT NULL DEFAULT TRUE,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

SELECT attach_updated_at_trigger('quest_templates');

CREATE INDEX idx_quest_templates_domain ON quest_templates(domain);
CREATE INDEX idx_quest_templates_user ON quest_templates(user_id);

ALTER TABLE quest_templates ENABLE ROW LEVEL SECURITY;

-- Global templates are readable by all authenticated users.
CREATE POLICY "qtemplates_read_global" ON quest_templates
  FOR SELECT USING (user_id IS NULL);

-- User's own templates.
CREATE POLICY "qtemplates_read_own" ON quest_templates
  FOR SELECT USING (auth.uid() = user_id);

CREATE POLICY "qtemplates_insert_own" ON quest_templates
  FOR INSERT WITH CHECK (auth.uid() = user_id);

CREATE POLICY "qtemplates_update_own" ON quest_templates
  FOR UPDATE USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: daily_quests
-- Purpose: Per-day quest instances for a user. Can be AI-generated (from an
--          approved daily_plan proposal) or manually created.
-- Constraint: unique (user_id, quest_date, title) to prevent duplicate quest
--             entries for the same day. A template_id may be null for
--             AI-generated or custom quests.
-- ---------------------------------------------------------------------------

CREATE TABLE daily_quests (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id         UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  template_id     UUID REFERENCES quest_templates(id) ON DELETE SET NULL,
  source_proposal UUID,   -- FK to ai_recommendations; nullable (set after schema defined)
  quest_date      DATE NOT NULL,
  domain          domain_type NOT NULL,
  title           TEXT NOT NULL,
  description     TEXT,
  duration_min    INTEGER,
  priority        quest_priority NOT NULL DEFAULT 'medium',
  is_completed    BOOLEAN NOT NULL DEFAULT FALSE,
  completed_at    TIMESTAMPTZ,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  -- One quest with a given title per user per day.
  -- If the same quest template is used twice in a day, the title must differ.
  CONSTRAINT uq_daily_quest_user_date_title UNIQUE (user_id, quest_date, title)
);

SELECT attach_updated_at_trigger('daily_quests');

CREATE INDEX idx_daily_quests_user_date ON daily_quests(user_id, quest_date);

ALTER TABLE daily_quests ENABLE ROW LEVEL SECURITY;

CREATE POLICY "dquests_read_own"   ON daily_quests FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "dquests_insert_own" ON daily_quests FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "dquests_update_own" ON daily_quests FOR UPDATE USING (auth.uid() = user_id);
CREATE POLICY "dquests_delete_own" ON daily_quests FOR DELETE USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: exercises
-- Purpose: Exercise library. Global entries (user_id IS NULL) are shared.
--          User-created entries are private.
-- ---------------------------------------------------------------------------

CREATE TABLE exercises (
  id            UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id       UUID REFERENCES users(id) ON DELETE CASCADE,  -- NULL = global
  name          TEXT NOT NULL,
  muscle_groups TEXT[],    -- e.g. ARRAY['chest', 'triceps']
  equipment     TEXT,
  instructions  TEXT,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

SELECT attach_updated_at_trigger('exercises');

CREATE INDEX idx_exercises_user ON exercises(user_id);

ALTER TABLE exercises ENABLE ROW LEVEL SECURITY;

CREATE POLICY "exercises_read_global" ON exercises FOR SELECT USING (user_id IS NULL);
CREATE POLICY "exercises_read_own"    ON exercises FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "exercises_insert_own"  ON exercises FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "exercises_update_own"  ON exercises FOR UPDATE USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: workout_plan_days
-- Purpose: Days in a user's current active workout plan.
--          Each day has a label (e.g., "Monday - Push") and an ordinal.
-- ---------------------------------------------------------------------------

CREATE TABLE workout_plan_days (
  id            UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id       UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  source_proposal UUID,   -- FK to ai_recommendations; nullable
  day_label     TEXT NOT NULL,    -- e.g. 'Day 1 — Push'
  day_ordinal   INTEGER NOT NULL, -- 1-based ordering within the plan
  is_rest_day   BOOLEAN NOT NULL DEFAULT FALSE,
  created_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at    TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  CONSTRAINT uq_plan_day_ordinal UNIQUE (user_id, day_ordinal)
);

SELECT attach_updated_at_trigger('workout_plan_days');

CREATE INDEX idx_wpd_user ON workout_plan_days(user_id);

ALTER TABLE workout_plan_days ENABLE ROW LEVEL SECURITY;

CREATE POLICY "wpd_read_own"   ON workout_plan_days FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "wpd_insert_own" ON workout_plan_days FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "wpd_update_own" ON workout_plan_days FOR UPDATE USING (auth.uid() = user_id);
CREATE POLICY "wpd_delete_own" ON workout_plan_days FOR DELETE USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: workout_plan_exercises
-- Purpose: Exercises within a plan day, with stable ordering.
-- Constraint: unique (plan_day_id, sort_order) to prevent ordering collisions.
-- ---------------------------------------------------------------------------

CREATE TABLE workout_plan_exercises (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  plan_day_id     UUID NOT NULL REFERENCES workout_plan_days(id) ON DELETE CASCADE,
  exercise_id     UUID REFERENCES exercises(id) ON DELETE SET NULL,
  exercise_name   TEXT NOT NULL,  -- denormalized for resilience if exercise is deleted
  sets            INTEGER,
  reps            INTEGER,
  weight_kg       NUMERIC(6,2),
  duration_sec    INTEGER,        -- for time-based exercises
  sort_order      INTEGER NOT NULL DEFAULT 0,
  notes           TEXT,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  CONSTRAINT uq_plan_exercise_order UNIQUE (plan_day_id, sort_order)
);

SELECT attach_updated_at_trigger('workout_plan_exercises');

CREATE INDEX idx_wpe_plan_day ON workout_plan_exercises(plan_day_id);

ALTER TABLE workout_plan_exercises ENABLE ROW LEVEL SECURITY;

-- Access via plan_day_id → workout_plan_days → user_id check.
-- Supabase RLS on join tables: use EXISTS subquery.
CREATE POLICY "wpe_read_own" ON workout_plan_exercises
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM workout_plan_days wpd
      WHERE wpd.id = plan_day_id AND wpd.user_id = auth.uid()
    )
  );

CREATE POLICY "wpe_insert_own" ON workout_plan_exercises
  FOR INSERT WITH CHECK (
    EXISTS (
      SELECT 1 FROM workout_plan_days wpd
      WHERE wpd.id = plan_day_id AND wpd.user_id = auth.uid()
    )
  );

CREATE POLICY "wpe_update_own" ON workout_plan_exercises
  FOR UPDATE USING (
    EXISTS (
      SELECT 1 FROM workout_plan_days wpd
      WHERE wpd.id = plan_day_id AND wpd.user_id = auth.uid()
    )
  );

CREATE POLICY "wpe_delete_own" ON workout_plan_exercises
  FOR DELETE USING (
    EXISTS (
      SELECT 1 FROM workout_plan_days wpd
      WHERE wpd.id = plan_day_id AND wpd.user_id = auth.uid()
    )
  );

-- ---------------------------------------------------------------------------
-- TABLE: workout_sessions
-- Purpose: Header record for a logged workout. Tracks start/end time,
--          which plan day was followed, and overall notes.
-- ---------------------------------------------------------------------------

CREATE TABLE workout_sessions (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id         UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  plan_day_id     UUID REFERENCES workout_plan_days(id) ON DELETE SET NULL,
  plan_version_id UUID,   -- FK to plan_versions; set at session start (added after)
  session_date    DATE NOT NULL,
  started_at      TIMESTAMPTZ,
  ended_at        TIMESTAMPTZ,
  duration_min    INTEGER GENERATED ALWAYS AS (
                    CASE
                      WHEN started_at IS NOT NULL AND ended_at IS NOT NULL
                      THEN EXTRACT(EPOCH FROM (ended_at - started_at))::INTEGER / 60
                      ELSE NULL
                    END
                  ) STORED,
  notes           TEXT,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

SELECT attach_updated_at_trigger('workout_sessions');

CREATE INDEX idx_ws_user_date ON workout_sessions(user_id, session_date);

ALTER TABLE workout_sessions ENABLE ROW LEVEL SECURITY;

CREATE POLICY "ws_read_own"   ON workout_sessions FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "ws_insert_own" ON workout_sessions FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "ws_update_own" ON workout_sessions FOR UPDATE USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: exercise_logs
-- Purpose: Individual set/rep/weight entries within a workout session.
--          User-entered. Must never be silently discarded.
-- ---------------------------------------------------------------------------

CREATE TABLE exercise_logs (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),  -- client generates UUID
  session_id      UUID NOT NULL REFERENCES workout_sessions(id) ON DELETE CASCADE,
  exercise_id     UUID REFERENCES exercises(id) ON DELETE SET NULL,
  exercise_name   TEXT NOT NULL,  -- denormalized
  set_number      INTEGER NOT NULL,
  reps_completed  INTEGER,
  weight_kg       NUMERIC(6,2),
  duration_sec    INTEGER,
  rpe             INTEGER CHECK (rpe BETWEEN 1 AND 10),  -- rate of perceived exertion
  notes           TEXT,
  logged_at       TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

SELECT attach_updated_at_trigger('exercise_logs');

CREATE INDEX idx_el_session ON exercise_logs(session_id);

ALTER TABLE exercise_logs ENABLE ROW LEVEL SECURITY;

CREATE POLICY "el_read_own" ON exercise_logs
  FOR SELECT USING (
    EXISTS (
      SELECT 1 FROM workout_sessions ws
      WHERE ws.id = session_id AND ws.user_id = auth.uid()
    )
  );

CREATE POLICY "el_insert_own" ON exercise_logs
  FOR INSERT WITH CHECK (
    EXISTS (
      SELECT 1 FROM workout_sessions ws
      WHERE ws.id = session_id AND ws.user_id = auth.uid()
    )
  );

-- exercise_logs are append-only. No UPDATE or DELETE policies.
-- Historical logs must be preserved. Corrections are new entries.

-- ---------------------------------------------------------------------------
-- TABLE: health_metrics
-- Purpose: Normalized health metric values. System of record.
--          Raw device payloads are never stored here.
-- Key constraint: one record per (user_id, metric_date, metric_type, source).
-- ---------------------------------------------------------------------------

CREATE TABLE health_metrics (
  id                UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id           UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  metric_type       health_metric_type NOT NULL,
  metric_date       DATE NOT NULL,        -- local calendar date in user's timezone
  value             NUMERIC(10,2) NOT NULL,
  unit              TEXT NOT NULL,        -- 'count', 'kcal', 'minutes'
  source            health_source NOT NULL,
  recorded_at_utc   TIMESTAMPTZ,          -- UTC timestamp of first sample in the day
  created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  -- Deduplication key. One record per user/date/type/source.
  CONSTRAINT uq_health_metric UNIQUE (user_id, metric_date, metric_type, source)
);

SELECT attach_updated_at_trigger('health_metrics');

CREATE INDEX idx_hm_user_date ON health_metrics(user_id, metric_date DESC);
CREATE INDEX idx_hm_user_type_date ON health_metrics(user_id, metric_type, metric_date DESC);

ALTER TABLE health_metrics ENABLE ROW LEVEL SECURITY;

-- health_metrics are written only by the ingest-health-metrics Edge Function
-- (service role). Clients can read their own records.
CREATE POLICY "hm_read_own" ON health_metrics FOR SELECT USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: health_sync_runs
-- Purpose: Audit log of each health sync attempt (success, partial, failed).
-- ---------------------------------------------------------------------------

CREATE TABLE health_sync_runs (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id         UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  source          health_source NOT NULL,
  started_at      TIMESTAMPTZ NOT NULL,
  completed_at    TIMESTAMPTZ,
  status          sync_status NOT NULL DEFAULT 'failed',
  records_written INTEGER NOT NULL DEFAULT 0,
  error_message   TEXT,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_hsr_user ON health_sync_runs(user_id, started_at DESC);

ALTER TABLE health_sync_runs ENABLE ROW LEVEL SECURITY;

CREATE POLICY "hsr_read_own" ON health_sync_runs FOR SELECT USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: sync_checkpoints
-- Purpose: Last successful sync time per user per source.
--          Used to determine the fetch window for the next sync.
-- ---------------------------------------------------------------------------

CREATE TABLE sync_checkpoints (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id         UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  source          health_source NOT NULL,
  last_synced_at  TIMESTAMPTZ NOT NULL,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  CONSTRAINT uq_checkpoint UNIQUE (user_id, source)
);

SELECT attach_updated_at_trigger('sync_checkpoints');

ALTER TABLE sync_checkpoints ENABLE ROW LEVEL SECURITY;

CREATE POLICY "sc_read_own" ON sync_checkpoints FOR SELECT USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: career_tracks
-- Purpose: User-defined career goals and track context.
-- ---------------------------------------------------------------------------

CREATE TABLE career_tracks (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id         UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  current_role    TEXT,
  target_role     TEXT,
  industry        TEXT,
  description     TEXT,
  is_active       BOOLEAN NOT NULL DEFAULT TRUE,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

SELECT attach_updated_at_trigger('career_tracks');

CREATE INDEX idx_ct_user ON career_tracks(user_id);

ALTER TABLE career_tracks ENABLE ROW LEVEL SECURITY;

CREATE POLICY "ct_read_own"   ON career_tracks FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "ct_insert_own" ON career_tracks FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "ct_update_own" ON career_tracks FOR UPDATE USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: learning_sessions
-- Purpose: Logged learning activities within a career track.
-- ---------------------------------------------------------------------------

CREATE TABLE learning_sessions (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id         UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  career_track_id UUID REFERENCES career_tracks(id) ON DELETE SET NULL,
  topic           TEXT NOT NULL,
  resource_url    TEXT,
  resource_title  TEXT,
  duration_min    INTEGER,
  notes           TEXT,
  session_date    DATE NOT NULL,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

SELECT attach_updated_at_trigger('learning_sessions');

CREATE INDEX idx_ls_user_date ON learning_sessions(user_id, session_date DESC);

ALTER TABLE learning_sessions ENABLE ROW LEVEL SECURITY;

CREATE POLICY "ls_read_own"   ON learning_sessions FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "ls_insert_own" ON learning_sessions FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "ls_update_own" ON learning_sessions FOR UPDATE USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: leadership_tasks
-- Purpose: Leadership task tracking aligned to user goals.
-- ---------------------------------------------------------------------------

CREATE TABLE leadership_tasks (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id         UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  source_proposal UUID,   -- FK to ai_recommendations; nullable
  title           TEXT NOT NULL,
  description     TEXT,
  due_date        DATE,
  is_completed    BOOLEAN NOT NULL DEFAULT FALSE,
  completed_at    TIMESTAMPTZ,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

SELECT attach_updated_at_trigger('leadership_tasks');

CREATE INDEX idx_lt_user ON leadership_tasks(user_id);

ALTER TABLE leadership_tasks ENABLE ROW LEVEL SECURITY;

CREATE POLICY "lt_read_own"   ON leadership_tasks FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "lt_insert_own" ON leadership_tasks FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "lt_update_own" ON leadership_tasks FOR UPDATE USING (auth.uid() = user_id);
CREATE POLICY "lt_delete_own" ON leadership_tasks FOR DELETE USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: relationship_contacts
-- Purpose: User's tracked relationship contacts.
--          Name and relationship_type are used by AI.
--          notes are treated as sensitive and excluded from AI by default.
-- ---------------------------------------------------------------------------

CREATE TABLE relationship_contacts (
  id                UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id           UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name              TEXT NOT NULL,
  relationship_type TEXT,   -- e.g. 'friend', 'mentor', 'colleague', 'family'
  notes             TEXT,   -- sensitive: not sent to AI unless user opts in
  created_at        TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at        TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

SELECT attach_updated_at_trigger('relationship_contacts');

CREATE INDEX idx_rc_user ON relationship_contacts(user_id);

ALTER TABLE relationship_contacts ENABLE ROW LEVEL SECURITY;

CREATE POLICY "rc_read_own"   ON relationship_contacts FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "rc_insert_own" ON relationship_contacts FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "rc_update_own" ON relationship_contacts FOR UPDATE USING (auth.uid() = user_id);
CREATE POLICY "rc_delete_own" ON relationship_contacts FOR DELETE USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: relationship_actions
-- Purpose: Logged interactions with a relationship contact.
-- ---------------------------------------------------------------------------

CREATE TABLE relationship_actions (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id         UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  contact_id      UUID NOT NULL REFERENCES relationship_contacts(id) ON DELETE CASCADE,
  action_type     TEXT NOT NULL,   -- e.g. 'reached_out', 'met', 'scheduled'
  action_date     DATE NOT NULL,
  outcome         TEXT,
  notes           TEXT,            -- sensitive
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

SELECT attach_updated_at_trigger('relationship_actions');

CREATE INDEX idx_ra_user_contact ON relationship_actions(user_id, contact_id);
CREATE INDEX idx_ra_user_date    ON relationship_actions(user_id, action_date DESC);

ALTER TABLE relationship_actions ENABLE ROW LEVEL SECURITY;

CREATE POLICY "ra_read_own"   ON relationship_actions FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "ra_insert_own" ON relationship_actions FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "ra_update_own" ON relationship_actions FOR UPDATE USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: journal_entries
-- Purpose: Daily free-text journal. Private. Not sent to AI by default.
--          One entry per user per day is the expected usage but not enforced
--          (users may append multiple entries per day).
-- ---------------------------------------------------------------------------

CREATE TABLE journal_entries (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),  -- client generates UUID
  user_id         UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  entry_date      DATE NOT NULL,
  content         TEXT NOT NULL,   -- sensitive: not sent to AI unless user opts in
  mood_score      INTEGER CHECK (mood_score BETWEEN 1 AND 10),
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

SELECT attach_updated_at_trigger('journal_entries');

CREATE INDEX idx_je_user_date ON journal_entries(user_id, entry_date DESC);

ALTER TABLE journal_entries ENABLE ROW LEVEL SECURITY;

CREATE POLICY "je_read_own"   ON journal_entries FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "je_insert_own" ON journal_entries FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "je_update_own" ON journal_entries FOR UPDATE USING (auth.uid() = user_id);
CREATE POLICY "je_delete_own" ON journal_entries FOR DELETE USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: weekly_reviews
-- Purpose: Approved weekly review summaries. Can be AI-generated or manual.
--          Stored after user approves the ai_recommendations proposal.
-- ---------------------------------------------------------------------------

CREATE TABLE weekly_reviews (
  id                        UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id                   UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  source_proposal           UUID,   -- FK to ai_recommendations; nullable
  week_start                DATE NOT NULL,
  week_end                  DATE NOT NULL,
  quest_completion_rate     NUMERIC(4,3) CHECK (quest_completion_rate BETWEEN 0 AND 1),
  workout_adherence_rate    NUMERIC(4,3) CHECK (workout_adherence_rate BETWEEN 0 AND 1),
  journal_entries_count     INTEGER NOT NULL DEFAULT 0,
  highlights                TEXT[],
  suggestions               TEXT[],
  user_notes                TEXT,   -- user-editable section
  created_at                TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at                TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  CONSTRAINT uq_weekly_review UNIQUE (user_id, week_start)
);

SELECT attach_updated_at_trigger('weekly_reviews');

CREATE INDEX idx_wr_user_week ON weekly_reviews(user_id, week_start DESC);

ALTER TABLE weekly_reviews ENABLE ROW LEVEL SECURITY;

CREATE POLICY "wr_read_own"   ON weekly_reviews FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "wr_insert_own" ON weekly_reviews FOR INSERT WITH CHECK (auth.uid() = user_id);
CREATE POLICY "wr_update_own" ON weekly_reviews FOR UPDATE USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: ai_recommendations
-- Purpose: All AI-generated proposals. Append-only status lifecycle.
--          Proposals are stored here before user approval.
--          Derived records are written only after approval via Edge Function.
-- ---------------------------------------------------------------------------

CREATE TABLE ai_recommendations (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id         UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  proposal_type   ai_proposal_type NOT NULL,
  status          ai_proposal_status NOT NULL DEFAULT 'pending',
  prompt_version  TEXT NOT NULL,   -- semver string e.g. '1.0.0'
  model_id        TEXT NOT NULL,   -- e.g. 'claude-sonnet-4-6'
  payload         JSONB NOT NULL,  -- structured proposal payload (see PRD §4.5)
  input_summary   JSONB,           -- structured summary of inputs used (no sensitive text)
  expires_at      TIMESTAMPTZ NOT NULL,
  approved_at     TIMESTAMPTZ,
  dismissed_at    TIMESTAMPTZ,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

SELECT attach_updated_at_trigger('ai_recommendations');

CREATE INDEX idx_air_user_type_status ON ai_recommendations(user_id, proposal_type, status);
CREATE INDEX idx_air_user_created     ON ai_recommendations(user_id, created_at DESC);

ALTER TABLE ai_recommendations ENABLE ROW LEVEL SECURITY;

CREATE POLICY "air_read_own"   ON ai_recommendations FOR SELECT USING (auth.uid() = user_id);
-- Writes are service-role only (via Edge Functions). No client INSERT/UPDATE policies.

-- Backfill FK references deferred above.
ALTER TABLE daily_quests       ADD CONSTRAINT fk_dq_proposal
  FOREIGN KEY (source_proposal) REFERENCES ai_recommendations(id) ON DELETE SET NULL;

ALTER TABLE workout_plan_days  ADD CONSTRAINT fk_wpd_proposal
  FOREIGN KEY (source_proposal) REFERENCES ai_recommendations(id) ON DELETE SET NULL;

ALTER TABLE leadership_tasks   ADD CONSTRAINT fk_lt_proposal
  FOREIGN KEY (source_proposal) REFERENCES ai_recommendations(id) ON DELETE SET NULL;

ALTER TABLE weekly_reviews     ADD CONSTRAINT fk_wr_proposal
  FOREIGN KEY (source_proposal) REFERENCES ai_recommendations(id) ON DELETE SET NULL;

-- ---------------------------------------------------------------------------
-- TABLE: plan_versions
-- Purpose: Immutable snapshots of approved workout plans.
--          workout_sessions reference the plan version active at session time.
-- ---------------------------------------------------------------------------

CREATE TABLE plan_versions (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id         UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  version_number  INTEGER NOT NULL,  -- monotonically incrementing per user
  snapshot        JSONB NOT NULL,    -- full snapshot of plan_days + exercises at approval
  source_proposal UUID REFERENCES ai_recommendations(id) ON DELETE SET NULL,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW(),

  CONSTRAINT uq_plan_version UNIQUE (user_id, version_number)
);

CREATE INDEX idx_pv_user ON plan_versions(user_id, version_number DESC);

ALTER TABLE plan_versions ENABLE ROW LEVEL SECURITY;

CREATE POLICY "pv_read_own" ON plan_versions FOR SELECT USING (auth.uid() = user_id);
-- Writes are service-role only (via apply-ai-proposal Edge Function).

-- Backfill FK on workout_sessions.
ALTER TABLE workout_sessions ADD CONSTRAINT fk_ws_plan_version
  FOREIGN KEY (plan_version_id) REFERENCES plan_versions(id) ON DELETE SET NULL;

-- ---------------------------------------------------------------------------
-- TABLE: notifications
-- Purpose: Notification records for in-app and push delivery.
-- ---------------------------------------------------------------------------

CREATE TABLE notifications (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id         UUID NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  type            TEXT NOT NULL,   -- e.g. 'ai_proposal_ready', 'daily_reminder', 'weekly_review'
  title           TEXT NOT NULL,
  body            TEXT,
  data            JSONB,           -- structured metadata (e.g. proposal_id)
  is_read         BOOLEAN NOT NULL DEFAULT FALSE,
  sent_at         TIMESTAMPTZ,
  read_at         TIMESTAMPTZ,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_notif_user_unread ON notifications(user_id, is_read, created_at DESC);

ALTER TABLE notifications ENABLE ROW LEVEL SECURITY;

CREATE POLICY "notif_read_own"   ON notifications FOR SELECT USING (auth.uid() = user_id);
CREATE POLICY "notif_update_own" ON notifications FOR UPDATE USING (auth.uid() = user_id);

-- ---------------------------------------------------------------------------
-- TABLE: audit_events
-- Purpose: Structured audit trail for sensitive and AI-related actions.
--          Must NOT contain free-text from journals, notes, or health payloads.
--          detail column is structured JSON only (metadata keys and IDs).
-- ---------------------------------------------------------------------------

CREATE TABLE audit_events (
  id              UUID PRIMARY KEY DEFAULT uuid_generate_v4(),
  user_id         UUID REFERENCES users(id) ON DELETE SET NULL,  -- preserved after deletion
  action          TEXT NOT NULL,       -- e.g. 'ai_proposal_approved', 'account_deleted'
  target_table    TEXT,
  target_id       UUID,
  detail          JSONB,               -- structured metadata ONLY — no sensitive free-text
  ip_address      INET,
  user_agent      TEXT,
  changed_at      TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX idx_ae_user    ON audit_events(user_id, changed_at DESC);
CREATE INDEX idx_ae_action  ON audit_events(action, changed_at DESC);
CREATE INDEX idx_ae_target  ON audit_events(target_table, target_id);

-- Audit events are written by service role only.
-- No RLS policies needed for client reads in MVP.
-- If client audit history is needed in future, add read policy.

ALTER TABLE audit_events ENABLE ROW LEVEL SECURITY;

-- =============================================================================
-- END OF MIGRATION 0001
-- =============================================================================
