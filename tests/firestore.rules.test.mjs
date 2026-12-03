import { readFile } from "node:fs/promises";
import { after, afterEach, before, describe, test } from "node:test";

import {
  assertFails,
  assertSucceeds,
  initializeTestEnvironment,
} from "@firebase/rules-unit-testing";
import {
  Timestamp,
  deleteDoc,
  doc,
  getDoc,
  getDocs,
  collection,
  setDoc,
  serverTimestamp,
  updateDoc,
} from "firebase/firestore";

const projectId = "demo-frequencia-ufmg";
let testEnv;

before(async () => {
  testEnv = await initializeTestEnvironment({
    projectId,
    firestore: {
      host: "127.0.0.1",
      port: 8080,
      rules: await readFile(new URL("../firestore.rules", import.meta.url), "utf8"),
    },
  });
});

afterEach(async () => testEnv.clearFirestore());
after(async () => testEnv.cleanup());

const dbFor = (userId) => testEnv.authenticatedContext(userId).firestore();
const anonymousDb = () => testEnv.unauthenticatedContext().firestore();
const coursePath = (userId, courseId = "dcc203") =>
  `users/${userId}/courses/${courseId}`;
const meetingPath = (userId, meetingId = "monday-0800") =>
  `${coursePath(userId)}/meetings/${meetingId}`;
const sessionPath = (userId, sessionId = "2026-08-03") =>
  `${coursePath(userId)}/sessions/${sessionId}`;
const academicDatePath = (userId, dateId = "moodle-910") =>
  `${coursePath(userId)}/academicDates/${dateId}`;
const materialCatalogPath = (userId, catalogId = "current") =>
  `${coursePath(userId)}/materialCatalog/${catalogId}`;
const teachingPlanPath = (userId, planId = "current") =>
  `${coursePath(userId)}/teachingPlans/${planId}`;
const logPath = (userId, logId = "log-1") =>
  `users/${userId}/logs/${logId}`;

const createdAt = Timestamp.fromDate(new Date("2026-07-01T12:00:00Z"));
const updatedAt = Timestamp.fromDate(new Date("2026-07-02T12:00:00Z"));

const course = (overrides = {}) => ({
  schemaVersion: 1,
  code: "DCC203",
  name: "Programação Orientada a Objetos",
  workload: 60,
  term: "2026-2",
  startsOn: null,
  endsOn: null,
  createdAt,
  updatedAt,
  ...overrides,
});

const meeting = (overrides = {}) => ({
  schemaVersion: 1,
  weekday: 1,
  startMinutes: 480,
  endMinutes: 580,
  lessonCount: 2,
  callCount: 1,
  createdAt,
  updatedAt,
  ...overrides,
});

const session = (overrides = {}) => ({
  schemaVersion: 1,
  startsAt: Timestamp.fromDate(new Date("2026-08-03T11:00:00Z")),
  endsAt: Timestamp.fromDate(new Date("2026-08-03T13:00:00Z")),
  lessonCount: 2,
  callCount: 1,
  firstPing: null,
  secondPing: null,
  attendanceStatus: null,
  absences: null,
  calendarStatus: "scheduled",
  assessmentTitle: null,
  createdAt,
  updatedAt,
  ...overrides,
});

const academicDate = (overrides = {}) => ({
  schemaVersion: 1,
  title: "Trabalho prático 1",
  dueAt: Timestamp.fromDate(new Date("2026-10-22T23:00:00Z")),
  kind: "assignment",
  source: "moodle",
  sourceId: "910",
  createdAt,
  updatedAt,
  ...overrides,
});

const materialCatalog = (overrides = {}) => ({
  schemaVersion: 1,
  term: "2026-2",
  status: "found",
  moodleCourseId: "3701",
  candidateCount: 1,
  metaturmaCandidateCount: 0,
  materialsJson: '[{"source_id":"101"}]',
  contentHash: "a".repeat(64),
  createdAt,
  updatedAt,
  ...overrides,
});

const teachingPlan = (overrides = {}) => ({
  schemaVersion: 1,
  source: "ufmg_diario",
  sourceId: "701",
  confidence: "authoritative",
  planJson: '{"source":"ufmg_diario"}',
  contentHash: "a".repeat(64),
  collectedAt: updatedAt,
  createdAt,
  updatedAt,
  ...overrides,
});

const operationalLog = (overrides = {}) => ({
  schemaVersion: 1,
  occurredAt: serverTimestamp(),
  expiresAt: Timestamp.fromDate(new Date(Date.now() + 30 * 24 * 60 * 60 * 1000)),
  level: "error",
  event: "app_exception",
  entryPoint: "client",
  platform: "web",
  correlationId: "operation-42",
  operation: "firestore_course_save",
  outcome: "failed",
  durationMs: 125,
  screen: null,
  action: null,
  failureCode: null,
  errorType: "FirebaseException",
  errorCode: "permission-denied",
  errorMessage: "The caller does not have permission.",
  errorDetails: null,
  fatal: false,
  ...overrides,
});

function withoutField(data, field) {
  const copy = { ...data };
  delete copy[field];
  return copy;
}

async function seed(path, data) {
  await testEnv.withSecurityRulesDisabled(async (context) => {
    await setDoc(doc(context.firestore(), path), data);
  });
}

describe("tenant isolation", () => {
  test("owner can create, read, list, update, and delete a course", async () => {
    const db = dbFor("alice");
    const reference = doc(db, coursePath("alice"));

    await assertSucceeds(setDoc(reference, course()));
    await assertSucceeds(getDoc(reference));
    await assertSucceeds(getDocs(collection(db, "users/alice/courses")));
    await assertSucceeds(updateDoc(reference, { name: "POO" }));
    await assertSucceeds(deleteDoc(reference));
  });

  test("anonymous and other users cannot access a tenant", async () => {
    await seed(coursePath("alice"), course());

    await assertFails(getDoc(doc(anonymousDb(), coursePath("alice"))));
    await assertFails(setDoc(doc(anonymousDb(), coursePath("alice")), course()));
    await assertFails(getDoc(doc(dbFor("bob"), coursePath("alice"))));
    await assertFails(setDoc(doc(dbFor("bob"), coursePath("alice")), course()));
  });

  test("applies tenant isolation to meetings and sessions", async () => {
    await seed(coursePath("alice"), course());
    await seed(meetingPath("alice"), meeting());
    await seed(sessionPath("alice"), session());
    const alice = dbFor("alice");
    const bob = dbFor("bob");

    await assertSucceeds(getDoc(doc(alice, meetingPath("alice"))));
    await assertSucceeds(updateDoc(doc(alice, meetingPath("alice")), { endMinutes: 600 }));
    await assertSucceeds(getDoc(doc(alice, sessionPath("alice"))));
    await assertFails(getDoc(doc(bob, meetingPath("alice"))));
    await assertFails(updateDoc(doc(bob, sessionPath("alice")), { absences: 1 }));
    await assertSucceeds(deleteDoc(doc(alice, sessionPath("alice"))));
  });

  test("unknown documents stay denied even for their tenant", async () => {
    const db = dbFor("alice");

    await assertFails(setDoc(doc(db, "users/alice"), { schemaVersion: 1 }));
    await assertFails(
      setDoc(doc(db, "users/alice/private/anything"), { schemaVersion: 1 }),
    );
  });
});

