# LevelUp — Product Requirements Document

**Version:** 1.0  
**Status:** MVP  
**Last Updated:** 2026-04-01

---

## 1. Product Overview

LevelUp is a cross-platform AI coaching application that helps users build consistent habits across six life domains: fitness, career growth, leadership, mental health, relationships, and accountability. The app uses AI to generate personalized plans and recommendations. Users review, edit, and approve those plans before they become active. The AI is a planner and advisor — it does not autonomously mutate user data or make decisions on behalf of the user.

**Core Principles:**
- AI proposes; the user decides.
- One shared codebase serves iPhone, Android, and web.
- Mobile is the execution layer. Web is the editing and review layer.
- The backend is the single source of truth for all normalized data.
- The product is a personal development tool, not a medical, therapeutic, clinical, or diagnostic service.

---

## 2. MVP Scope

### In Scope

- User authentication (email/password, OAuth via Supabase Auth)
- Onboarding: goals selection across the six domains
- Daily quest system with AI-generated and template-based quests
- Fitness: workout plan generation, workout logging, exercise library
- Career: career track definition, learning session logging
- Leadership: task assignment and completion tracking
- Mental health: daily journaling (text only), mood check-in
- Relationships: contact tracking, relationship action logging
- Accountability: weekly AI-generated review summary
- Health data ingestion from HealthKit (iOS) and Health Connect (Android); web excluded
- AI proposal generation and approval workflow
- Offline support for viewing, logging, and journaling
- Push notifications (mobile only)

### Out of Scope for MVP

- Social features, sharing, or leaderboards
- Real-time collaboration
- Background sync (see Health Sync section)
- AI voice interface
- Wearable SDK integrations beyond HealthKit and Health Connect
- Biometric authentication
- Paid subscription or in-app purchase flows
- Web push notifications
- Therapist or coach access portals
- Any diagnostic, clinical, or medical functionality

---

## 3. Core Feature Areas

### 3.1 Fitness

- Users define a workout plan (days, exercises, sets, reps, weight).
- AI can generate a suggested workout plan as a proposal. User must approve before it becomes active.
- Workout sessions are logged per exercise: sets, reps, weight, duration.
- Exercise library is shared (global) and user-extendable.
- Exercise order within a day is stable and user-editable.

### 3.2 Career Growth

- Users define career tracks (role, industry, target outcome).
- Learning sessions are logged: topic, duration, resource, notes.
- AI can propose a weekly learning plan as a proposal. User approves.

### 3.3 Leadership

- Leadership tasks are tracked with title, description, due date, and completion status.
- AI can suggest leadership tasks aligned with stated goals.

### 3.4 Mental Health

- Daily journal: free-text entry, date-stamped, private by default.
- Mood check-in: numeric or emoji scale, stored per day.
- No diagnostic features. No symptom tracking. No clinical language.
- Journal text is not sent to AI unless the user explicitly opts in.

### 3.5 Relationships

- Users maintain a list of relationship contacts (name, relationship type, notes).
- Relationship actions are logged (last contact, intent, outcome).
- AI can generate a relationship prompt set (conversation starters, follow-up suggestions) as a proposal. User approves.
- Relationship notes are treated as sensitive data.

### 3.6 Accountability

- Weekly review is AI-generated from approved activity data.
- Weekly review summarizes quest completion, workout adherence, journal frequency, and stated goals.
- User can edit the weekly review summary before saving.
- AI does not have access to journal text in the weekly review unless user opts in.

---

## 4. AI Behavior

### 4.1 Role

The AI system is a planner and advisor. It reads approved user data to generate structured proposals. It does not write directly to any user state table. It does not execute actions. It does not modify plans without user approval.

### 4.2 Input Sources

AI is permitted to read the following data when generating proposals:

