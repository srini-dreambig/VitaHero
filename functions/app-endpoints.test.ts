// Every call the Android and iOS apps make, against a real Postgres, as the
// person who actually makes it.
//
// live-routes.test.ts sweeps the app's GETs, but as one guardian, bare, and
// with no surface on the session. That leaves three holes, and the dietician
// kids list fell through all of them:
//
//   * A dietician or clinician route asked by a guardian stops at "not your
//     view" — a 403 — before its SQL runs. The sweep reported it as healthy.
//   * A session with no surface is refused by every app-only route, again
//     before any query.
//   * A route that reads ?kid_id= or ?school_id= answers 400 when asked bare,
//     so the query the screen really sends was never executed.
//
// So this signs in a parent, a physician and a dietician on the app surface,
// reads every call site out of both apps' sources (method and path), asks each
// with real ids and the query parameters the screens send, and asserts the one
// thing that matters before release: nothing answers 500. Writes go in with an
// empty body, which every handler must refuse with a 4xx rather than crash on;
// the database is a throwaway created for this file.

import { afterAll, beforeAll, describe, expect, test, mock } from "bun:test";
import { readFileSync, readdirSync, statSync } from "node:fs";
import { join } from "node:path";
import pg from "pg";
import type { Sql } from "./common";
import { serialQuery } from "./pgserial";
import type { Actor } from "./schools";
import { SCHEMA_STEPS } from "./index";
import { migrate } from "./migrate";
import { createSchool, setClasses } from "./schools";
import { commitRoster } from "./roster";
import {
  createCamp, buildCampRoster, listParticipants, addStaffMember, assignCampStaff,
} from "./camps";
import { upsertDietician, setDieticianSchool } from "./dietician";
import { DESIGNED_CHECKS } from "./clinical";

const URL = process.env.TEST_DATABASE_URL;
const suite = URL ? describe : describe.skip;

type Call = { method: string; path: string; from: string };

function walk(dir: string, ext: string, out: string[] = []): string[] {
  for (const name of readdirSync(dir)) {
    const p = join(dir, name);
    if (statSync(p).isDirectory()) walk(p, ext, out);
    else if (p.endsWith(ext)) out.push(p);
  }
  return out;
}

function verb(helper: string): string {
  const h = helper.toLowerCase();
  for (const v of ["delete", "patch", "put", "post"]) if (h.startsWith(v)) return v.toUpperCase();
  return "GET";
}

/** Android: http.get("$base/api/…"), getOr("/api/…"), postFor(…), postResult(…). */
function androidCalls(): Call[] {
  const out: Call[] = [];
  for (const f of walk("../android/app/src/main/java", ".kt")) {
    const src = readFileSync(f, "utf8");
    const re = /\b(get|post|put|patch|delete)\w*\(\s*"(?:\$\{?\w+\}?)?(\/api\/[^"?]*)/g;
    for (const m of src.matchAll(re)) {
      const path = m[2].replace(/\$\{[^}]*\}/g, "sample").replace(/\$\w+/g, "sample");
      out.push({ method: verb(m[1]), path, from: "android" });
    }
  }
  return out;
}

/** iOS: api.get("/api/…"), getList(…), post(…), delete(…), with \(x) interpolation. */
function iosCalls(): Call[] {
  const out: Call[] = [];
  for (const f of walk("../ios/VitaHero", ".swift")) {
    const src = readFileSync(f, "utf8");
    const re = /\b(get|getList|post|put|patch|delete)\(\s*"(\/api\/[^"?]*)/g;
    for (const m of src.matchAll(re)) {
      const path = m[2].replace(/\\\([^)]*\)/g, "sample");
      out.push({ method: verb(m[1]), path, from: "ios" });
    }
  }
  return out;
}