describe("course documents", () => {
  test("accepts explicit course modes and rejects contradictory policies", async () => {
    const db = dbFor("alice");
    for (const modality of ["online", "in_person"]) {
      await assertSucceeds(setDoc(doc(db, coursePath("alice", modality)),
        course({ modality, attendancePolicy: "no_call" })));
    }
    for (const value of [
      { modality: "online", attendancePolicy: "required" },
      { modality: "unknown", attendancePolicy: "no_call" },
      { modality: "in_person", attendancePolicy: "unknown" },
    ]) {
      await assertFails(setDoc(doc(db, coursePath("alice", "invalid-policy")), course(value)));
    }
  });
  test("reject malformed shapes, values, and audit timestamps", async () => {
    const db = dbFor("alice");
    const invalidDocuments = [
      course({ schemaVersion: 2 }),
      course({ code: "" }),
      course({ code: " DCC203" }),
      course({ code: "x".repeat(33) }),
      course({ name: "POO " }),
      course({ name: "x".repeat(161) }),
      course({ workload: 0 }),
      course({ term: "2026/2" }),
      course({ startsOn: createdAt, endsOn: null }),
      course({ startsOn: updatedAt, endsOn: createdAt }),
      course({ createdAt: updatedAt, updatedAt: createdAt }),
      withoutField(course(), "name"),
      { ...course(), ownerId: "alice" },
      { ...course(), workload: "60" },
    ];

    for (const [index, data] of invalidDocuments.entries()) {
      await assertFails(setDoc(doc(db, coursePath("alice", `invalid-${index}`)), data));
    }
  });

  test("accepts a complete date range and the legacy shape", async () => {
    const db = dbFor("alice");
    await assertSucceeds(
      setDoc(
        doc(db, coursePath("alice", "dated")),
        course({ startsOn: createdAt, endsOn: updatedAt }),
      ),
    );
    const legacy = withoutField(withoutField(course(), "startsOn"), "endsOn");
    await assertSucceeds(setDoc(doc(db, coursePath("alice", "legacy")), legacy));
  });

  test("preserves creation time and prevents audit time rollback", async () => {
    await seed(coursePath("alice"), course());
    const reference = doc(dbFor("alice"), coursePath("alice"));

    await assertFails(updateDoc(reference, { createdAt: updatedAt }));
    await assertFails(updateDoc(reference, { updatedAt: createdAt }));
    await assertFails(updateDoc(reference, { ownerId: "alice" }));
  });
});