| Source | Allowed |
|---|---|
| User goals | Yes |
| Approved workout plans | Yes |
| Exercise logs (aggregated) | Yes |
| Health metrics (aggregated, normalized) | Yes |
| Career tracks | Yes |
| Quest completion history | Yes |
| Weekly review summaries (approved) | Yes |
| Relationship contacts (name, type only) | Yes |
| Journal text | **No — opt-in required** |
| Relationship notes (free-text) | **No — opt-in required** |
| Raw health provider payloads | No — never |
| Auth tokens or credentials | No — never |

### 4.3 Proposal Types

All AI outputs are stored in the `ai_recommendations` table with `status = 'pending'` before any action is taken.

| Proposal Type | `proposal_type` value | Triggered By |
|---|---|---|
| Daily plan | `daily_plan` | App open, user request |
| Workout suggestion | `workout_suggestion` | Fitness section entry, user request |
| Relationship prompt set | `relationship_prompts` | Relationships section entry, user request |
| Weekly review summary | `weekly_review` | End of week, user request |
| Learning plan | `learning_plan` | Career section entry, user request |
| Leadership task suggestions | `leadership_suggestions` | Leadership section entry, user request |

### 4.4 Output Schema

Every AI proposal stored in `ai_recommendations` must conform to this envelope:

```json
{
  "proposal_type": "<string — see 4.3>",
  "prompt_version": "<semver string, e.g. '1.2.0'>",
  "model_id": "<string, e.g. 'claude-sonnet-4-6'>",
  "generated_at": "<ISO 8601 UTC timestamp>",
  "expires_at": "<ISO 8601 UTC timestamp>",
  "payload": { /* type-specific structured object — see 4.5 */ },
  "input_summary": { /* non-sensitive summary of inputs used */ }
}
```

The `input_summary` must not contain free-text from journal entries or relationship notes.

### 4.5 Proposal Payload Schemas

**`daily_plan`**
```json
{
  "date": "YYYY-MM-DD",
  "quests": [
    { "title": "string", "domain": "string", "duration_minutes": 0, "priority": "high|medium|low" }
  ],
  "notes": "string (optional, non-sensitive context)"
}
```

**`workout_suggestion`**
```json
{
  "plan_name": "string",
  "days": [
    {
      "day_label": "string",
      "exercises": [
        { "exercise_id": "uuid|null", "name": "string", "sets": 0, "reps": 0, "weight_kg": 0.0 }
      ]
    }
  ]
}
```

**`relationship_prompts`**
```json
{
  "contact_id": "uuid",
  "contact_name": "string",
  "prompts": ["string", "string"]
}
```

**`weekly_review`**
```json
{
  "week_start": "YYYY-MM-DD",
  "week_end": "YYYY-MM-DD",
  "quest_completion_rate": 0.0,
  "workout_adherence_rate": 0.0,
  "journal_entries_count": 0,
  "highlights": ["string"],
  "suggestions": ["string"]
}
```

### 4.6 Approval Workflow

1. AI generates a proposal → stored in `ai_recommendations` with `status = 'pending'`.
2. User is notified (in-app banner or notification).
3. User reviews the proposal in the app.
4. User may: **Approve** → `status = 'approved'`; **Edit then approve** → payload updated, `status = 'approved'`; **Dismiss** → `status = 'dismissed'`.
5. On approval, the system writes derived records (e.g., `daily_quests`, `workout_plan_days`) from the approved payload. The original proposal record is preserved for auditability.
6. Proposals expire after 48 hours if not acted on → `status = 'expired'`.
7. A user plan is never modified by AI without the user completing steps 3–5.

### 4.7 Fallback Behavior

If AI generation fails (timeout, model error, rate limit):

- The app does not surface the error prominently. It falls back silently.
- Fallback for `daily_plan`: use the most recently approved daily plan or generate from `quest_templates`.
- Fallback for `workout_suggestion`: use the most recently approved workout plan.
- Fallback for `weekly_review`: generate a template-based summary from raw completion counts.
- Fallback for `relationship_prompts`: use static prompt templates from the exercise/prompt library.
- The user is shown: "Personalized plan unavailable. Using your last plan." if a fallback is active.

### 4.8 Rate Limiting and Cost Control

