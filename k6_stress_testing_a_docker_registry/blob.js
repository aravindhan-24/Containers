import http from 'k6/http';
import { check } from 'k6';

export const options = {
  stages: [
    { duration: '20s', target: 5  },
    { duration: '1m',  target: 20 },
    { duration: '30s', target: 40 },
    { duration: '20s', target: 0  },
  ],
  thresholds: {
    http_req_duration: ['p(95)<5000'],
    http_req_failed:   ['rate<0.02'],
  },
};

const BASE   = 'http://localhost:5000';
const DIGEST = __ENV.DIGEST; // passed at runtime via -e flag

export default function () {
  const head = http.head(`${BASE}/v2/testimage/blobs/${DIGEST}`);
  check(head, { 'blob exists': r => r.status === 200 });

  const blob = http.get(`${BASE}/v2/testimage/blobs/${DIGEST}`);
  check(blob, { 'blob 200': r => r.status === 200 });
}