describe("operational logs", () => {
  test('course sync state is bounded, owned and removable with a course', async()=>{
    const path='users/alice/courses/poo/syncState/plan';
    const state={stateJson:JSON.stringify({source_key:'2026-2:123',manual_confirmed:true})};
    await assertSucceeds(setDoc(doc(dbFor('alice'),path),state));
    await assertSucceeds(getDoc(doc(dbFor('alice'),path)));
    await assertFails(getDoc(doc(dbFor('bob'),path)));
    await assertFails(setDoc(doc(dbFor('bob'),path),state));
    await assertFails(setDoc(doc(dbFor('alice'),path),{stateJson:'x'.repeat(64001)}));
    await assertFails(setDoc(doc(dbFor('alice'),'users/alice/courses/poo/syncState/unknown'),state));
    await assertSucceeds(setDoc(doc(dbFor('alice'),'users/alice/courses/poo/syncState/planPreference'),state));
    await assertSucceeds(deleteDoc(doc(dbFor('alice'),path)));
  });

  test("sync jobs are bounded and isolated", async () => {
    const path = 'users/alice/syncJobs/current';
    const value = {stateJson: JSON.stringify({status:'queued',operation_id:'sync-test123'})};
    await assertSucceeds(setDoc(doc(dbFor('alice'),path),value));
    await assertSucceeds(getDoc(doc(dbFor('alice'),path)));
    await assertFails(getDoc(doc(dbFor('bob'),path)));
    await assertFails(setDoc(doc(dbFor('bob'),path),value));
    await assertFails(setDoc(doc(dbFor('alice'),path),{...value,password:'no'}));
    await assertFails(setDoc(doc(dbFor('alice'),path),{stateJson:'x'.repeat(750001)}));
    await assertFails(setDoc(doc(dbFor('alice'),'users/alice/syncJobs/other'),value));
    await assertFails(deleteDoc(doc(dbFor('bob'),path)));
    await assertSucceeds(deleteDoc(doc(dbFor('alice'),path)));
  });

  test("sync progress is bounded and isolated by user", async () => {
    const path = "users/alice/syncProgress/current";
    const progress = {
      operationId: "sync-test123", status: "running", stage: "siga", completed: 0,
      reviewRequired: 0, failureCode: "", startedAt: createdAt, updatedAt,
    };
    await assertSucceeds(setDoc(doc(dbFor("alice"), path), progress));
    await assertSucceeds(getDoc(doc(dbFor("alice"), path)));
    await assertFails(getDoc(doc(dbFor("bob"), path)));
    await assertFails(setDoc(doc(dbFor("bob"), path), progress));
    await assertFails(setDoc(doc(dbFor("alice"), path), {...progress, completed: 4}));
    await assertFails(setDoc(doc(dbFor("alice"), path), {...progress, password: "no"}));
    await assertFails(setDoc(doc(dbFor("alice"), "users/alice/syncProgress/other"), progress));
    await assertFails(deleteDoc(doc(dbFor("bob"), path)));
    await assertSucceeds(deleteDoc(doc(dbFor("alice"), path)));
  });

  test("moodle calendar checkpoints are bounded, term-scoped and isolated by user", async () => {
    const path = "users/alice/moodleCalendarState/2026-2";
    const state = {stateJson: JSON.stringify({last_fetched_at: 1763424000, months: [[2026, 11]]})};
    await assertSucceeds(setDoc(doc(dbFor("alice"), path), state));
    await assertSucceeds(getDoc(doc(dbFor("alice"), path)));
    await assertFails(getDoc(doc(dbFor("bob"), path)));
    await assertFails(setDoc(doc(dbFor("bob"), path), state));
    await assertFails(setDoc(doc(dbFor("alice"), path), {stateJson: "x".repeat(64001)}));
    await assertFails(setDoc(doc(dbFor("alice"), path), {stateJson: "{}", extra: 1}));
    await assertFails(setDoc(doc(dbFor("alice"), "users/alice/moodleCalendarState/2026-3"), state));
    await assertSucceeds(deleteDoc(doc(dbFor("alice"), path)));
  });
  test("owner can create and read an immutable structured log", async () => {
    const path = logPath("alice");
    const reference = doc(dbFor("alice"), path);

    await assertSucceeds(setDoc(reference, operationalLog()));
    await assertSucceeds(getDoc(reference));
    await assertFails(updateDoc(reference, { outcome: "succeeded" }));
  });

  test("accepts bounded client interaction diagnostics", async () => {
    const reference = doc(dbFor("alice"), logPath("alice", "interaction"));

    await assertSucceeds(
      setDoc(
        reference,
        operationalLog({
          level: "info",
          event: "ui_interaction",
          operation: null,
          outcome: null,
          durationMs: null,
          screen: "ufmg_connection",
          action: "moodle_teaching_plan_review_notice_shown",
          failureCode: null,
          errorType: null,
          errorCode: null,
          errorMessage: null,
        }),
      ),
    );
  });

  test("owner can erase a current log; nobody else can", async () => {
    const path = logPath("alice", "current-log");
    await seed(path, operationalLog({ occurredAt: updatedAt }));

    await assertFails(deleteDoc(doc(dbFor("bob"), path)));
    await assertFails(deleteDoc(doc(anonymousDb(), path)));
    await assertSucceeds(deleteDoc(doc(dbFor("alice"), path)));
  });

  test("owner can delete an expired log", async () => {
    const expiredPath = logPath("alice", "expired");
    const expiredAt = Timestamp.fromDate(new Date(Date.now() - 60 * 1000));
    const oldOccurredAt = Timestamp.fromDate(new Date(Date.now() - 31 * 24 * 60 * 60 * 1000));
    await seed(
      expiredPath,
      operationalLog({ occurredAt: oldOccurredAt, expiresAt: expiredAt }),
    );

    await assertSucceeds(deleteDoc(doc(dbFor("alice"), expiredPath)));
  });

  test("anonymous and other users cannot access a user's logs", async () => {
    const path = logPath("alice");
    await seed(path, operationalLog({ occurredAt: updatedAt }));

    await assertFails(getDoc(doc(anonymousDb(), path)));
    await assertFails(setDoc(doc(anonymousDb(), path), operationalLog()));
    await assertFails(getDoc(doc(dbFor("bob"), path)));
    await assertFails(setDoc(doc(dbFor("bob"), path), operationalLog()));
  });

  test("owner can add bounded diagnostic details while legacy logs remain valid", async () => {
    const db = dbFor("alice");
    await assertSucceeds(setDoc(doc(db, logPath("alice", "permission-state")), operationalLog({
      event: "attendance_permission_status", details: JSON.stringify({ precise_location: false, background_location: true }),
    })));
    await assertSucceeds(setDoc(doc(db, logPath("alice", "legacy-state")), operationalLog()));
  });

  test("complete diagnostic reports and bounded error context survive database rules", async () => {
    const report = JSON.parse(await readFile(new URL('../apps/client/test/fixtures/background_location_report.json', import.meta.url), 'utf8'));
    const db = dbFor('alice');
    const path = logPath('alice', 'complete-background-report');
    await assertSucceeds(setDoc(doc(db, path), operationalLog({ details: JSON.stringify(report), errorDetails: 'x'.repeat(8192) })));
    const saved = await getDoc(doc(db, path));
    if (JSON.stringify(JSON.parse(saved.data().details)) !== JSON.stringify(report)) throw new Error('Report changed');
    await assertSucceeds(setDoc(doc(db, logPath('alice', 'details-limit')), operationalLog({ details: 'x'.repeat(8192) })));
    await assertFails(setDoc(doc(db, logPath('alice', 'error-details-limit')), operationalLog({ errorDetails: 'x'.repeat(8193) })));
  });

  test("rejects malformed, oversized, and over-retained logs", async () => {
    const db = dbFor("alice");
    const invalidDocuments = [
      operationalLog({ schemaVersion: 2 }),
      operationalLog({ event: "" }),
      operationalLog({ event: "x".repeat(81) }),
      operationalLog({ platform: "ios" }),
      operationalLog({ correlationId: "" }),
      operationalLog({ durationMs: -1 }),
      operationalLog({ screen: "x".repeat(81) }),
      operationalLog({ action: "x".repeat(81) }),
      operationalLog({ failureCode: "x".repeat(121) }),
      operationalLog({ details: "x".repeat(8193) }),
      operationalLog({ details: { precise_location: true } }),
      operationalLog({ errorMessage: "x".repeat(501) }),
      operationalLog({ expiresAt: Timestamp.fromDate(new Date(Date.now() + 32 * 24 * 60 * 60 * 1000)) }),
      withoutField(operationalLog(), "fatal"),
      { ...operationalLog(), email: "aluno@ufmg.br" },
    ];

    for (const [index, data] of invalidDocuments.entries()) {
      await assertFails(setDoc(doc(db, logPath("alice", `invalid-${index}`)), data));
    }
  });
});

describe("academic date documents", () => {
  test("owner can create, read, update, and delete a valid Moodle date", async () => {
    await seed(coursePath("alice"), course());
    const reference = doc(dbFor("alice"), academicDatePath("alice"));

    await assertSucceeds(setDoc(reference, academicDate()));
    await assertSucceeds(getDoc(reference));
    await assertSucceeds(updateDoc(reference, { title: "Trabalho adiado" }));
    await assertSucceeds(deleteDoc(reference));
  });

  test("owner can persist an authoritative Diario assessment", async () => {
    await seed(coursePath("alice"), course());
    await assertSucceeds(
      setDoc(
        doc(dbFor("alice"), academicDatePath("alice", "diario-701-AV1")),
        academicDate({
          kind: "assessment",
          source: "diario",
          sourceId: "701-AV1",
        }),
      ),
    );
  });

  test("requires an existing parent and isolates tenants", async () => {
    await assertFails(
      setDoc(doc(dbFor("alice"), academicDatePath("alice")), academicDate()),
    );
    await seed(coursePath("alice"), course());
    await seed(academicDatePath("alice"), academicDate());
    await assertFails(getDoc(doc(dbFor("bob"), academicDatePath("alice"))));
  });

  test("rejects malformed values, extra fields, and audit mutation", async () => {
    await seed(coursePath("alice"), course());
    const db = dbFor("alice");
    const invalidDocuments = [
      academicDate({ schemaVersion: 2 }),
      academicDate({ title: "" }),
      academicDate({ title: " data" }),
      academicDate({ title: "x".repeat(121) }),
      academicDate({ dueAt: "2026-10-22" }),
      academicDate({ kind: "exam" }),
      academicDate({ source: "unsupported" }),
      academicDate({ sourceId: "bad/id" }),
      academicDate({ manualOverride: "true" }),
      academicDate({ createdAt: updatedAt, updatedAt: createdAt }),
      withoutField(academicDate(), "dueAt"),
      { ...academicDate(), privatePayload: "secret" },
    ];
    for (const data of invalidDocuments) {
      await assertFails(
        setDoc(doc(db, academicDatePath("alice")), data),
      );
    }

    await seed(academicDatePath("alice"), academicDate());
    await assertFails(
      updateDoc(doc(db, academicDatePath("alice")), { createdAt: updatedAt }),
    );
  });
  test("manual deadlines and imported corrections keep tenant and identifier boundaries", async () => {
    await seed(coursePath("alice"), course());
    const db = dbFor("alice");
    const manual = academicDate({source:"manual",sourceId:"personal"});
    const path = academicDatePath("alice","manual-personal");
    await assertSucceeds(setDoc(doc(db,path),manual));
    await assertSucceeds(updateDoc(doc(db,path),{title:"Edited",updatedAt}));
    await assertSucceeds(setDoc(doc(db,academicDatePath("alice")),academicDate({manualOverride:true})));
    await assertFails(setDoc(doc(db,academicDatePath("alice","moodle-personal")),manual));
    await assertFails(setDoc(doc(dbFor("bob"),path),manual));
    await assertSucceeds(deleteDoc(doc(db,path)));
  });
});