- Per user: maximum 10 AI proposal requests per 24-hour rolling window.
- System-level: Edge Function enforces limits before calling the model API.
- Proposal requests within the window are served from the most recent cached `ai_recommendation` of the same type if it is less than 6 hours old.
- Rate limit state is stored in the backend; clients do not self-govern rate limits.

### 4.9 Versioning

- Every prompt template is versioned with semver (e.g., `1.2.0`).
- `prompt_version` is stored on every `ai_recommendations` record.
- When a prompt template changes minor version, existing pending proposals are not invalidated.
- When a prompt template changes major version, pending proposals generated on the old major version are marked `expired`.

### 4.10 Auditability

- Every `ai_recommendations` record is append-only. Status transitions are recorded in `audit_events`.
- `audit_events` records must not include free-text from journal entries, relationship notes, or raw health payloads.
- AI input summaries stored on `ai_recommendations.input_summary` must be structured (key/value), not raw user text.
- Audit records must include: `user_id`, `action`, `target_table`, `target_id`, `changed_at`. No sensitive free-text in `detail`.

---

## 5. Health Sync Rules

### 5.1 MVP Metrics

Only the following metrics are ingested in MVP:

| Metric | `metric_type` | Unit | Source |
|---|---|---|---|
| Steps | `steps` | count (integer) | HealthKit / Health Connect |
| Active energy burned | `active_energy` | kcal (float) | HealthKit / Health Connect |
| Sleep duration | `sleep_duration` | minutes (integer) | HealthKit / Health Connect |
| Workout session | `workout` | minutes (integer) | HealthKit / Health Connect |

No other health metrics are ingested in MVP. Heart rate, HRV, blood oxygen, weight, and nutrition are explicitly excluded.

### 5.2 Data Source Roles

| Layer | Role |
|---|---|
| HealthKit (iOS) | Ingestion source only |
| Health Connect (Android) | Ingestion source only |
| Supabase `health_metrics` table | System of record |
| Web app | Never reads from HealthKit or Health Connect directly |

### 5.3 Sync Triggers

Background sync is not required or relied upon in MVP. Sync is triggered by:

1. **App open** (foreground) — pull last 7 days from device API.
2. **Manual refresh** — user taps "Sync now" in health section.
3. **Post-workout trigger** — after a workout session is logged, pull the matching workout metric.

No background sync process is built or promised in MVP.

### 5.4 Deduplication

Each health metric record has a unique constraint:

```
UNIQUE (user_id, metric_date, metric_type, source)
```

On upsert conflict, the record with the higher value wins for cumulative metrics (steps, active energy). For duration metrics (sleep, workout), the longest duration wins. The upsert is performed via `INSERT ... ON CONFLICT DO UPDATE` in the Edge Function. Client never writes directly to `health_metrics`.

`metric_date` is stored as a calendar date in the user's local timezone, resolved at sync time. Raw UTC timestamps from the device API are converted to the user's timezone using the `timezone` field on `user_preferences`.

### 5.5 Sync Checkpoints

The last successful sync time per user per source is stored in `sync_checkpoints`:

```
(user_id, source) → last_synced_at (UTC timestamp)
```

On each sync, the system fetches data from `last_synced_at` to now. If no checkpoint exists, fetch the last 30 days.

### 5.6 Sync Run Logging

Each sync attempt is logged in `health_sync_runs`:
- `user_id`, `source`, `started_at`, `completed_at`, `status` (`success` | `partial` | `failed`), `records_written`, `error_message`.

### 5.7 Permission States

The app handles three health permission states:

| State | Behavior |
|---|---|
| `granted` | Sync proceeds normally |
| `denied` | Health sync is skipped; no error surfaced; health section shows "Connect Health" prompt |
| `not_determined` | Permission request is shown on first entry to health section |

Permission state is not stored in the backend. It is checked at sync time via the device API.

### 5.8 Failure Handling

