# LevelUp — Architecture Decision Log

**Format:** ID | Date | Status | Context | Decision | Consequences

---

## D001 — Expo + React Native for cross-platform client

**Date:** 2026-04-01  
**Status:** Accepted

**Context:**  
The product must run on iPhone, Android, and web from a single team. Maintaining three separate codebases is not viable for an MVP team. The product requires native device features (HealthKit, Health Connect, push notifications) that a pure web app cannot access.

**Decision:**  
Use Expo + React Native + Expo Router + TypeScript as the single client codebase. Platform-specific code is isolated to adapter files using Expo's file suffix convention (`.ios.ts`, `.android.ts`, `.web.ts`).

**Consequences:**
- One codebase, one deployment pipeline.
- Expo managed workflow reduces native configuration burden.
- Web support is available but is not a first-class parity target for native features.
- Some native modules require Expo bare workflow or config plugins. This is acceptable.
- React Native Web has limitations for complex layout. Web-specific screens may need additional CSS overrides.

---

## D002 — Supabase as full backend platform

**Date:** 2026-04-01  
**Status:** Accepted

**Context:**  
The product needs auth, relational data storage, RLS, file storage, and server-side logic. Building and operating a custom backend adds significant complexity for an MVP team.

**Decision:**  
Use Supabase for all backend concerns: Postgres with RLS, Auth (email/password + OAuth), Storage, and Edge Functions (Deno/TypeScript). No separate API server is built.

**Consequences:**
- Auth, database, storage, and functions are co-located under one platform.
- RLS is the primary access control layer — it must be defined correctly on every user table.
- Edge Functions replace custom API routes for AI calls, health ingest, and data export.
- Supabase-managed Postgres limits some advanced Postgres configurations. Acceptable for MVP.
- Supabase vendor dependency is real. Mitigation: standard Postgres SQL means migration away is possible if needed.

---

## D003 — AI is advisory-only; it does not autonomously mutate user data

**Date:** 2026-04-01  
**Status:** Accepted

**Context:**  
AI-generated content that silently modifies a user's plan undermines trust and user agency. Users need to feel in control of their coaching experience. Autonomous mutation also creates unpredictable system state.

**Decision:**  
AI outputs are stored as proposals with `status = 'pending'` in `ai_recommendations` before any user-visible state is changed. User must explicitly approve a proposal before derived records (quests, workout plans, etc.) are written. The `apply-ai-proposal` Edge Function enforces this gate.

**Consequences:**
- Every AI proposal type requires a defined approval UX flow.
- The approval step adds friction; this is intentional and acceptable.
- AI cannot be used to silently "optimize" a user's plan in the background.
- All AI proposal types (daily plan, workout suggestion, relationship prompts, weekly review, learning plan, leadership suggestions) must have explicit approval UI.
- The fallback path (template or last-approved plan) must be implemented before AI is enabled, not after.

---

## D004 — Backend (Supabase Postgres) is the system of record for all normalized health data

**Date:** 2026-04-01  
**Status:** Accepted

**Context:**  
HealthKit and Health Connect are device-local data stores. Their data is inconsistent across platforms, has different APIs, and cannot be accessed from web. Treating device APIs as the system of record would mean the web app has no access to health data, and cross-device consistency is impossible.

**Decision:**  
The `health_metrics` Postgres table is the system of record. Device APIs (HealthKit, Health Connect) are ingestion sources only. Normalized scalar values are written to `health_metrics` via the `ingest-health-metrics` Edge Function. Raw provider payloads are never persisted.

**Consequences:**
- Web can display health metrics (from the backend), even though it cannot directly access HealthKit or Health Connect.
- Health data is normalized at ingest time. Original raw payloads are discarded.
- Deduplication is enforced at the database layer via a unique constraint.
- Health data accuracy is bounded by what the device API provides at sync time. No guarantee of completeness.

---

## D005 — Web does not ingest health data from HealthKit or Health Connect

**Date:** 2026-04-01  
**Status:** Accepted

**Context:**  
HealthKit is iOS-only. Health Connect is Android-only. Neither has a browser API. Attempting to build a web health ingest path would require a custom native bridge or a third-party health aggregator, adding significant complexity.

**Decision:**  
The web platform's health adapter is a no-op stub. Web displays health metrics that have already been synced to the backend from mobile devices. No health sync UI is shown on web.

**Consequences:**
- Users who only use the web app will not see health data unless they have also synced from a mobile device.
- This is an acceptable limitation for MVP. It should be communicated in the platform capability matrix.
- No third-party health aggregator (e.g., Terra, Vital) is introduced in MVP.

---

## D006 — MVP avoids dependency on background sync

**Date:** 2026-04-01  
**Status:** Accepted

**Context:**  
Background app refresh on iOS is unreliable and throttled by the OS. Background sync on Android requires WorkManager integration and careful battery optimization handling. Implementing reliable background sync adds complexity and creates unpredictable data freshness guarantees.

**Decision:**  
MVP health sync is triggered only by: (1) app open / foreground, (2) manual user refresh, (3) post-workout trigger. No background sync process is implemented or promised. This is explicitly called out in the health sync section of the PRD and architecture docs.

**Consequences:**
- Health data is fresh only when the user opens the app.
- Users who open the app daily will have reasonably fresh data.
- If a user does not open the app, health data will not be updated.
- Background sync can be added in a future release without breaking existing schema (checkpoint model already supports it).

---

## D007 — AI outputs are stored as structured proposals before user approval

**Date:** 2026-04-01  
**Status:** Accepted

**Context:**  
Returning AI output directly to the client without persistence means proposals are lost if the app crashes, the user backgrounds it, or the AI call is retried. It also prevents auditability and versioning of AI outputs.