function allCalls(): Call[] {
  const seen = new Map<string, Call>();
  for (const c of [...androidCalls(), ...iosCalls()]) {
    const k = c.method + " " + c.path;
    const prev = seen.get(k);
    seen.set(k, prev ? { ...prev, from: prev.from === c.from ? c.from : "both" } : c);
  }
  // Reads first, then writes, deletes last: a DELETE /api/kids/<id> that
  // succeeds would otherwise take the sample child out from under the reads.
  // Logout goes last of all: it ends the parent's session, and every call
  // after it would only be measuring a 401.
  const rank = (c: Call) =>
    c.path === "/api/auth/logout" ? 3 : c.method === "GET" ? 0 : c.method === "DELETE" ? 2 : 1;
  return [...seen.values()].sort((a, b) =>
    rank(a) - rank(b) || a.path.localeCompare(b.path));
}

type Role = "parent" | "physician" | "dietician";
function roleFor(path: string): Role {
  if (path.startsWith("/api/dietician/")) return "dietician";
  if (path.startsWith("/api/admin/")) return "physician";
  return "parent";
}

let live: Sql | null = null;
mock.module("@neondatabase/serverless", () => ({
  neon: () => {
    const proxy: any = (s: TemplateStringsArray | string, ...v: unknown[]) => {
      if (!live) throw new Error("database not ready");
      return (live as any)(s, ...v);
    };
    proxy.query = (t: string, p: unknown[]) => {
      if (!live) throw new Error("database not ready");
      return live.query(t, p);
    };
    return proxy;
  },
}));
const { default: worker } = await import("./index");
const ENV = {
  DATABASE_URL: "postgres://live",
  ADMIN_API_KEY: "test-admin-key",
  TWILIO_ACCOUNT_SID: "",
  TWILIO_AUTH_TOKEN: "",
};

function neonShim(c: pg.Client): Sql {
  const send = serialQuery(c);
  const fn: any = (strings: TemplateStringsArray | string, ...values: unknown[]) => {
    if (typeof strings === "string") throw new Error("sql(identifier) is not supported");
    let text = "";
    const params: unknown[] = [];
    for (let i = 0; i < strings.length; i++) {
      text += strings[i];
      if (i < values.length) { params.push(values[i]); text += "$" + params.length; }
    }
    return send(text, params);
  };
  fn.query = (t: string, p: unknown[]) => send(t, p);
  return fn as Sql;
}

const OPS: Actor = { profileId: "ph_ops", name: "Ops", role: "SUPERADMIN", schoolId: null };
let client: pg.Client;
let sql: Sql;
let campId = "", kidId = "", schoolId = "";
const tokens: Record<Role, string> = { parent: "", physician: "", dietician: "" };

async function signIn(role: Role, profileId: string): Promise<void> {
  const token = `tok_app_endpoints_${role}_` + "x".repeat(32);
  await sql`
    INSERT INTO vita_hero.sessions (token, profile_id, expires_at, device, surface)
    VALUES (${token}, ${profileId}, ${new Date(Date.now() + 86_400_000).toISOString()},
            'test', 'app')`;
  await sql`UPDATE vita_hero.profiles SET session_token = ${token}, is_logged_in = true
            WHERE id = ${profileId}`;
  tokens[role] = token;
}

function withRealIds(path: string): string {
  let p = path;
  if (p.includes("/camps/")) p = p.replace(/\bsample\b/, campId);
  return p.replace(/\bsample\b/g, kidId);
}

/** The query string the screens send; handlers ignore what they do not read. */
function withQuery(path: string): string {
  const q = new URLSearchParams({ kid_id: kidId, school_id: schoolId, camp_id: campId });
  return path + "?" + q.toString();
}

async function ask(method: string, path: string, role: Role): Promise<{ status: number; body: string }> {
  const init: RequestInit = {
    method,
    headers: { Authorization: "Bearer " + tokens[role], "Content-Type": "application/json" },
  };
  if (method !== "GET" && method !== "DELETE") init.body = "{}";
  const res = await worker.fetch(new Request("https://api.test" + path, init), ENV as never);
  const body = (await res.text()).slice(0, 300);
  if (process.env.SHOW_STATUS) console.log(`STATUS ${res.status} ${method} ${path} ${res.status >= 400 ? body.slice(0, 120) : ""}`);
  return { status: res.status, body };
}

