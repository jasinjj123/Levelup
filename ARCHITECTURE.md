# LevelUp — Architecture Document

**Version:** 1.0  
**Status:** MVP  
**Last Updated:** 2026-04-01

---

## 1. System Overview

LevelUp is a cross-platform coaching application. The system has three layers:

```
┌─────────────────────────────────────────────┐
│  Clients                                    │
│  iPhone (Expo/RN)  Android (Expo/RN)  Web   │
└────────────────┬────────────────────────────┘
                 │ HTTPS / Supabase Realtime
┌────────────────▼────────────────────────────┐
│  Supabase                                   │
│  Auth │ Postgres + RLS │ Storage │ Functions │
└────────────────┬────────────────────────────┘
                 │ HTTPS
┌────────────────▼────────────────────────────┐
│  AI Model API (external)                    │
│  Called only from Edge Functions            │
└─────────────────────────────────────────────┘
```

Clients never call the AI model API directly. All AI calls go through Supabase Edge Functions. Clients never write directly to system-of-record tables that require server validation (health metrics, ai_recommendations). All writes that require business logic go through Edge Functions or database-enforced constraints.

---

## 2. Tech Stack

| Layer | Technology |
|---|---|
| Mobile + Web client | Expo + React Native + Expo Router + TypeScript |
| State management | React Query (server state) + Zustand (local UI state) |
| Offline queue | Custom local queue using MMKV (mobile) / localStorage (web) |
| Backend platform | Supabase (managed Postgres, Auth, Storage, Edge Functions) |
| Database | PostgreSQL 15+ (via Supabase) |
| Auth | Supabase Auth (email/password, OAuth) |
| File storage | Supabase Storage |
| Server-side logic | Supabase Edge Functions (Deno/TypeScript) |
| AI model API | Anthropic Claude (called from Edge Functions only) |
| iOS health data | react-native-health (HealthKit) |
| Android health data | react-native-health-connect (Health Connect) |
| Push notifications | Expo Push Notification Service → APNs / FCM |

---

## 3. Frontend Architecture

### 3.1 One Codebase

The entire client is one Expo application. Platform-specific code is isolated using:
- `Platform.OS` checks for minor conditional logic.
- File suffixes (`.ios.ts`, `.android.ts`, `.web.ts`) for platform-specific module implementations (e.g., health sync adapters).
- Expo config plugins for native module integration.

### 3.2 Routing

Expo Router v3+ with file-based routing. Route groups:

```
app/
  (auth)/           # login, signup, onboarding
  (tabs)/           # main app: home, fitness, career, mental, relationships, account
    _layout.tsx     # tab bar definition
  modals/           # AI proposal review, quest detail, workout session
  api/              # not used — all API calls go through Supabase client
```

### 3.3 Data Layer

- **React Query** manages all server data: caching, background refetch, stale-while-revalidate.
- **Supabase JS client** is the transport layer for database queries, auth, and realtime subscriptions.
- **MMKV** (mobile) stores the offline queue and persisted React Query cache.
- All mutations that have offline implications write to the local queue first, then attempt to sync.

### 3.4 Health Sync Adapters

Health sync is behind a platform adapter interface:

```typescript
interface HealthAdapter {
  requestPermissions(metrics: MetricType[]): Promise<PermissionStatus>;
  fetchMetrics(from: Date, to: Date, types: MetricType[]): Promise<RawMetric[]>;
}

// Implementations:
// health.ios.ts     → HealthKit via react-native-health
// health.android.ts → Health Connect via react-native-health-connect
// health.web.ts     → stub returning empty array
```

The web stub returns an empty array. The health sync Edge Function is never called from the web health adapter stub — sync is simply skipped.

---

## 4. Backend Architecture

### 4.1 Supabase Services Used

| Service | Usage |
|---|---|
| Postgres | All persistent data |
| Row Level Security (RLS) | All user tables: users can only read/write their own rows |
| Auth | Session management, JWT issuance |
| Storage | Profile images, export files |
| Edge Functions | AI generation, health sync ingest, data export |

### 4.2 Row Level Security

RLS is enabled on all user-data tables. The standard policy pattern:

