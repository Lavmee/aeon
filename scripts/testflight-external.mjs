#!/usr/bin/env node
// Gives a build uploaded to App Store Connect to TestFlight's external testers: waits until Apple
// has processed it, writes its "What to Test", adds it to the external group and submits it to Beta
// App Review. The TestFlight workflow runs it after the upload (testflight.yml).
//
// It takes, from the environment:
//   ASC_KEY, ASC_KEY_ID, ASC_ISSUER_ID  the App Store Connect API key (the .p8 as it is)
//   BUNDLE_ID                           the app's bundle id
//   BUILD                               the build number (CFBundleVersion)
//   VERSION                             the app's version; optional, it narrows the search
//   TESTFLIGHT_GROUP                    the external group's name; optional while there is one
//   WHAT_TO_TEST                        what the testers read
//
// Node's own crypto signs the requests (ES256), so the job installs nothing.

import { createPrivateKey, sign } from "node:crypto";
import { appendFileSync } from "node:fs";

const API = "https://api.appstoreconnect.apple.com";
// Apple processes a build in minutes, rarely in more than half an hour.
const PROCESSING_LIMIT_MS = 60 * 60 * 1000;
const POLL_MS = 30 * 1000;
// The longest "What to Test" App Store Connect takes.
const WHAT_TO_TEST_LIMIT = 4000;

class ApiError extends Error {
  constructor(status, message) {
    super(message);
    this.status = status;
  }
}

function required(name) {
  const value = process.env[name];
  if (!value) throw new Error(`${name} is not set`);
  return value;
}

const key = createPrivateKey(required("ASC_KEY"));
const keyId = required("ASC_KEY_ID");
const issuer = required("ASC_ISSUER_ID");

// A token lives at most 20 minutes, and the wait for processing is longer: each request signs its
// own.
function token() {
  const now = Math.floor(Date.now() / 1000);
  const part = (value) => Buffer.from(JSON.stringify(value)).toString("base64url");
  const unsigned = `${part({ alg: "ES256", kid: keyId, typ: "JWT" })}.${part({
    iss: issuer,
    iat: now,
    exp: now + 10 * 60,
    aud: "appstoreconnect-v1",
  })}`;
  const signature = sign("sha256", Buffer.from(unsigned), { key, dsaEncoding: "ieee-p1363" });
  return `${unsigned}.${signature.toString("base64url")}`;
}

async function api(method, path, query, body) {
  const url = new URL(path, API);
  for (const [name, value] of Object.entries(query ?? {})) url.searchParams.set(name, value);
  const response = await fetch(url, {
    method,
    headers: { Authorization: `Bearer ${token()}`, "Content-Type": "application/json" },
    body: body && JSON.stringify(body),
  });
  const text = await response.text();
  const json = text ? JSON.parse(text) : null;
  if (!response.ok) {
    const reasons = json?.errors?.map((e) => `${e.title}: ${e.detail}`).join("; ") ?? text;
    throw new ApiError(response.status, `${method} ${url.pathname}: ${response.status} ${reasons}`);
  }
  return json;
}

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

async function app(bundleId) {
  const { data } = await api("GET", "/v1/apps", { "filter[bundleId]": bundleId });
  const found = data.find((a) => a.attributes.bundleId === bundleId);
  if (!found) throw new Error(`App Store Connect has no app ${bundleId}`);
  return found;
}

async function externalGroup(appId, name) {
  const { data } = await api("GET", "/v1/betaGroups", {
    "filter[app]": appId,
    "filter[isInternalGroup]": "false",
    limit: "200",
  });
  const names = data.map((g) => `"${g.attributes.name}"`).join(", ") || "none";
  const picked = name ? data.filter((g) => g.attributes.name === name) : data;
  if (picked.length === 1) return picked[0];
  if (name) throw new Error(`no external group "${name}" in TestFlight; there are: ${names}`);
  throw new Error(
    `TestFlight has ${data.length} external groups (${names}): name one in the repository variable TESTFLIGHT_GROUP`,
  );
}

async function processedBuild(appId, number, version) {
  const query = { "filter[app]": appId, "filter[version]": number };
  if (version) query["filter[preReleaseVersion.version]"] = version;
  const deadline = Date.now() + PROCESSING_LIMIT_MS;
  for (;;) {
    const { data } = await api("GET", "/v1/builds", query);
    if (data.length > 1) throw new Error(`${data.length} builds numbered ${number}: give the version too`);
    const state = data[0]?.attributes.processingState;
    if (state === "VALID") return data[0];
    if (state === "FAILED" || state === "INVALID") throw new Error(`Apple couldn't process build ${number}: ${state}`);
    if (Date.now() > deadline) throw new Error(`build ${number} isn't processed after an hour: ${state ?? "not found"}`);
    console.log(`Build ${number}: ${state ?? "not in App Store Connect yet"}`);
    await sleep(POLL_MS);
  }
}

// The text goes in the app's primary language: it is the one TestFlight shows where the tester's
// language has none.
async function writeWhatToTest(buildId, locale, text) {
  const whatsNew = text.slice(0, WHAT_TO_TEST_LIMIT);
  const { data } = await api("GET", `/v1/builds/${buildId}/betaBuildLocalizations`);
  const existing = data.find((l) => l.attributes.locale === locale);
  if (existing) {
    await api("PATCH", `/v1/betaBuildLocalizations/${existing.id}`, undefined, {
      data: { type: "betaBuildLocalizations", id: existing.id, attributes: { whatsNew } },
    });
  } else {
    await api("POST", "/v1/betaBuildLocalizations", undefined, {
      data: {
        type: "betaBuildLocalizations",
        attributes: { locale, whatsNew },
        relationships: { build: { data: { type: "builds", id: buildId } } },
      },
    });
  }
}

// A build already submitted (a run started again) keeps its submission.
async function submitForReview(buildId) {
  try {
    const { data } = await api("GET", `/v1/builds/${buildId}/betaAppReviewSubmission`);
    if (data) return data.attributes.betaReviewState;
  } catch (error) {
    if (!(error instanceof ApiError && error.status === 404)) throw error;
  }
  const { data } = await api("POST", "/v1/betaAppReviewSubmissions", undefined, {
    data: { type: "betaAppReviewSubmissions", relationships: { build: { data: { type: "builds", id: buildId } } } },
  });
  return data.attributes.betaReviewState;
}

const bundleId = required("BUNDLE_ID");
const number = required("BUILD");
const version = process.env.VERSION || "";

const found = await app(bundleId);
// The group is looked up before the wait, so that a wrong name fails at once.
const group = await externalGroup(found.id, process.env.TESTFLIGHT_GROUP || "");
const build = await processedBuild(found.id, number, version);
await writeWhatToTest(build.id, found.attributes.primaryLocale, required("WHAT_TO_TEST"));
await api("POST", `/v1/betaGroups/${group.id}/relationships/builds`, undefined, {
  data: [{ type: "builds", id: build.id }],
});
const review = await submitForReview(build.id);

const line = `Build ${build.attributes.version} is in the external group "${group.attributes.name}"; Beta App Review: ${review}.`;
console.log(line);
if (process.env.GITHUB_STEP_SUMMARY) appendFileSync(process.env.GITHUB_STEP_SUMMARY, `${line}\n`);