suite("every app call answers without a 500, as the person who makes it", () => {
  beforeAll(async () => {
    if (!URL) return;
    const admin = new pg.Client({ connectionString: URL });
    await admin.connect();
    await admin.query("DROP DATABASE IF EXISTS vh_app_endpoints");
    await admin.query("CREATE DATABASE vh_app_endpoints");
    await admin.end();
    const u = new globalThis.URL(URL);
    u.pathname = "/vh_app_endpoints";
    client = new pg.Client({ connectionString: u.toString() });
    await client.connect();
    sql = neonShim(client);
    live = sql;
    await migrate(sql, SCHEMA_STEPS, []);

    const school = await createSchool(sql, OPS, {
      name: "Silver Oaks", city: "Hyderabad", checksOffered: [...DESIGNED_CHECKS],
    });
    schoolId = school.school.id;
    const ADMIN: Actor = { profileId: "ph_head", name: "Asha", role: "SCHOOL_ADMIN", schoolId };
    const doc = await addStaffMember(sql, OPS, schoolId, {
      name: "Dr Rao", phone: "9123455001", role: "PHYSICIAN",
    });
    await setClasses(sql, OPS, schoolId, { grades: ["Class 5"], sections: ["A"] });
    await commitRoster(sql, ADMIN, schoolId, {
      rows: [{
        name: "Aarav Sharma", studentRef: "2026/0412", grade: "Class 5", section: "A",
        gender: "Male", dob: "2016-03-14", guardianName: "Rahul Sharma",
        guardianPhone: "9876543210",
      }],
    });
    const camp = await createCamp(sql, ADMIN, schoolId, {
      title: "Annual Health Camp", date: "2026-08-01", time: "09:00",
      venue: "School hall", checks: [...DESIGNED_CHECKS], grades: ["Class 5"],
    });
    campId = camp.camp.id;
    await buildCampRoster(sql, ADMIN, campId);
    await assignCampStaff(sql, ADMIN, campId, { profileId: doc.staff.profileId, staffRole: "PHYSICIAN" });
    const parts = await listParticipants(sql, ADMIN, campId, {});
    kidId = parts.participants[0].kidId;

    const diet = await upsertDietician(sql, OPS, {
      name: "Meera Iyer", phone: "9123455002", qualification: "RD", city: "Hyderabad",
    });
    await setDieticianSchool(sql, OPS, diet.id, schoolId, true);

    const g = await sql`SELECT profile_id FROM vita_hero.kids WHERE id = ${kidId}`;
    await signIn("parent", g[0].profile_id as string);
    await signIn("physician", doc.staff.profileId);
    await signIn("dietician", diet.profileId);
  });
  afterAll(async () => { if (client) await client.end(); });

  test("both apps' call sites were found", () => {
    const a = androidCalls(), i = iosCalls();
    expect(a.length).toBeGreaterThan(60);
    expect(i.length).toBeGreaterThan(30);
  });

  test("each signed-in role reaches its own home screen", async () => {
    expect((await ask("GET", "/api/auth/me", "parent")).status).toBe(200);
    expect((await ask("GET", "/api/admin/my-camps", "physician")).status).toBe(200);
    expect((await ask("GET", "/api/dietician/schools", "dietician")).status).toBe(200);
  });

  test("the dietician kids list loads, plain and searched", async () => {
    for (const q of ["", "&q=aar", "&q=zz"]) {
      const r = await ask("GET", `/api/dietician/children?school_id=${schoolId}${q}`, "dietician");
      expect(r.status, r.body).toBe(200);
    }
    const r = await ask("GET", `/api/dietician/children?school_id=${schoolId}`, "dietician");
    const kids = JSON.parse(r.body).children ?? JSON.parse(r.body);
    expect(JSON.stringify(kids)).toContain("Aarav");
  });

  for (const c of allCalls()) {
    const role = roleFor(c.path);
    test(`${c.from} ${c.method} ${c.path} (${role})`, async () => {
      const bare = withRealIds(c.path);
      for (const p of c.method === "GET" ? [bare, withQuery(bare)] : [bare]) {
        const r = await ask(c.method, p, role);
        expect(r.status, `${c.method} ${p} answered ${r.status}: ${r.body}`).not.toBe(500);
      }
    });
  }
});