```sql
-- Read own rows
CREATE POLICY "users_read_own" ON <table>
  FOR SELECT USING (auth.uid() = user_id);

-- Write own rows
CREATE POLICY "users_write_own" ON <table>
  FOR INSERT WITH CHECK (auth.uid() = user_id);
```

Service-role key is used only inside Edge Functions. Clients use the anon key + user JWT. No client ever uses the service-role key.

### 4.3 Edge Functions

| Function | Trigger | Responsibility |
|---|---|---|
| `generate-ai-proposal` | Client POST | Validate inputs, call model API, store proposal, return proposal ID |
| `ingest-health-metrics` | Client POST | Validate metric array, deduplicate, upsert to `health_metrics`, update checkpoint |
| `export-user-data` | Client POST | Aggregate all user data, write to Storage, return signed URL |
| `apply-ai-proposal` | Client POST | On user approval: write derived records from approved proposal payload |
| `delete-account` | Client POST | Soft-delete user, schedule hard deletion |

No Edge Function writes to client-facing tables without validating the requesting user's JWT first.

---

## 5. AI Subsystem

### 5.1 Architecture

```
Client → POST /functions/v1/generate-ai-proposal
          ↓
  [Edge Function: generate-ai-proposal]
    1. Verify JWT
    2. Check rate limit (10 requests / user / 24h rolling window)
    3. Check cache: if same proposal_type < 6h old → return existing proposal_id
    4. Fetch allowed input data from Postgres (no sensitive text by default)
    5. Build prompt from versioned template
    6. POST to Anthropic API with structured output instructions
    7. Validate response against expected JSON schema
    8. INSERT into ai_recommendations (status='pending')
    9. INSERT into audit_events
    10. Return { proposal_id, proposal_type, status: 'pending' }
          ↓
Client displays proposal for review
User approves → POST /functions/v1/apply-ai-proposal
          ↓
  [Edge Function: apply-ai-proposal]
    1. Verify JWT
    2. Fetch proposal from ai_recommendations WHERE id = ? AND user_id = auth.uid()
    3. Validate status = 'pending'
    4. Write derived records (quests, workout days, etc.) from payload
    5. UPDATE ai_recommendations SET status = 'approved'
    6. INSERT into audit_events
    7. Return success
```

### 5.2 Prompt Versioning

- Prompt templates are stored in the Edge Function source code under `/prompts/<type>/<version>.txt` (or inline in the function with version constants).
- Every prompt has a semver string in a `PROMPT_VERSION` constant.
- The version is written to `ai_recommendations.prompt_version` on every generation.
- Major version bump: all pending proposals on old major version are expired by a migration or scheduled job.
- Minor/patch version bump: no invalidation of existing pending proposals.

### 5.3 Rate Limiting

Rate limit state is stored in Postgres:

```sql
-- Managed by Edge Function, not by client
SELECT COUNT(*) FROM ai_recommendations
WHERE user_id = $1
  AND created_at > NOW() - INTERVAL '24 hours'
  AND status != 'expired';
```

If count >= 10, the function returns HTTP 429 with `{ error: 'rate_limit_exceeded', retry_after: <seconds> }`.

### 5.4 Fallback Behavior

If the Anthropic API call fails or times out (10-second timeout):

- Edge Function logs the error to `health_sync_runs` equivalent error log.
- Returns HTTP 200 with `{ fallback: true, reason: 'ai_unavailable' }`.
- Client receives fallback signal and renders from template or last approved plan.
- No error is surfaced to user beyond "Personalized plan unavailable. Using your last plan."

### 5.5 Model Outputs

- The AI model is called with structured output instructions requiring valid JSON conforming to the proposal payload schema.
- If the model returns invalid JSON or a schema-violating response, the Edge Function rejects it and activates fallback.
- Model responses are never passed to the client raw. They are validated, stored, and returned as proposal IDs.

### 5.6 Auditability

Every AI generation and approval event is recorded in `audit_events`:

```
action=ai_proposal_generated, target_table=ai_recommendations, target_id=<uuid>
action=ai_proposal_approved,  target_table=ai_recommendations, target_id=<uuid>
action=ai_proposal_dismissed, target_table=ai_recommendations, target_id=<uuid>
action=ai_proposal_expired,   target_table=ai_recommendations, target_id=<uuid>
```

