import http from 'k6/http';
import { check, sleep } from 'k6';

export const options = {
  stages: [
    { duration: '30s', target: 10 },
    { duration: '1m',  target: 50 },
    { duration: '30s', target: 100 },
    { duration: '20s', target: 0 },
  ],
  thresholds: {
    http_req_duration: ['p(95)<300'],
    http_req_failed:   ['rate<0.01'],
  },
};

const BASE = 'http://localhost:5000';

export default function () {
  const catalog = http.get(`${BASE}/v2/_catalog`);
  check(catalog, {
    'catalog 200': r => r.status === 200,
  });

  const tags = http.get(`${BASE}/v2/testimage/tags/list`);
  check(tags, {
    'tags 200': r => r.status === 200,
  });

  const manifest = http.get(
    `${BASE}/v2/testimage/manifests/latest`,
    { headers: { 'Accept': 'application/vnd.docker.distribution.manifest.v2+json' } }
  );
  check(manifest, {
    'manifest 200':      r => r.status === 200,
    'manifest digest':   r => r.headers['Docker-Content-Digest'] !== undefined,
  });

  sleep(0.1);
}