- If a sync run fails, `health_sync_runs.status = 'failed'` is recorded.
- The last successful `sync_checkpoints.last_synced_at` is not advanced on failure.
- The next sync will re-attempt from the last successful checkpoint.
- Sync failure does not block app use. The app shows "Health data may be outdated" in the health section.
- No retry loop is run in the background. The next retry is on the next sync trigger.

### 5.9 What Does Not Happen in MVP

- No background sync.
- No raw health payload storage (only normalized scalar values).
- No real-time streaming from wearables.
- No health data written by the app to HealthKit or Health Connect.
- No ingest of metrics outside the MVP list above.

---

## 6. Offline Model

### 6.1 What Works Offline

| Feature | Offline Available |
|---|---|
| View cached daily quests | Yes |
| View cached workout plan | Yes |
| Log workout session and exercises | Yes |
| Mark quest as complete | Yes |
| Write journal entry | Yes |
| View cached weekly review | Yes |
| View cached health metrics | Yes |

### 6.2 What Does Not Work Offline

| Feature | Offline Available |
|---|---|
| AI proposal generation | No |
| Health sync | No |
| User authentication (first login) | No |
| Push notification delivery | No |
| Approving AI proposals (requires server write) | No |

### 6.3 Local Queue Behavior

Offline actions (workout logs, quest completions, journal entries) are written to a local queue. The queue is ordered (FIFO). On reconnection, the queue replays in order. Each item in the queue has:

- `id` — local UUID
- `action_type` — e.g., `log_exercise`, `complete_quest`, `save_journal`
- `payload` — serialized action data
- `created_at` — local timestamp
- `sync_status` — `pending` | `syncing` | `synced` | `failed`

User-entered logs are never silently discarded. If a queue item fails to sync after retry, it is marked `failed` and surfaced to the user.

### 6.4 Sync-on-Reconnect

When network becomes available:

1. App detects connectivity via `NetInfo`.
2. Queue is replayed in FIFO order.
3. Each item is submitted to the appropriate Supabase endpoint.
4. On success, item is marked `synced`.
5. On conflict (record already exists server-side), the server record is preferred for system-generated data; user-entered logs are not overwritten by server data.
6. On persistent failure (3 retries), item is marked `failed` and the user is notified.

### 6.5 Conflict Resolution

| Data Type | Conflict Rule |
|---|---|
| User-entered exercise log | Preserve local. Do not overwrite with server value. |
| Quest completion | Last-write wins (server timestamp). |
| Journal entry | Preserve local. If server version differs, flag as conflict and prompt user. |
| AI proposals | Server is authoritative. Local cache is display-only. |
| Health metrics | Backend wins (deduplication rule applies). |

### 6.6 Required UI Sync States

The app must display one of these states visibly:

| State | Display |
|---|---|
| `online` | No indicator (default) |
| `offline` | "You are offline — changes will sync when connected" banner |
| `syncing` | Activity indicator + "Syncing…" |
| `sync_failed` | "Some changes failed to sync" with retry option |
| `last_synced` | Timestamp shown in health section: "Last synced: [time]" |

---

## 7. Privacy Boundaries

### 7.1 Sensitive Data Categories

| Category | Examples | Treatment |
|---|---|---|
| Journal entries | Free-text daily journal | Not sent to AI by default; encrypted at rest |
| Relationship notes | Free-text contact notes | Not sent to AI by default; treated as private |
| Health metrics | Steps, sleep, active energy | Stored as normalized scalars only; no raw payloads |
| Auth credentials | Passwords, tokens | Never logged; managed by Supabase Auth |
| Personal identifiers | Name, email | Not included in AI input summaries |

### 7.2 AI Data Access Rules

By default, AI receives:
- Aggregated, anonymized-in-context metrics (totals, averages — not raw records)
- Goal descriptions (user-entered short text)
- Quest completion rates
- Workout plan structure and adherence

By default, AI does NOT receive:
- Journal text
- Relationship notes
- Raw health payloads
- Email or name

With explicit user opt-in, AI may receive:
- Journal text (for mood-aware daily plan generation)
- Relationship notes (for personalized relationship prompts)