describe("structured teaching plan documents", () => {
  test("owner can store only the current bounded authoritative plan", async () => {
    await seed(coursePath("alice"), course());
    const reference = doc(dbFor("alice"), teachingPlanPath("alice"));
    await assertSucceeds(setDoc(reference, teachingPlan()));
    await assertSucceeds(getDoc(reference));
    await assertSucceeds(updateDoc(reference, { collectedAt: updatedAt }));
    await assertFails(getDoc(doc(dbFor("bob"), teachingPlanPath("alice"))));
    await assertFails(
      setDoc(doc(dbFor("alice"), teachingPlanPath("alice", "other")), teachingPlan()),
    );
    for (const data of [
      teachingPlan({ source: "moodle" }),
      teachingPlan({ sourceId: "bad/id" }),
      teachingPlan({ confidence: "inferred" }),
      teachingPlan({ contentHash: "bad" }),
      teachingPlan({ secret: "never" }),
    ]) {
      await assertFails(setDoc(reference, data));
    }
    await assertFails(updateDoc(reference, { createdAt: updatedAt }));
    await assertSucceeds(deleteDoc(reference));
  });
});

describe("Moodle material catalog documents", () => {
  test("owner can persist and replace a bounded catalog", async () => {
    await seed(coursePath("alice"), course());
    const reference = doc(dbFor("alice"), materialCatalogPath("alice"));

    await assertSucceeds(setDoc(reference, materialCatalog()));
    await assertSucceeds(getDoc(reference));
    await assertSucceeds(
      updateDoc(reference, {
        status: "empty",
        moodleCourseId: "3701",
        candidateCount: 0,
        materialsJson: "[]",
        contentHash: "b".repeat(64),
      }),
    );
    await assertSucceeds(deleteDoc(reference));
  });

  test("requires the parent, current id, owner, and exact safe shape", async () => {
    await assertFails(
      setDoc(doc(dbFor("alice"), materialCatalogPath("alice")), materialCatalog()),
    );
    await seed(coursePath("alice"), course());
    await seed(materialCatalogPath("alice"), materialCatalog());
    await assertFails(getDoc(doc(dbFor("bob"), materialCatalogPath("alice"))));
    await assertFails(
      setDoc(doc(dbFor("alice"), materialCatalogPath("alice", "other")), materialCatalog()),
    );

    const invalid = [
      materialCatalog({ schemaVersion: 2 }),
      materialCatalog({ term: "20262" }),
      materialCatalog({ status: "unknown" }),
      materialCatalog({ moodleCourseId: "bad" }),
      materialCatalog({ status: "unmatched" }),
      materialCatalog({ candidateCount: 0 }),
      materialCatalog({ metaturmaCandidateCount: 2 }),
      materialCatalog({ contentHash: "secret" }),
      materialCatalog({ privateToken: "never" }),
      withoutField(materialCatalog(), "materialsJson"),
    ];
    for (const data of invalid) {
      await assertFails(
        setDoc(doc(dbFor("alice"), materialCatalogPath("alice")), data),
      );
    }
    await assertFails(
      updateDoc(doc(dbFor("alice"), materialCatalogPath("alice")), { createdAt: updatedAt }),
    );
  });
});

describe("meeting documents", () => {
  test("accept valid schedules owned by the tenant", async () => {
    await seed(coursePath("alice"), course());
    await assertSucceeds(
      setDoc(doc(dbFor("alice"), meetingPath("alice")), meeting()),
    );
  });

  test("reject schedules whose parent course does not exist", async () => {
    await assertFails(
      setDoc(doc(dbFor("alice"), meetingPath("alice")), meeting()),
    );
  });

  test("reject invalid schedules and document shapes", async () => {
    await seed(coursePath("alice"), course());
    const db = dbFor("alice");
    const invalidDocuments = [
      meeting({ weekday: 0 }),
      meeting({ weekday: 8 }),
      meeting({ startMinutes: -1 }),
      meeting({ endMinutes: 1441 }),
      meeting({ startMinutes: 600, endMinutes: 600 }),
      meeting({ lessonCount: 3 }),
      meeting({ lessonCount: 1, callCount: 2 }),
      meeting({ callCount: 3 }),
      { ...meeting(), latitude: -19.87 },
    ];

    for (const [index, data] of invalidDocuments.entries()) {
      await assertFails(
        setDoc(doc(db, meetingPath("alice", `invalid-${index}`)), data),
      );
    }
  });
});

describe("session documents", () => {
  test("accept unresolved, pending, and resolved attendance", async () => {
    await seed(coursePath("alice"), course());
    const db = dbFor("alice");

    await assertSucceeds(setDoc(doc(db, sessionPath("alice", "unresolved")), session()));
    const { assessmentTitle: _, ...legacySession } = session();
    await assertSucceeds(
      setDoc(doc(db, sessionPath("alice", "legacy")), legacySession),
    );
    await assertSucceeds(
      setDoc(
        doc(db, sessionPath("alice", "no-call")),
        session({ calendarStatus: "no_call" }),
      ),
    );
    await assertSucceeds(
      setDoc(
        doc(db, sessionPath("alice", "pending")),
        session({
          firstPing: "indisponivel",
          secondPing: "fora",
          attendanceStatus: "pendente",
        }),
      ),
    );
    await assertSucceeds(
      setDoc(
        doc(db, sessionPath("alice", "resolved")),
        session({
          firstPing: "fora",
          secondPing: "no_campus",
          attendanceStatus: "chegou_atrasado",
          absences: 1,
        }),
      ),
    );
  });

  test("reject sessions whose parent course does not exist", async () => {
    await assertFails(
      setDoc(doc(dbFor("alice"), sessionPath("alice")), session()),
    );
  });

  test("reject invalid evidence, attendance, configuration, and shape", async () => {
    await seed(coursePath("alice"), course());
    const db = dbFor("alice");
    const invalidDocuments = [
      session({ endsAt: Timestamp.fromDate(new Date("2026-08-03T10:00:00Z")) }),
      session({ lessonCount: 3 }),
      session({ lessonCount: 1, callCount: 2 }),
      session({ firstPing: "campus-a" }),
      session({ secondPing: "unknown" }),
      session({ attendanceStatus: "unknown" }),
      session({ calendarStatus: "unknown" }),
      session({ assessmentTitle: "" }),
      session({ assessmentTitle: " Prova" }),
      session({ assessmentTitle: "x".repeat(121) }),
      session({ absences: 1 }),
      session({ attendanceStatus: "pendente", absences: 0 }),
      session({ attendanceStatus: "presente", absences: null }),
      session({ attendanceStatus: "presente", absences: -1 }),
      session({ attendanceStatus: "presente", absences: 3 }),
      { ...session(), longitude: -43.96 },
    ];

    for (const [index, data] of invalidDocuments.entries()) {
      await assertFails(
        setDoc(doc(db, sessionPath("alice", `invalid-${index}`)), data),
      );
    }
  });
});


