import http from "k6/http";
import { check, sleep } from "k6";
import { Rate, Trend, Counter } from "k6/metrics";
import crypto from "k6/crypto";

// ─── Custom Metrics ───────────────────────────────────────────────────────────
const pushSuccessRate = new Rate("docker_push_success_rate");
const manifestPushDuration = new Trend("manifest_push_duration_ms");
const blobPushDuration = new Trend("blob_push_duration_ms");
const totalPushes = new Counter("total_push_attempts");

// ─── Configuration ────────────────────────────────────────────────────────────
const REGISTRY_HOST = __ENV.REGISTRY_HOST || "http://localhost:5000";
const REGISTRY_USER = __ENV.REGISTRY_USER || "";
const REGISTRY_PASS = __ENV.REGISTRY_PASS || "";
const IMAGE_NAME = __ENV.IMAGE_NAME || "test-image";

const authHeader =
  REGISTRY_USER && REGISTRY_PASS
    ? { Authorization: "Basic " + btoa(`${REGISTRY_USER}:${REGISTRY_PASS}`) }
    : {};

// ─── Load Profile ─────────────────────────────────────────────────────────────
export const options = {
  scenarios: {
    ramp_up: {
      executor: "ramping-vus",
      startVUs: 1,
      stages: [
        { duration: "30s", target: 5 },
        { duration: "1m", target: 10 },
        { duration: "2m", target: 10 },
        { duration: "30s", target: 0 },
      ],
    },
  },
  thresholds: {
    docker_push_success_rate: ["rate>0.95"],
    manifest_push_duration_ms: ["p(95)<5000"],
    blob_push_duration_ms: ["p(95)<10000"],
    http_req_failed: ["rate<0.05"],
  },
};

// ─── Helpers ──────────────────────────────────────────────────────────────────

// k6/crypto.sha256 hashes strings — same bytes as what http sends for string bodies
function sha256Digest(str) {
  return "sha256:" + crypto.sha256(str, "hex");
}

// 64 KB of repeating printable chars — send as string so hash == uploaded bytes
function makeLayerStr(sizeKB = 64) {
  return "A".repeat(sizeKB * 1024);
}

function makeManifest(configDigest, configSize, layerDigest, layerSize) {
  return JSON.stringify({
    schemaVersion: 2,
    mediaType: "application/vnd.docker.distribution.manifest.v2+json",
    config: {
      mediaType: "application/vnd.docker.container.image.v1+json",
      size: configSize,
      digest: configDigest,
    },
    layers: [
      {
        mediaType: "application/vnd.docker.image.rootfs.diff.tar.gzip",
        size: layerSize,
        digest: layerDigest,
      },
    ],
  });
}

// Resolve a Location header that may be a relative path or full URL
function resolveLocation(location) {
  if (!location) return null;
  if (location.startsWith("http://") || location.startsWith("https://")) {
    return location;
  }
  return `${REGISTRY_HOST}${location}`;
}

// ─── Push Steps ───────────────────────────────────────────────────────────────

function startBlobUpload(repo) {
  const res = http.post(
    `${REGISTRY_HOST}/v2/${repo}/blobs/uploads/`,
    null,
    { headers: authHeader }
  );
  check(res, { "blob upload initiated (202)": (r) => r.status === 202 });
  const loc = res.headers["Location"] || res.headers["location"] || null;
  return resolveLocation(loc);
}

// body is a plain string — k6/crypto.sha256 and http both treat it as UTF-8 bytes
function uploadBlob(uploadUrl, body, digest) {
  const start = Date.now();

  const patchRes = http.patch(uploadUrl, body, {
    headers: { ...authHeader, "Content-Type": "application/octet-stream" },
  });
  check(patchRes, {
    "blob PATCH accepted": (r) => r.status === 202 || r.status === 204,
  });

  // Follow updated Location from PATCH if the registry provides one
  const rawLoc = patchRes.headers["Location"] || patchRes.headers["location"];
  const putBase = resolveLocation(rawLoc) || uploadUrl;

  const sep = putBase.includes("?") ? "&" : "?";
  // Empty body — blob bytes were already sent in PATCH; PUT only commits
  const putRes = http.put(`${putBase}${sep}digest=${digest}`, null, {
    headers: { ...authHeader, "Content-Type": "application/octet-stream" },
  });

  if (putRes.status !== 201) {
    console.log(`PUT ${putRes.url} → ${putRes.status}: ${putRes.body}`);
  }
  check(putRes, { "blob PUT committed (201)": (r) => r.status === 201 });

  blobPushDuration.add(Date.now() - start);
  return putRes.status === 201;
}

function pushManifest(repo, tag, manifest) {
  const start = Date.now();
  const res = http.put(
    `${REGISTRY_HOST}/v2/${repo}/manifests/${tag}`,
    manifest,
    {
      headers: {
        ...authHeader,
        "Content-Type": "application/vnd.docker.distribution.manifest.v2+json",
      },
    }
  );
  if (res.status !== 201) {
    console.log(`manifest PUT → ${res.status}: ${res.body}`);
  }
  check(res, { "manifest pushed (201)": (r) => r.status === 201 });
  manifestPushDuration.add(Date.now() - start);
  return res.status === 201;
}

// ─── Main VU Loop ─────────────────────────────────────────────────────────────

export default function () {
  totalPushes.add(1);

  const tag = `load-${__VU}-${__ITER}-${Date.now()}`;
  const repo = IMAGE_NAME;

  const layerStr = makeLayerStr(64);
  const configStr = JSON.stringify({
    architecture: "amd64",
    os: "linux",
    rootfs: { type: "layers", diff_ids: [] },
  });

  // Digest and size computed over the exact strings that will be sent
  const layerDigest = sha256Digest(layerStr);
  const configDigest = sha256Digest(configStr);

  const manifest = makeManifest(
    configDigest,
    configStr.length,
    layerDigest,
    layerStr.length
  );

  let success = false;

  const configUploadUrl = startBlobUpload(repo);
  if (configUploadUrl) {
    const configOk = uploadBlob(configUploadUrl, configStr, configDigest);
    if (configOk) {
      const layerUploadUrl = startBlobUpload(repo);
      if (layerUploadUrl) {
        const layerOk = uploadBlob(layerUploadUrl, layerStr, layerDigest);
        if (layerOk) {
          success = pushManifest(repo, tag, manifest);
        }
      }
    }
  }

  pushSuccessRate.add(success);
  sleep(Math.random() * 2 + 1);
}

// ─── Lifecycle ────────────────────────────────────────────────────────────────

export function setup() {
  const res = http.get(`${REGISTRY_HOST}/v2/`, { headers: authHeader });
  if (res.status !== 200 && res.status !== 401) {
    throw new Error(
      `Registry not reachable at ${REGISTRY_HOST}/v2/ (status ${res.status})`
    );
  }
  console.log(`Registry OK at ${REGISTRY_HOST}`);
}

export function teardown() {
  console.log("Load test complete. Check the summary above for results.");
}