The `detail` column on `audit_events` stores only structured metadata — no free-text from journals, notes, or health payloads.

---

## 6. Health Sync Architecture

### 6.1 Data Flow

```
Device API (HealthKit / Health Connect)
    ↓  [Client-side adapter]
Raw metrics fetched as typed structs in memory
    ↓  [Client transforms to normalized array]
[{ user_id, metric_type, metric_date, value, unit, source, recorded_at_utc }]
    ↓  POST /functions/v1/ingest-health-metrics
  [Edge Function: ingest-health-metrics]
    1. Verify JWT
    2. Validate each record (type, value range, date format)
    3. Convert metric_date to calendar date in user timezone (from user_preferences.timezone)
    4. INSERT ... ON CONFLICT (user_id, metric_date, metric_type, source) DO UPDATE
       SET value = GREATEST(EXCLUDED.value, health_metrics.value)  -- for cumulative metrics
    5. UPDATE sync_checkpoints SET last_synced_at = NOW()
    6. INSERT into health_sync_runs
    7. Return { written: N, skipped: M }
```

### 6.2 Normalization Rules

| metric_type | value semantics | conflict resolution |
|---|---|---|
| `steps` | Daily total (integer) | Keep higher value |
| `active_energy` | Daily total kcal (float) | Keep higher value |
| `sleep_duration` | Total sleep minutes (integer) | Keep higher value |
| `workout` | Session duration minutes (integer) | Keep higher value |

`metric_date` is a `DATE` type in Postgres. Multiple raw samples for the same day are aggregated client-side before ingestion. The client sends at most one record per `(metric_type, metric_date)` per sync run.

### 6.3 Timezone Handling

- `user_preferences.timezone` stores the user's IANA timezone string (e.g., `America/New_York`).
- Set during onboarding; user can update it.
- The client passes `metric_date` as a `YYYY-MM-DD` string already resolved to the user's local date.
- The Edge Function does not re-derive dates from UTC timestamps — it trusts the client-resolved date but validates the format.
- `health_metrics.recorded_at_utc` stores the raw UTC timestamp of the first sample in the day for reference.

### 6.4 Deduplication Key

```sql
UNIQUE (user_id, metric_date, metric_type, source)
```

Where `source` is `'healthkit'` or `'health_connect'`. This prevents duplicate records if sync is triggered multiple times for the same day.

### 6.5 Sync State Machine

```
[no checkpoint]  →  fetch last 30 days  →  [checkpoint created]
[checkpoint exists] → fetch from last_synced_at to now
[sync success]   → advance last_synced_at
[sync failure]   → do not advance last_synced_at; log to health_sync_runs
[next trigger]   → re-fetch from last successful checkpoint
```

---

## 7. Offline Architecture

### 7.1 Local Queue

The offline queue is a persistent ordered list stored in MMKV on mobile. Each entry:

```typescript
interface QueueEntry {
  id: string;           // local UUID
  action_type: string;  // 'log_exercise' | 'complete_quest' | 'save_journal' | ...
  payload: object;      // serialized action
  created_at: string;   // ISO 8601 local timestamp
  sync_status: 'pending' | 'syncing' | 'synced' | 'failed';
  retry_count: number;
}
```

On web, offline logging is not supported in MVP. Web shows a "You must be online to log data" message when offline.

### 7.2 Queue Replay

On network reconnect (detected via `@react-native-community/netinfo`):

1. Fetch all queue entries with `sync_status = 'pending'`.
2. Process in FIFO order (sorted by `created_at`).
3. For each entry: attempt the corresponding API call.
4. On success: mark `synced`, remove from queue after 24h.
5. On failure: increment `retry_count`. Retry up to 3 times with exponential backoff (2s, 4s, 8s).
6. After 3 failures: mark `failed`. Notify user via `sync_failed` UI state.

### 7.3 Conflict Resolution