test("activity snapshots remain owned, bounded and cascadeable course content", async () => {
  await seed(coursePath("alice"), course());
  const path = `${coursePath("alice")}/activitySnapshots/current`;
  const value={schemaVersion:1,snapshotJson:'{"activities":[]}',contentHash:"a".repeat(64),updatedAt:Timestamp.now()};
  await assertSucceeds(setDoc(doc(dbFor("alice"),path),value));
  await assertSucceeds(getDoc(doc(dbFor("alice"),path)));
  await assertFails(getDoc(doc(dbFor("bob"),path)));
  await assertFails(getDoc(doc(anonymousDb(),path)));
  for(const invalid of [{...value,snapshotJson:"x".repeat(750001)},{...value,contentHash:"invalid"},{...value,token:"unexpected"}]) {
    await assertFails(setDoc(doc(dbFor("alice"),path),invalid));
  }
  await assertFails(setDoc(doc(dbFor("alice"),`${coursePath("alice")}/activitySnapshots/wrong`),value));
  await assertSucceeds(deleteDoc(doc(dbFor("alice"),path)));
});


test("personal course names are optional, validated and owner-isolated", async () => {
  const own = doc(dbFor("alice"), coursePath("alice"));
  await assertSucceeds(setDoc(own, course({nickname: "Minha POO"})));
  await assertSucceeds(getDoc(own));
  await assertFails(getDoc(doc(dbFor("bob"), coursePath("alice"))));
  for (const nickname of ["", " ", " POO", "POO ", "x".repeat(49), 42, null]) {
    await assertFails(setDoc(own, course({nickname})));
  }
  await assertSucceeds(setDoc(own, course()));
  await assertSucceeds(setDoc(own, course({nickname: "POO", modality: "in_person", attendancePolicy: "required"})));
});

describe("credential lifetime evidence", () => {
  const nowSeconds = () => Math.floor(Date.now() / 1000);
  const statePath = (userId, credential = "ufmg_session") =>
    `users/${userId}/credentialState/${credential}`;
  const eventPath = (userId, eventId = "0123456789abcdef") =>
    `users/${userId}/credentialLifetimeEvents/${eventId}`;
  const state = (overrides = {}) => ({
    schemaVersion: 1,
    firstSeenAt: nowSeconds() - 3600,
    lastSuccessAt: nowSeconds(),
    ...overrides,
  });
  const lifetimeEvent = (overrides = {}) => ({
    schemaVersion: 1,
    credentialType: "ufmg_session",
    event: "rejected",
    firstSeenAt: nowSeconds() - 104490,
    observedAt: nowSeconds(),
    ageSeconds: 104490,
    lastSuccessAt: null,
    expiresAt: Timestamp.fromDate(new Date(Date.now() + 30 * 24 * 60 * 60 * 1000)),
    ...overrides,
  });

  test("owner keeps one secret-free state per credential", async () => {
    const db = dbFor("alice");
    await assertSucceeds(setDoc(doc(db, statePath("alice")), state()));
    await assertSucceeds(setDoc(doc(db, statePath("alice", "moodle_token")), state()));
    await assertSucceeds(getDoc(doc(db, statePath("alice"))));
    for (const data of [
      state({ token: "secret" }),
      state({ schemaVersion: 2 }),
      state({ lastSuccessAt: nowSeconds() + 3600 }),
      state({ firstSeenAt: nowSeconds() + 60, lastSuccessAt: nowSeconds() }),
      withoutField(state(), "firstSeenAt"),
    ]) {
      await assertFails(setDoc(doc(db, statePath("alice")), data));
    }
    await assertFails(setDoc(doc(db, statePath("alice", "password")), state()));
    await assertFails(getDoc(doc(dbFor("bob"), statePath("alice"))));
    await assertFails(setDoc(doc(anonymousDb(), statePath("alice")), state()));
  });

  test("owner appends bounded, expiring events that cannot be edited", async () => {
    const db = dbFor("alice");
    const path = eventPath("alice");
    await assertSucceeds(setDoc(doc(db, path), lifetimeEvent()));
    await assertSucceeds(setDoc(doc(db, eventPath("alice", "moodle-renewed-1")), lifetimeEvent({
      credentialType: "moodle_token", event: "renewed", firstSeenAt: null, ageSeconds: null,
      lastSuccessAt: nowSeconds() - 60,
    })));
    await assertSucceeds(getDocs(collection(db, "users/alice/credentialLifetimeEvents")));
    await assertFails(updateDoc(doc(db, path), { event: "renewed" }));
    await assertFails(getDoc(doc(dbFor("bob"), path)));
    await assertFails(deleteDoc(doc(dbFor("bob"), path)));
    await assertSucceeds(deleteDoc(doc(db, path)));

    const expired = eventPath("alice", "expired-event-1");
    await seed(expired, lifetimeEvent({ expiresAt: Timestamp.fromDate(new Date("2026-01-01T00:00:00Z")) }));
    await assertSucceeds(deleteDoc(doc(db, expired)));
  });

  test("rejects malformed, secret-bearing and over-retained events", async () => {
    const db = dbFor("alice");
    const invalid = [
      lifetimeEvent({ credentialType: "password" }),
      lifetimeEvent({ event: "stolen" }),
      lifetimeEvent({ ageSeconds: -1 }),
      lifetimeEvent({ observedAt: nowSeconds() - 3 * 86400 }),
      lifetimeEvent({ expiresAt: Timestamp.fromDate(new Date(Date.now() + 32 * 24 * 60 * 60 * 1000)) }),
      lifetimeEvent({ expiresAt: Timestamp.fromDate(new Date(Date.now() - 1000)) }),
      { ...lifetimeEvent(), token: "secret" },
      withoutField(lifetimeEvent(), "lastSuccessAt"),
    ];
    for (const [index, data] of invalid.entries()) {
      await assertFails(setDoc(doc(db, eventPath("alice", `invalid-event-${index}`)), data));
    }
    await assertFails(setDoc(doc(db, eventPath("alice", "bad id!")), lifetimeEvent()));
  });
});