Opt-in is per-session and must be re-confirmed if the user has not used the feature in 30 days.

### 7.3 Data Storage Rules

- Health data is stored as normalized scalar values only. Raw provider payloads (HealthKit `HKQuantitySample` objects, Health Connect `Record` JSON) are never persisted to the database.
- Audit logs (`audit_events`) must not contain free-text from journal entries, relationship notes, or health payloads. The `detail` column is structured JSON (key/value metadata only).
- `ai_recommendations.input_summary` must be structured. No raw user text is stored there.

### 7.4 Deletion Behavior

On user account deletion:
- All user rows across all tables are deleted (enforced by `ON DELETE CASCADE` from `users.id`).
- Supabase Auth user record is deleted.
- Storage objects (profile images, attachments) are deleted.
- Deletion is irreversible. A 7-day grace period with soft-delete is implemented before hard deletion.

### 7.5 Data Export

- Users may request a full data export.
- Export includes: goals, quests, workout logs, journal entries, health metrics, career data, relationship actions, weekly reviews.
- Export format: JSON.
- Export excludes: audit logs, internal sync metadata, AI prompt internals.
- Export is generated as a signed download URL valid for 24 hours.

### 7.6 Regulatory Positioning

- LevelUp is not a medical device.
- LevelUp is not a therapy or clinical care service.
- LevelUp does not diagnose, treat, or provide clinical recommendations.
- In-app language must not use clinical or diagnostic framing.
- Health data collected is for personal tracking purposes only.

---

## 8. Platform Capability Matrix

### 8.1 Platform Roles

| Layer | Primary Role |
|---|---|
| iPhone | Execution: workouts, health sync, quick logging, notifications |
| Android | Execution: workouts, health sync, quick logging, notifications |
| Web | Editing, dashboards, weekly planning, history review |

### 8.2 Feature Matrix

| Feature | iPhone | Android | Web |
|---|---|---|---|
| Health sync (HealthKit/Health Connect) | Yes | Yes | No |
| Push notifications | Yes | Yes | No (MVP) |
| Offline support | Yes | Yes | Partial (cached views only) |
| Background sync | No (MVP) | No (MVP) | No |
| Quick workout logging | Yes (optimized) | Yes (optimized) | Yes (basic) |
| Quest completion | Yes | Yes | Yes |
| Daily journal | Yes | Yes | Yes |
| Workout plan editing | Yes | Yes | Yes (preferred) |
| Weekly review and dashboard | Yes | Yes | Yes (preferred) |
| AI proposal review and approval | Yes | Yes | Yes |
| Career and leadership tracking | Yes | Yes | Yes |
| Relationship contact management | Yes | Yes | Yes (preferred) |
| Data export | Yes | Yes | Yes |

### 8.3 Platform-Specific Notes

**iPhone**
- HealthKit integration via `react-native-health` (Expo bare workflow or config plugin).
- Permissions requested on first entry to the health section.
- Push notifications via APNs, managed by Supabase or Expo Push Notification Service.

**Android**
- Health Connect integration via `react-native-health-connect` or equivalent SDK.
- Health Connect requires Android 13+ or the Health Connect companion app on Android 9–12.
- Push notifications via FCM, managed by Expo Push Notification Service.

**Web**
- No HealthKit or Health Connect access. Health section on web shows only data already synced to the backend.
- No native push notifications in MVP. In-app banners only.
- Offline on web: browser caches last-loaded data via React Query / local storage. Local write queue is not implemented on web in MVP — user is informed they must be online to log data.
- Web is the preferred surface for editing workout plans, reviewing weekly summaries, and managing career/relationship data due to larger screen real estate.

---

## 9. Non-Goals

- This is not a social network.
- This is not a medical or clinical application.
- This is not a real-time coaching service with human coaches.
- AI does not autonomously modify user plans.
- The app does not guarantee health data completeness or accuracy.
- Web does not replicate all native mobile capabilities.
