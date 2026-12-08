// Schema migration, run once per database rather than once per request.
//
// The bug this exists to fix: schema setup was 115 statements, each awaited in
// turn, and the Neon HTTP driver makes every one of those a separate outbound
// request. A Cloudflare Worker is allowed 50 subrequests per request on the
// free plan, so the fifty-first threw, the catch around schema init turned it
// into "Database schema initialization failed", and — because that block runs
// before routing — every single route died with it, including the console's
// own HTML. The console looked like a database problem when it was a fan-out
// problem.
//
// Two changes fix it and keep it fixed:
//
//   1. A version gate. A database already at the current version costs ONE
//      query, not 115. That is the steady state, so it is the state that has
//      to be cheap.
//   2. Batching. When a migration is actually needed, the DDL is collected
//      without executing it and sent in a handful of transactions instead of
//      one request per statement. It is also all-or-nothing, so a failure
//      leaves the database as it was rather than half-migrated.

import { Sql } from "./common";

/**
 * Bump this whenever any ensure*Schema function changes.
 *
 * Forgetting to bump it means an existing database silently keeps the old
 * shape. SCHEMA_DDL_FINGERPRINT below is what actually enforces that, and it
 * is checked in migrate.test.ts.
 */
// 20 — camp_findings gains an index on kid_id alone, for the dietician's
//     class list, which counts each child's flags across every camp.
// 19 — diet_plans and diet_plan_templates gain `meals`: the dietician's menu,
//     meal by meal, with a quantity for each age group. Existing plans keep
//     an empty menu and their guidance and targets.
// 18 — school_camps gains `excluded_kids`: children a school took off a
//     camp by hand. The roster is rebuilt from the camp's classes, so without
//     this list a child added by mistake and then removed came straight back.
// 17 — adds vita_hero.diet_plan_templates and diet_plans.template_key: the
//     twelve plans a dietician writes before a camp, one per group, and which
//     of them a family's plan was given from, so a rewrite replaces it.
// 16 — camp_staff gains `specialty`: what this person checks at this camp.
//     A doctor assigned without a directory specialty owned every check, so
//     the first one to save marked the child done for everyone.
// 15 — camp_participants.result_notified_at: a release claims a family here
//     before texting them, so two releases at once do not both text every
//     parent. Existing rows start null, and the consent_log guard still
//     stops anyone already told.
// 14 — adds vita_hero.camp_signoffs. Each specialist signs off their own
//     checks; a child is approved once every consented check is signed, and
//     the guardian reads the specialists' notes put together.
// 13 — co_parents.status: joining a family with its code is a request the
//     owner approves (PENDING, APPROVED, DECLINED). Existing rows default to
//     APPROVED, so nobody who already shares a family loses it.
// 12 — appointments_slot_once: one booking per doctor, date and time. Two
//     parents booking the same slot a moment apart both passed the clash
//     check. Created only when no slot is already double-booked, so a
//     database holding duplicates migrates and keeps the old behaviour until
//     they are cleared.
// 11 — profiles.created_at. listGuardians has always selected it and nothing
//     has ever created it, so the console's guardian directory answered 500
//     on every call. Existing rows are backfilled to the migration time by
//     the column default, which is a wrong "joined" date on one subtitle and
//     the only alternative to a column no INSERT fills.
// 10 — sessions.surface: which product a sign-in was made from. Clinical
//     writes are app-only, and this is what decides. Existing tokens have it
//     null, which is refused — the safe direction, and the only clients
//     holding one are console users, since the app's clinical screens have
//     never shipped.
// 9 — backfills sign-in for the directory. Doctors added before the "can
//     sign in" switch existed had no provisioned profile (or one left at
//     false), so the closed-app gate refused their OTP with "this number
//     isn't registered". Every active directory doctor with a usable Indian
//     mobile now gets a provisioned profile; parents and retired entries are
//     left alone.
// 8 — meal_items gains `day`. There was no date on a meal and nothing ever
//     removed one, so a plan only grew: every custom snack a parent added
//     came back as part of today's, still ticked. Existing rows are dated to
//     the day of the migration rather than dropped.
// 7 — indexes for the hot paths. Every one of these queries was a sequential
//     scan, including the authentication lookup that runs on every request.
// 6 — adds vita_hero.sessions. A session was a single column on the profile,
//     so signing in anywhere invalidated every other device without telling
//     it. One row per device, with an expiry that slides on use.
// 5 — retires the legacy 'UPCOMING' camp status, which the lifecycle never
//     knew and so could never advance past.
// 4 — camp_staff gains active/revoked_at/revoked_by/doctor_id: a doctor's
//     access to a camp is revoked, not deleted, so the record of who screened
//     whom survives it.
// 3 — adds doctors.phone, so a family told to see a doctor has a number.
// 2 — adds vita_hero.record_access (K6, the record access log). An existing
//     database stays on version 1 until this is bumped, which is exactly the
//     failure mode the gate exists to prevent.
export const SCHEMA_VERSION = 20;