describe("SIGA refresh state", () => {
  const path = (userId, id = "current") => `users/${userId}/sigaState/${id}`;
  const state = (overrides = {}) => ({
    schemaVersion: 1,
    checkedAt: Timestamp.fromDate(new Date(Date.now() - 60 * 1000)),
    nextAutomaticSyncAt: Timestamp.fromDate(new Date(Date.now() + 5 * 24 * 60 * 60 * 1000)),
    ...overrides,
  });

  test("owner keeps one bounded SIGA state document", async () => {
    const db = dbFor("alice");
    await assertSucceeds(setDoc(doc(db, path("alice")), state()));
    await assertSucceeds(getDoc(doc(db, path("alice"))));
    await assertSucceeds(deleteDoc(doc(db, path("alice"))));
    await assertFails(setDoc(doc(db, path("alice", "other")), state()));
    await assertFails(getDoc(doc(dbFor("bob"), path("alice"))));
    await assertFails(setDoc(doc(anonymousDb(), path("alice")), state()));
  });

  test("rejects malformed or inconsistent SIGA state", async () => {
    const db = dbFor("alice");
    const invalid = [
      state({ schemaVersion: 2 }),
      state({ checkedAt: "2026-12-01" }),
      state({ checkedAt: Timestamp.fromDate(new Date(Date.now() + 60 * 60 * 1000)) }),
      state({ nextAutomaticSyncAt: Timestamp.fromDate(new Date(Date.now() - 2 * 60 * 1000)) }),
      { ...state(), token: "secret" },
      withoutField(state(), "nextAutomaticSyncAt"),
    ];
    for (const data of invalid) {
      await assertFails(setDoc(doc(db, path("alice")), data));
    }
  });
});

describe("Moodle grade snapshots", () => {
  const gradePath = (userId, sourceId = "moodle") =>
    `${coursePath(userId)}/gradeSnapshots/${sourceId}`;
  const capturedAt = Timestamp.fromDate(new Date("2026-09-21T14:13:20Z"));
  const later = Timestamp.fromDate(new Date("2026-09-22T14:13:20Z"));
  const total = (overrides = {}) => ({
    moodleCourseId: 101,
    origin: "canonical",
    grade: "8,50",
    ...overrides,
  });
  const snapshot = (overrides = {}) => ({
    schemaVersion: 1,
    term: "2026-2",
    totals: [total(), total({ moodleCourseId: 301, origin: "metaturma", grade: null })],
    capturedAt,
    ...overrides,
  });
  const items = {
    itemsJson: '{"courses":[]}',
    itemsHash: "a".repeat(64),
    itemsCapturedAt: capturedAt,
  };

  test("are owner-only, source-scoped and require the course", async () => {
    await assertFails(setDoc(doc(dbFor("alice"), gradePath("alice")), snapshot()));
    await seed(coursePath("alice"), course());
    const own = doc(dbFor("alice"), gradePath("alice"));
    await assertSucceeds(setDoc(own, snapshot()));
    await assertSucceeds(getDoc(own));
    await assertFails(getDoc(doc(dbFor("bob"), gradePath("alice"))));
    await assertFails(getDoc(doc(anonymousDb(), gradePath("alice"))));
    await assertFails(setDoc(doc(dbFor("bob"), gradePath("alice")), snapshot()));
    await assertFails(setDoc(doc(dbFor("alice"), gradePath("alice", "diario")), snapshot()));
    await assertSucceeds(getDocs(collection(dbFor("alice"), `${coursePath("alice")}/gradeSnapshots`)));
    await assertSucceeds(deleteDoc(own));
  });

  test("accept totals alone or with the complete item fields", async () => {
    await seed(coursePath("alice"), course());
    const own = doc(dbFor("alice"), gradePath("alice"));
    await assertSucceeds(setDoc(own, snapshot({ ...items })));
    await assertSucceeds(
      setDoc(own, snapshot({ ...items, capturedAt: later, itemsCapturedAt: later,
        totals: [1, 2, 3, 4, 5, 6].map((id) => total({ moodleCourseId: id })) })),
    );
  });

  test("reject fields, values and sizes outside the contract", async () => {
    await seed(coursePath("alice"), course());
    const own = doc(dbFor("alice"), gradePath("alice"));
    const invalid = [
      snapshot({ schemaVersion: 2 }),
      snapshot({ term: "2026-3" }),
      snapshot({ totals: [] }),
      snapshot({ totals: [1, 2, 3, 4, 5, 6, 7].map((id) => total({ moodleCourseId: id })) }),
      snapshot({ totals: "8,5" }),
      snapshot({ totals: [total({ grade: 0 })] }),
      snapshot({ totals: [total({ grade: "" })] }),
      snapshot({ totals: [total({ grade: "9".repeat(65) })] }),
      snapshot({ totals: [total({ origin: "diario" })] }),
      snapshot({ totals: [total({ moodleCourseId: 0 })] }),
      snapshot({ totals: [total({ moodleCourseId: "101" })] }),
      snapshot({ totals: [total({ average: "8" })] }),
      snapshot({ totals: [total(), total({ grade: 7 })] }),
      snapshot({ totals: [total(), total(), total(), total(), total(), total({ origin: "x" })] }),
      snapshot({ capturedAt: "2026-09-21" }),
      snapshot({ average: "8" }),
      snapshot({ itemsJson: "{}" }),
      snapshot({ ...items, itemsJson: "x".repeat(300001) }),
      snapshot({ ...items, itemsHash: "nope" }),
      snapshot({ ...items, itemsCapturedAt: 1 }),
      { term: "2026-2", totals: [total()], capturedAt },
    ];
    for (const data of invalid) {
      await assertFails(setDoc(own, data));
    }
  });

  test("never let an older capture overwrite a newer one", async () => {
    await seed(coursePath("alice"), course());
    const own = doc(dbFor("alice"), gradePath("alice"));
    await assertSucceeds(setDoc(own, snapshot({ ...items, capturedAt: later, itemsCapturedAt: later })));
    await assertFails(setDoc(own, snapshot({ ...items, capturedAt: later, itemsCapturedAt: capturedAt })));
    await assertFails(updateDoc(own, { capturedAt }));
    // A sync without fresh items refreshes only the totals and keeps the items.
    await assertSucceeds(updateDoc(own, { totals: [total({ grade: null })], capturedAt: later }));
    const saved = await getDoc(own);
    if (saved.data().itemsJson !== items.itemsJson) throw new Error("items were not kept");
  });
});