**Decision:**  
Every AI generation writes a record to `ai_recommendations` before the result is returned to the client. The client receives a `proposal_id` and fetches the proposal from the database. Proposals have explicit status transitions: `pending → approved | dismissed | expired`.

**Consequences:**
- All AI outputs are auditable and recoverable.
- Proposals can expire (48-hour TTL) without requiring client-side TTL logic.
- The approval flow has a clear server-side gate in `apply-ai-proposal`.
- Database storage of proposals adds a small per-proposal storage cost. Acceptable for MVP.
- Stale proposals (expired) are visible in audit logs but not surfaced to users.

---

## D008 — Sensitive free-text is not exposed to AI by default

**Date:** 2026-04-01  
**Status:** Accepted

**Context:**  
Journal entries and relationship notes are the most personal data in the system. Sending this data to a third-party AI model without explicit user consent is a privacy violation and a trust risk. Some users will never want this data used for AI personalization.

**Decision:**  
AI reads journal text and relationship notes only with explicit per-feature opt-in from the user. Opt-in is stored in `user_preferences`. It is not a one-time global toggle — it is per-feature (e.g., "use journal for daily plan"). Opt-in re-confirmation is required after 30 days of inactivity.

**Consequences:**
- AI personalization is less rich by default.
- Users who opt in get more contextual proposals.
- The `generate-ai-proposal` Edge Function must check `user_preferences` before including sensitive text in the prompt context.
- Audit logs must confirm whether sensitive text was included in any given proposal generation (as a boolean flag, not the text itself).

---

## D009 — Health metric deduplication via unique constraint on (user_id, metric_date, metric_type, source)

**Date:** 2026-04-01  
**Status:** Accepted

**Context:**  
Health sync can be triggered multiple times per day. Without deduplication, duplicate records accumulate and aggregations become incorrect. A simple `INSERT` is not safe for health metric ingest.

**Decision:**  
The `health_metrics` table has a `UNIQUE(user_id, metric_date, metric_type, source)` constraint. Ingest uses `INSERT ... ON CONFLICT (user_id, metric_date, metric_type, source) DO UPDATE SET value = GREATEST(EXCLUDED.value, health_metrics.value)`. For sleep and workout duration, GREATEST also applies. Client aggregates same-day samples before sending to avoid multiple records per sync batch.

**Consequences:**
- No duplicate health records possible at the database layer.
- "Higher value wins" on conflict is a deliberate choice: if a later sync has more complete data for the day, it wins. This may occasionally overwrite a lower early-day value with a higher end-of-day value, which is the correct behavior for daily totals.
- `source` is part of the key, so HealthKit and Health Connect records are stored independently if a user has both (unlikely but possible on some Android devices with HealthKit-equivalent apps).

---

## D010 — Offline queue replays in FIFO order; user-entered logs are never silently discarded

**Date:** 2026-04-01  
**Status:** Accepted

**Context:**  
Users logging workouts or journaling offline expect their data to be preserved. If the app discards offline entries on sync (e.g., because a server record exists), it destroys user trust.

**Decision:**  
The offline queue is FIFO. User-entered records (exercise logs, journal entries) are never overwritten by server state on sync. If a journal entry conflict is detected (content differs between local and server), the user is prompted to choose. Exercise logs use local UUIDs — since they are always user-created, server-side conflicts are structurally impossible unless the same record was submitted twice, in which case idempotency (same UUID) prevents duplication.

**Consequences:**
- Slightly more complex conflict resolution logic in the sync handler.
- User-entered data is preserved at the cost of occasional manual conflict resolution for journal entries.
- Exercise log idempotency requires that the local UUID is used as the server-side primary key on insert.

---

## D011 — LevelUp is not a medical, therapy, or diagnostic product

**Date:** 2026-04-01  
**Status:** Accepted

**Context:**  
The product includes mental health journaling, mood tracking, and health data ingestion. Without a clear boundary, feature requests and copy drift could push the product into clinical territory, creating regulatory exposure (HIPAA, MDR, FDA SaMD rules).

**Decision:**  
LevelUp is positioned strictly as a personal development and habit coaching tool. No diagnostic features are built. No clinical language is used in UI copy. No symptom tracking is implemented. Journal text is private and used only for personal reflection (and optionally for AI personalization). The product docs, onboarding, and marketing must not use terms like "therapy," "diagnosis," "treatment," "clinical," or "medical advice."

**Consequences:**
- Certain user requests (e.g., "track my anxiety levels," "set medication reminders") must be declined or redirected.
- The mental health domain is limited to journaling, mood check-in, and daily intention-setting.
- This decision protects the MVP from regulatory complexity that would be inappropriate at this stage.
- It must be re-evaluated if the product evolves to include clinical partnerships or therapeutic content.

---

## D012 — plan_versions table stores immutable snapshots of approved plans

**Date:** 2026-04-01  
**Status:** Accepted

**Context:**  
Users may approve a workout plan, log sessions against it, and then modify or replace the plan. Without versioning, historical session logs lose their reference context.

**Decision:**  
When a plan is approved (via `apply-ai-proposal` or direct user edit), a snapshot is written to `plan_versions` with a monotonically incrementing version number per user. Active sessions reference the plan version at the time of the session. `workout_plan_days` and `workout_plan_exercises` represent the current active plan; plan snapshots preserve history.

**Consequences:**
- Historical workout adherence can be calculated against the plan that was active at the time.
- Plan version snapshots increase storage usage slightly. Acceptable for MVP.
- Plan version logic must be included in the `apply-ai-proposal` Edge Function.