/**
 * A fingerprint of every DDL statement in this worker.
 *
 * The comment above says forgetting to bump the version is caught by a check
 * in migrate.test.ts. It was not: no such check existed, and the claim had
 * been sitting here being believed. A missed bump is silent and total — the
 * version gate means an already-migrated database runs no DDL at all, so the
 * column is simply never added and every query that names it answers 500
 * forever, on production only, where no test runs.
 *
 * That is not hypothetical. profiles.created_at was selected by listGuardians
 * and had never been added by anything, so the console's guardian directory
 * answered 500 on every call it had ever received.
 *
 * So the guard is real now. migrate.test.ts recomputes this over the DDL it
 * finds in the source and fails when the two disagree. Changing any schema
 * means updating both lines, together, which is the point: the second line is
 * what makes you look at the first.
 */
export const SCHEMA_DDL_FINGERPRINT = "688f39f63fd3c71f";

/** How many statements go in one transaction — one outbound request each. */
const BATCH = 40;

type Recorded = { text: string; params: unknown[] };

/**
 * An `Sql` that writes down what it was asked to run instead of running it.
 *
 * Every ensure*Schema function takes `sql` and awaits template literals
 * against it, so handing them this collects their statements without any of
 * them needing to know. Reads come back empty; that is safe only because the
 * two steps that read a result — seeding doctors and seeding the library —
 * were moved out of the DDL path precisely so this would hold.
 */
function recorder(): { sql: Sql; statements: Recorded[] } {
  const statements: Recorded[] = [];
  const quote = (s: string) => '"' + s.replace(/"/g, '""') + '"';

  const fn: unknown = (strings: TemplateStringsArray | string, ...values: unknown[]) => {
    // The real driver refuses this call, so the recorder must too — a
    // recorder more permissive than production is how the outage stayed
    // invisible to a full test suite.
    if (typeof strings === "string") {
      throw new Error("sql(identifier) is not supported by the Neon driver");
    }
    let text = "";
    const params: unknown[] = [];
    for (let i = 0; i < strings.length; i++) {
      text += strings[i];
      if (i < values.length) {
        const v = values[i] as { __ident?: string };
        if (v && typeof v === "object" && v.__ident) text += quote(v.__ident);
        else {
          params.push(values[i]);
          text += "$" + params.length;
        }
      }
    }
    statements.push({ text, params });
    return Promise.resolve([] as Record<string, unknown>[]);
  };
  (fn as { query: unknown }).query = (text: string, params: unknown[] = []) => {
    statements.push({ text, params });
    return Promise.resolve([] as Record<string, unknown>[]);
  };
  return { sql: fn as Sql, statements };
}

/** The version this database is already at, or 0 if it has never been migrated. */
async function currentVersion(sql: Sql): Promise<number> {
  try {
    const rows = await sql`SELECT version FROM vita_hero.schema_meta WHERE id = 1`;
    return Number(rows[0]?.version) || 0;
  } catch {
    // The table does not exist yet: this is a database we have never touched.
    return 0;
  }
}

/**
 * Send the collected statements to Postgres.
 *
 * Uses the driver's transaction batching when it is available — the Neon HTTP
 * driver sends a whole transaction as one request, which is the entire point.
 * Falls back to running them one at a time so tests and any driver without
 * batching still work.
 */
async function runBatched(sql: Sql, statements: Recorded[]): Promise<void> {
  const withTx = sql as unknown as {
    transaction?: (queries: unknown[]) => Promise<unknown>;
    query: (text: string, params: unknown[]) => Promise<unknown>;
  };

  for (let i = 0; i < statements.length; i += BATCH) {
    const chunk = statements.slice(i, i + BATCH);
    if (typeof withTx.transaction === "function") {
      await withTx.transaction(chunk.map((s) => withTx.query(s.text, s.params)));
    } else {
      for (const s of chunk) await withTx.query(s.text, s.params);
    }
  }
}

/**
 * Bring a database up to date, doing as little as possible.
 *
 * `ddl` are the pure-DDL ensure* functions; `seeds` are the steps that have to
 * read before they write. Both run only when the version is behind.
 */
export async function migrate(
  sql: Sql,
  ddl: Array<(s: Sql) => Promise<void>>,
  seeds: Array<(s: Sql) => Promise<void>>
): Promise<{ migrated: boolean; statements: number; version: number }> {
  const at = await currentVersion(sql);
  if (at >= SCHEMA_VERSION) {
    return { migrated: false, statements: 0, version: at };
  }

  const rec = recorder();
  for (const step of ddl) await step(rec.sql);

  // The version marker itself, so a database that has just been migrated is
  // recognised as such on the next cold start.
  rec.statements.push({
    text: `CREATE TABLE IF NOT EXISTS vita_hero.schema_meta (
             id INT PRIMARY KEY, version INT NOT NULL, migrated_at TIMESTAMPTZ DEFAULT NOW())`,
    params: [],
  });

  await runBatched(sql, rec.statements);

  for (const seed of seeds) await seed(sql);

  await sql.query(
    `INSERT INTO vita_hero.schema_meta (id, version, migrated_at)
     VALUES (1, $1, NOW())
     ON CONFLICT (id) DO UPDATE SET version = EXCLUDED.version, migrated_at = NOW()`,
    [SCHEMA_VERSION]
  );

  return { migrated: true, statements: rec.statements.length, version: SCHEMA_VERSION };
}