describe("Diário grade snapshots", () => {
  const diarioPath = (userId, sourceId = "diario") =>
    `${coursePath(userId)}/gradeSnapshots/${sourceId}`;
  const capturedAt = Timestamp.fromDate(new Date("2026-09-21T14:13:20Z"));
  const later = Timestamp.fromDate(new Date("2026-09-22T14:13:20Z"));
  const snapshot = (overrides = {}) => ({
    schemaVersion: 1,
    term: "2026-2",
    capturedAt,
    assessmentsJson: '{"assessments":[]}',
    assessmentsHash: "a".repeat(64),
    finalSituationCode: "1",
    finalSituationDescription: "APROVADO",
    totalFaltas: 4,
    absenceFraction: 0.25,
    ...overrides,
  });

  test("are owner-only, source-scoped and require the course", async () => {
    await assertFails(setDoc(doc(dbFor("alice"), diarioPath("alice")), snapshot()));
    await seed(coursePath("alice"), course());
    const own = doc(dbFor("alice"), diarioPath("alice"));
    await assertSucceeds(setDoc(own, snapshot()));
    await assertSucceeds(getDoc(own));
    await assertFails(getDoc(doc(dbFor("bob"), diarioPath("alice"))));
    await assertFails(getDoc(doc(anonymousDb(), diarioPath("alice"))));
    await assertFails(setDoc(doc(dbFor("bob"), diarioPath("alice")), snapshot()));
    // A Diário-shaped snapshot never validates under the 'moodle' source id.
    await assertFails(setDoc(doc(dbFor("alice"), diarioPath("alice", "moodle")), snapshot()));
    await assertSucceeds(deleteDoc(own));
  });

  test("accept null optional fields", async () => {
    await seed(coursePath("alice"), course());
    const own = doc(dbFor("alice"), diarioPath("alice"));
    await assertSucceeds(
      setDoc(own, snapshot({
        finalSituationCode: null,
        finalSituationDescription: null,
        totalFaltas: null,
        absenceFraction: null,
      })),
    );
  });

  test("reject fields, values and sizes outside the contract", async () => {
    await seed(coursePath("alice"), course());
    const own = doc(dbFor("alice"), diarioPath("alice"));
    const invalid = [
      snapshot({ schemaVersion: 2 }),
      snapshot({ term: "2026-3" }),
      snapshot({ capturedAt: "2026-09-21" }),
      snapshot({ assessmentsJson: "" }),
      snapshot({ assessmentsJson: "x".repeat(100001) }),
      snapshot({ assessmentsHash: "nope" }),
      snapshot({ finalSituationCode: 1 }),
      snapshot({ finalSituationCode: "x".repeat(101) }),
      snapshot({ finalSituationDescription: 7 }),
      snapshot({ totalFaltas: -1 }),
      snapshot({ totalFaltas: "4" }),
      snapshot({ absenceFraction: 1.5 }),
      snapshot({ absenceFraction: "0.25" }),
      { ...snapshot(), extra: "x" },
      withoutField(snapshot(), "assessmentsJson"),
    ];
    for (const data of invalid) {
      await assertFails(setDoc(own, data));
    }
  });

  test("never let an older capture overwrite a newer one", async () => {
    await seed(coursePath("alice"), course());
    const own = doc(dbFor("alice"), diarioPath("alice"));
    await assertSucceeds(setDoc(own, snapshot({ capturedAt: later })));
    await assertFails(updateDoc(own, { capturedAt }));
    await assertSucceeds(
      setDoc(own, snapshot({ capturedAt: later, absenceFraction: 0.1 })),
    );
  });
});

describe("class offers", () => {
  const path = (userId, id) => `users/${userId}/classOffers/${id}`;
  const recent = () => Timestamp.fromDate(new Date(Date.now() - 60 * 1000));
  const documents = {
    current: () => ({ schemaVersion: 1, capturedAt: recent(), snapshotJson: "{}" }),
    preferences: () => ({ schemaVersion: 1, updatedAt: recent(), preferencesJson: "{}" }),
  };

  test("owner keeps one snapshot and one preferences document", async () => {
    const db = dbFor("alice");
    for (const [id, build] of Object.entries(documents)) {
      await assertSucceeds(setDoc(doc(db, path("alice", id)), build()));
      await assertSucceeds(getDoc(doc(db, path("alice", id))));
      await assertFails(getDoc(doc(dbFor("bob"), path("alice", id))));
      await assertFails(setDoc(doc(dbFor("bob"), path("alice", id)), build()));
      await assertFails(setDoc(doc(anonymousDb(), path("alice", id)), build()));
      await assertSucceeds(deleteDoc(doc(db, path("alice", id))));
    }
    await assertFails(setDoc(doc(db, path("alice", "other")), documents.current()));
    await assertFails(getDocs(collection(db, "users/alice/classOffers")));
  });

  test("rejects malformed or oversized documents", async () => {
    const db = dbFor("alice");
    const future = Timestamp.fromDate(new Date(Date.now() + 60 * 60 * 1000));
    const invalid = [
      ["current", { ...documents.current(), schemaVersion: 2 }],
      ["current", { ...documents.current(), capturedAt: future }],
      ["current", { ...documents.current(), snapshotJson: "x".repeat(700001) }],
      ["current", { ...documents.current(), extra: true }],
      ["current", documents.preferences()],
      ["preferences", { ...documents.preferences(), updatedAt: "2026-12-03" }],
      ["preferences", { ...documents.preferences(), preferencesJson: "" }],
      ["preferences", { ...documents.preferences(), preferencesJson: "x".repeat(50001) }],
    ];
    for (const [id, data] of invalid) {
      await assertFails(setDoc(doc(db, path("alice", id)), data));
    }
  });
});

describe("SIGA study plan snapshot", () => {
  const path = (userId, id = "current") => `users/${userId}/studyPlan/${id}`;
  const snapshot = (overrides = {}) => ({
    schemaVersion: 1,
    capturedAt: Timestamp.fromDate(new Date(Date.now() - 60 * 1000)),
    planJson: JSON.stringify({ schemaVersion: 1, plans: [] }),
    ...overrides,
  });

  test("owner keeps one bounded study plan snapshot", async () => {
    const db = dbFor("alice");
    await assertSucceeds(setDoc(doc(db, path("alice")), snapshot()));
    await assertSucceeds(getDoc(doc(db, path("alice"))));
    await assertSucceeds(setDoc(doc(db, path("alice")), snapshot({ planJson: "x".repeat(500000) })));
    await assertSucceeds(deleteDoc(doc(db, path("alice"))));
    await assertFails(setDoc(doc(db, path("alice", "simulado")), snapshot()));
    await assertFails(getDoc(doc(db, path("alice", "simulado"))));
    await assertFails(getDocs(collection(db, "users/alice/studyPlan")));
    await assertFails(getDoc(doc(dbFor("bob"), path("alice"))));
    await assertFails(setDoc(doc(dbFor("bob"), path("alice")), snapshot()));
    await assertFails(setDoc(doc(anonymousDb(), path("alice")), snapshot()));
  });

  test("rejects malformed study plan snapshots", async () => {
    const db = dbFor("alice");
    const invalid = [
      snapshot({ schemaVersion: 2 }),
      snapshot({ capturedAt: "2026-12-01" }),
      snapshot({ capturedAt: Timestamp.fromDate(new Date(Date.now() + 60 * 60 * 1000)) }),
      snapshot({ planJson: "" }),
      snapshot({ planJson: { plans: [] } }),
      snapshot({ planJson: "x".repeat(500001) }),
      { ...snapshot(), token: "secret" },
      withoutField(snapshot(), "planJson"),
    ];
    for (const data of invalid) {
      await assertFails(setDoc(doc(db, path("alice")), data));
    }
  });
});