| Scenario | Rule |
|---|---|
| Local exercise log vs. server record (same id) | Local wins. Server record is not created independently for user-entered logs. |
| Local quest completion vs. server state | Server wins on status; local created_at is preserved. |
| Local journal entry vs. server (content differs) | Present both versions to user; user chooses. |
| Offline-created record has duplicate server-side | Insert with original local UUID. If UUID collision (extremely unlikely), generate new UUID and insert. |

### 7.4 UI Sync State

Sync state is derived from: network status + queue state + last sync time.

```typescript
type SyncState = 'online' | 'offline' | 'syncing' | 'sync_failed';
```

- `offline`: `NetInfo.isConnected === false`
- `syncing`: queue is replaying
- `sync_failed`: one or more queue items at `failed`
- `online`: connected, no pending items, no failures

The `SyncStatusBar` component reads this state and renders the appropriate banner. It is shown at the top of every main screen. In `online` state it is invisible.

---

## 8. Data Flow Principles

1. **Clients read from Postgres via RLS-enforced queries.** No client has elevated database access.
2. **Clients write user-entered data via Supabase client SDK** for low-risk tables (journal entries, quest completions) — directly to Postgres through RLS policies.
3. **Clients write health data only through `ingest-health-metrics` Edge Function** — never directly to the `health_metrics` table.
4. **Clients trigger AI generation through `generate-ai-proposal` Edge Function** — never by calling the model API directly.
5. **AI proposals are never applied without `apply-ai-proposal` Edge Function** — which validates approval intent and user ownership.
6. **All sensitive writes are proxied through Edge Functions** to enforce business logic that cannot be expressed in RLS alone.

### Direct Supabase Client Writes (Allowed)

| Table | Operation | Guard |
|---|---|---|
| `journal_entries` | INSERT, UPDATE, DELETE | RLS: user_id = auth.uid() |
| `daily_quests` (status only) | UPDATE | RLS: user_id = auth.uid() |
| `workout_sessions` | INSERT | RLS: user_id = auth.uid() |
| `exercise_logs` | INSERT | RLS: user_id = auth.uid() |
| `relationship_actions` | INSERT | RLS: user_id = auth.uid() |
| `learning_sessions` | INSERT | RLS: user_id = auth.uid() |
| `leadership_tasks` | INSERT, UPDATE | RLS: user_id = auth.uid() |
| `user_preferences` | UPDATE | RLS: user_id = auth.uid() |

### Edge Function Writes (Required)

| Table | Edge Function |
|---|---|
| `health_metrics` | `ingest-health-metrics` |
| `ai_recommendations` | `generate-ai-proposal` |
| `daily_quests` (from proposal) | `apply-ai-proposal` |
| `workout_plan_days`, `workout_plan_exercises` (from proposal) | `apply-ai-proposal` |
| `weekly_reviews` (from proposal) | `apply-ai-proposal` |
| `audit_events` | Any function that performs auditable action |

---

## 9. Platform Differences

### 9.1 Health Sync

| Capability | iPhone | Android | Web |
|---|---|---|---|
| Health data source | HealthKit | Health Connect | None |
| Sync adapter | `health.ios.ts` | `health.android.ts` | `health.web.ts` (stub) |
| Permission prompt | On first health section entry | On first health section entry | N/A |
| Sync triggers | App open, manual, post-workout | App open, manual, post-workout | N/A |
| Background sync | Not implemented (MVP) | Not implemented (MVP) | N/A |

### 9.2 Notifications

| Capability | iPhone | Android | Web |
|---|---|---|---|
| Push notifications | APNs via Expo | FCM via Expo | Not implemented (MVP) |
| In-app banners | Yes | Yes | Yes |
| Notification permissions | Runtime prompt | Runtime prompt | N/A |

### 9.3 Offline Support

| Capability | iPhone | Android | Web |
|---|---|---|---|
| View cached data | Yes | Yes | Yes (React Query cache) |
| Local write queue | Yes (MMKV) | Yes (MMKV) | No (MVP) |
| Offline logging | Yes | Yes | No — user shown error |
| Queue replay | Yes | Yes | N/A |

### 9.4 Primary Use Cases by Platform