describe("Moodle notice snapshots", () => {
  const noticePath = (userId, sourceId = "moodle") =>
    `${coursePath(userId)}/noticeSnapshots/${sourceId}`;
  const capturedAt = Timestamp.fromDate(new Date("2026-09-21T14:13:20Z"));
  const later = Timestamp.fromDate(new Date("2026-09-22T14:13:20Z"));
  const snapshot = (overrides = {}) => ({
    schemaVersion: 1,
    term: "2026-2",
    noticesJson: '{"notices":[]}',
    noticesHash: "a".repeat(64),
    capturedAt,
    announcementCount: 0,
    ...overrides,
  });

  test("are owner-only, source-scoped and require the course", async () => {
    await assertFails(setDoc(doc(dbFor("alice"), noticePath("alice")), snapshot()));
    await seed(coursePath("alice"), course());
    const own = doc(dbFor("alice"), noticePath("alice"));
    await assertSucceeds(setDoc(own, snapshot()));
    await assertSucceeds(getDoc(own));
    await assertFails(getDoc(doc(dbFor("bob"), noticePath("alice"))));
    await assertFails(getDoc(doc(anonymousDb(), noticePath("alice"))));
    await assertFails(setDoc(doc(dbFor("bob"), noticePath("alice")), snapshot()));
    await assertFails(setDoc(doc(dbFor("alice"), noticePath("alice", "diario")), snapshot()));
    await assertSucceeds(
      getDocs(collection(dbFor("alice"), `${coursePath("alice")}/noticeSnapshots`)),
    );
    await assertSucceeds(deleteDoc(own));
  });

  test("accept a bounded snapshot with its count", async () => {
    await seed(coursePath("alice"), course());
    const own = doc(dbFor("alice"), noticePath("alice"));
    await assertSucceeds(
      setDoc(own, snapshot({ noticesJson: "x".repeat(300000), announcementCount: 2000 })),
    );
  });

  test("reject fields, values and sizes outside the contract", async () => {
    await seed(coursePath("alice"), course());
    const own = doc(dbFor("alice"), noticePath("alice"));
    const { announcementCount: _count, ...withoutCount } = snapshot();
    const invalid = [
      snapshot({ schemaVersion: 2 }),
      snapshot({ term: "2026-3" }),
      snapshot({ term: 20262 }),
      snapshot({ noticesJson: 1 }),
      snapshot({ noticesJson: "x" }),
      snapshot({ noticesJson: "x".repeat(300001) }),
      snapshot({ noticesHash: "nope" }),
      snapshot({ noticesHash: "A".repeat(64) }),
      snapshot({ capturedAt: "2026-09-21" }),
      snapshot({ announcementCount: -1 }),
      snapshot({ announcementCount: 2001 }),
      snapshot({ announcementCount: 1.5 }),
      snapshot({ numunread: 3 }),
      withoutCount,
    ];
    for (const data of invalid) {
      await assertFails(setDoc(own, data));
    }
  });

  test("never let an older capture overwrite a newer one", async () => {
    await seed(coursePath("alice"), course());
    const own = doc(dbFor("alice"), noticePath("alice"));
    await assertSucceeds(setDoc(own, snapshot({ capturedAt: later })));
    await assertFails(setDoc(own, snapshot()));
    await assertFails(updateDoc(own, { capturedAt }));
    await assertSucceeds(setDoc(own, snapshot({ capturedAt: later, announcementCount: 1 })));
  });
});

describe("Moodle inbox snapshot", () => {
  const inboxPath = (userId, id = "current") => `users/${userId}/moodleInbox/${id}`;
  const capturedAt = Timestamp.fromDate(new Date(Date.now() - 2 * 60 * 60 * 1000));
  const later = Timestamp.fromDate(new Date(Date.now() - 60 * 1000));
  const snapshot = (overrides = {}) => ({
    schemaVersion: 1,
    term: "2026-2",
    conversationsJson: '{"conversations":[]}',
    conversationsHash: "a".repeat(64),
    conversationCount: 0,
    unreadCount: 0,
    capturedAt,
    ...overrides,
  });

  test("is owner-only and a single current document", async () => {
    const own = doc(dbFor("alice"), inboxPath("alice"));
    await assertSucceeds(setDoc(own, snapshot()));
    await assertSucceeds(getDoc(own));
    await assertSucceeds(getDocs(collection(dbFor("alice"), "users/alice/moodleInbox")));
    await assertFails(getDoc(doc(dbFor("bob"), inboxPath("alice"))));
    await assertFails(getDocs(collection(dbFor("bob"), "users/alice/moodleInbox")));
    await assertFails(getDoc(doc(anonymousDb(), inboxPath("alice"))));
    await assertFails(setDoc(doc(dbFor("bob"), inboxPath("alice")), snapshot()));
    await assertFails(setDoc(doc(anonymousDb(), inboxPath("alice")), snapshot()));
    await assertFails(setDoc(doc(dbFor("alice"), inboxPath("alice", "previous")), snapshot()));
    await assertFails(getDoc(doc(dbFor("alice"), inboxPath("alice", "previous"))));
    await assertFails(deleteDoc(doc(dbFor("bob"), inboxPath("alice"))));
    await assertSucceeds(deleteDoc(own));
  });

  test("accepts a bounded snapshot with its counts", async () => {
    const own = doc(dbFor("alice"), inboxPath("alice"));
    await assertSucceeds(
      setDoc(
        own,
        snapshot({
          conversationsJson: "x".repeat(200000),
          conversationCount: 200,
          unreadCount: 2000000,
        }),
      ),
    );
  });

  test("rejects fields, values and sizes outside the contract", async () => {
    const own = doc(dbFor("alice"), inboxPath("alice"));
    const { unreadCount: _unread, ...withoutUnread } = snapshot();
    const invalid = [
      snapshot({ schemaVersion: 2 }),
      snapshot({ term: "2026-3" }),
      snapshot({ term: 20262 }),
      snapshot({ conversationsJson: 1 }),
      snapshot({ conversationsJson: "x" }),
      snapshot({ conversationsJson: "x".repeat(200001) }),
      snapshot({ conversationsHash: "nope" }),
      snapshot({ conversationsHash: "A".repeat(64) }),
      snapshot({ conversationCount: -1 }),
      snapshot({ conversationCount: 201 }),
      snapshot({ conversationCount: 1.5 }),
      snapshot({ unreadCount: -1 }),
      snapshot({ unreadCount: 2000001 }),
      snapshot({ unreadCount: "3" }),
      snapshot({ capturedAt: "2026-09-21" }),
      snapshot({ capturedAt: Timestamp.fromDate(new Date(Date.now() + 60 * 60 * 1000)) }),
      snapshot({ members: [] }),
      withoutUnread,
    ];
    for (const data of invalid) {
      await assertFails(setDoc(own, data));
    }
  });

  test("never lets an older capture overwrite a newer one", async () => {
    const own = doc(dbFor("alice"), inboxPath("alice"));
    await assertSucceeds(setDoc(own, snapshot({ capturedAt: later })));
    await assertFails(setDoc(own, snapshot()));
    await assertFails(updateDoc(own, { capturedAt }));
    await assertSucceeds(setDoc(own, snapshot({ capturedAt: later, unreadCount: 1 })));
  });
});