| Use Case | iPhone | Android | Web |
|---|---|---|---|
| Workout logging | Primary | Primary | Supported |
| Quest completion | Primary | Primary | Supported |
| Quick journal | Supported | Supported | Supported |
| Workout plan editing | Supported | Supported | Preferred |
| Weekly review & dashboard | Supported | Supported | Preferred |
| Career / leadership tracking | Supported | Supported | Preferred |
| Relationship management | Supported | Supported | Preferred |

---

## 10. Security Model

### 10.1 Authentication

- All requests to Postgres are authenticated via Supabase JWT.
- JWTs expire after 1 hour; refresh tokens are used automatically by the Supabase JS client.
- Service-role key is stored only in Edge Function environment variables. Never in client bundles.

### 10.2 Row Level Security

- RLS is enabled and enforced on all tables containing user data.
- The default policy on all user tables is `DENY`. Explicit policies are required for access.
- System tables (e.g., `exercises` — shared library) use a read-all policy with write restricted to service role.

### 10.3 Sensitive Data

- Journal entries and relationship notes are stored in Postgres with column-level encryption considered for a future phase. In MVP, database-level encryption (Supabase-managed) provides at-rest protection.
- API keys (Anthropic) are environment variables on Edge Functions only. Never exposed to clients.
- Health data is stored as scalar values. No raw HealthKit or Health Connect payloads are persisted.

### 10.4 Edge Function Security

- Every Edge Function validates `Authorization: Bearer <jwt>` before any logic.
- User ID is always derived from the verified JWT (`auth.uid()`), never from request body.
- Input is validated against explicit schemas before use.

---

## 11. Schema Overview

Full DDL is in `supabase/migrations/0001_init.sql`. Table purposes:

| Table | Purpose |
|---|---|
| `users` | Profile extension of auth.users |
| `user_preferences` | Timezone, notification settings, AI opt-ins |
| `goals` | User-defined goals per domain |
| `daily_quests` | Per-day quest instances (AI-generated or template) |
| `quest_templates` | Reusable quest definitions |
| `exercises` | Exercise library (global + user-created) |
| `workout_plan_days` | Days in a workout plan |
| `workout_plan_exercises` | Exercises within a plan day (ordered) |
| `workout_sessions` | Logged workout session headers |
| `exercise_logs` | Per-exercise log entries within a session |
| `health_metrics` | Normalized health metric values (deduplicated) |
| `health_sync_runs` | Log of each sync attempt |
| `sync_checkpoints` | Last successful sync time per user per source |
| `career_tracks` | User career definitions |
| `learning_sessions` | Logged learning activities |
| `leadership_tasks` | Leadership task tracking |
| `relationship_contacts` | Relationship contact list |
| `relationship_actions` | Logged relationship interactions |
| `journal_entries` | Daily free-text journal |
| `weekly_reviews` | Approved weekly review summaries |
| `ai_recommendations` | AI proposals (all statuses) |
| `plan_versions` | Immutable snapshots of approved plans |
| `notifications` | Notification records |
| `audit_events` | Structured audit trail |

---

## 12. Failure Modes and Guardrails

| Failure | Detection | Response |
|---|---|---|
| AI model API timeout / error | Edge Function try/catch + 10s timeout | Fallback response; `ai_recommendations` record not created; client uses fallback template |
| AI returns invalid JSON | Schema validation in Edge Function | Treat as failure; activate fallback |
| Health sync fails mid-batch | Edge Function try/catch | Log to `health_sync_runs`; do not advance checkpoint; next sync retries |
| Client offline during logging | NetInfo detection | Queue locally; replay on reconnect |
| Queue item fails after 3 retries | Retry counter in queue entry | Mark `failed`; surface `sync_failed` UI state |
| RLS violation attempt | Postgres enforces | HTTP 403 returned; log to `audit_events` |
| Rate limit exceeded for AI | Edge Function counter | HTTP 429 with retry_after; client shows "limit reached" |
| User deletes account | Edge Function + CASCADE | Soft delete first; hard delete after 7 days |
| Proposal applied twice | `ai_recommendations.status` check | Edge Function rejects if status != 'pending' |
| Duplicate health metric upsert | UNIQUE constraint + ON CONFLICT | Deduplication via `GREATEST` value rule; no duplicate rows |
