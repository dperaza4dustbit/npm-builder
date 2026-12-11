#!/usr/bin/env node
/**
 * Dual-registry npm proxy for the Lightwell factory (npm-builder).
 *
 * Dumb prefer-Lightwell passthrough — no packument merge, no SRI rewrite,
 * no version-set expansion:
 *   1. Try Lightwell (Basic auth; strip Authorization on cross-host redirects)
 *   2. On 404, fall back to UPSTREAM_REGISTRY_URL
 *   3. Append a resolve-log line for every served response (source=lightwell|npmjs)
 *   4. Rewrite absolute tarball hosts onto this proxy so clients download via us
 *
 * Listen: LIGHTWELL_AUTH_PROXY_BIND:LIGHTWELL_AUTH_PROXY_PORT (default 127.0.0.1:4874)
 * Client-facing base for rewritten dist.tarball: PROXY_PUBLIC_URL
 */
'use strict';

const http = require('http');
const https = require('https');
const zlib = require('zlib');
const fs = require('fs');
const { URL } = require('url');

const LISTEN_PORT = Number(process.env.LIGHTWELL_AUTH_PROXY_PORT || 4874);
const LISTEN_BIND = process.env.LIGHTWELL_AUTH_PROXY_BIND || '127.0.0.1';
const PUBLIC_BASE = (
  process.env.PROXY_PUBLIC_URL || `http://127.0.0.1:${LISTEN_PORT}`
).replace(/\/$/, '');
const TARGET = (
  process.env.LIGHTWELL_REGISTRY_URL ||
  process.env.TL_NPM_REGISTRY_URL ||
  'https://packages.redhat.com/api/pulp-content/lightwell/javascript/validated'
).replace(/\/$/, '');
const UPSTREAM_NPM = (process.env.UPSTREAM_REGISTRY_URL || 'https://registry.npmjs.org').replace(
  /\/$/,
  '',
);
const USER = process.env.SERVICE_ACCOUNT_USERNAME || '';
const PASS = process.env.SERVICE_ACCOUNT_PASSWORD || '';
const MISS_LOG = process.env.PROXY_MISS_LOG || '/tmp/npm-proxy-misses.jsonl';

if (!USER || !PASS) {
  console.error('dual-registry-proxy: SERVICE_ACCOUNT_USERNAME/PASSWORD required');
  process.exit(1);
}

const basic = Buffer.from(`${USER}:${PASS}`).toString('base64');
const targetBase = new URL(TARGET + '/');
const pulpOrigin = `${targetBase.protocol}//${targetBase.host}`;

function defaultPort(u) {
  return u.protocol === 'https:' ? '443' : '80';
}

function resolveLightwell(reqUrl) {
  const path = reqUrl || '/';
  if (path.startsWith('/api/pulp-content/') || path.startsWith('/pulp/content/')) {
    return pulpOrigin + path;
  }
  return new URL(path.replace(/^\//, ''), targetBase).toString();
}

function resolveNpmjs(reqUrl) {
  return new URL((reqUrl || '/').replace(/^\//, ''), UPSTREAM_NPM + '/').toString();
}

/**
 * @param {boolean} withBasic - send Pulp Basic auth on packages.redhat.com only
 */
function fetchOnce(url, headers, redirectCount, withBasic) {
  return new Promise((resolve, reject) => {
    const u = new URL(url);
    const lib = u.protocol === 'https:' ? https : http;
    const sameHost = u.hostname === targetBase.hostname;
    const reqHeaders = { ...headers, host: u.host };
    if (withBasic && sameHost) {
      reqHeaders.authorization = `Basic ${basic}`;
    } else {
      delete reqHeaders.authorization;
    }

    const req = lib.request(
      {
        protocol: u.protocol,
        hostname: u.hostname,
        port: u.port || defaultPort(u),
        path: u.pathname + u.search,
        method: 'GET',
        headers: reqHeaders,
      },
      (res) => {
        const status = res.statusCode || 0;
        if ([301, 302, 303, 307, 308].includes(status) && res.headers.location) {
          if (redirectCount >= 8) {
            reject(new Error(`too many redirects for ${url}`));
            res.resume();
            return;
          }
          const next = new URL(res.headers.location, u).toString();
          res.resume();
          const nextHost = new URL(next).hostname;
          const keepBasic = withBasic && nextHost === targetBase.hostname;
          fetchOnce(next, headers, redirectCount + 1, keepBasic).then(resolve, reject);
          return;
        }
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          resolve({ status, headers: res.headers, body: Buffer.concat(chunks) });
        });
      },
    );
    req.on('error', reject);
    req.end();
  });
}

function maybeDecode(body, headers) {
  const enc = (headers['content-encoding'] || '').toLowerCase();
  try {
    if (enc.includes('gzip') || (body.length > 2 && body[0] === 0x1f && body[1] === 0x8b)) {
      return zlib.gunzipSync(body);
    }
    if (enc.includes('deflate')) return zlib.inflateSync(body);
  } catch (_) {
    /* keep raw */
  }
  return body;
}

function rewriteAbsoluteRegistryHosts(text) {
  let out = text.replace(/https?:\/\/packages\.redhat\.com/g, PUBLIC_BASE);
  try {
    const upstreamHost = new URL(UPSTREAM_NPM).host;
    const re = new RegExp(`https?:\\/\\/${upstreamHost.replace(/\./g, '\\.')}`, 'g');
    out = out.replace(re, PUBLIC_BASE);
  } catch (_) {
    /* ignore bad UPSTREAM_REGISTRY_URL */
  }
  return out;
}

/** Parse /name/-/name-1.2.3.tgz or /@scope/name/-/name-1.2.3.tgz into fields. */
function parseMissPath(pathOnly) {
  const path = (pathOnly || '').split('?')[0];
  const tarball = path.match(
    /^\/((?:@[^/]+\/)?[^/]+)\/-\/([^/]+)-(\d+\.\d+\.\d+[^-]*?(?:-[0-9A-Za-z.-]+)?)\.tgz$/,
  );
  if (tarball) {
    return {
      path,
      kind: 'tarball',
      name: decodeURIComponent(tarball[1]),
      version: tarball[3],
    };
  }
  const packument = path.match(/^\/((?:@[^/]+\/)?[^/]+)$/);
  if (packument && !path.startsWith('/-/') && !path.startsWith('/api/')) {
    return {
      path,
      kind: 'packument',
      name: decodeURIComponent(packument[1]),
    };
  }
  return { path, kind: 'other' };
}

function logResolve(pathOnly, source, url) {
  const entry = {
    ts: new Date().toISOString(),
    source,
    url,
    ...parseMissPath(pathOnly),
  };
  fs.appendFileSync(MISS_LOG, JSON.stringify(entry) + '\n');
}

const server = http.createServer(async (req, res) => {
  const pathOnly = (req.url || '/').split('?')[0];
  if (
    (req.method === 'GET' || req.method === 'HEAD') &&
    (pathOnly === '/' || pathOnly === '/-/ping')
  ) {
    res.writeHead(200, { 'content-type': 'application/json', 'content-length': 2 });
    res.end(req.method === 'HEAD' ? undefined : '{}');
    return;
  }
  if (req.method !== 'GET' && req.method !== 'HEAD') {
    res.writeHead(405);
    res.end('method not allowed');
    return;
  }

  const path = req.url || '/';
  const hdrs = {
    accept: req.headers.accept || '*/*',
    'user-agent': req.headers['user-agent'] || 'lightwell-dual-registry-proxy',
    'accept-encoding': 'identity',
  };

  try {
    const isTarball = pathOnly.endsWith('.tgz');

    const lwUrl = resolveLightwell(path);
    let out = await fetchOnce(lwUrl, hdrs, 0, true);
    let source = 'lightwell';
    let resolvedUrl = lwUrl;

    if (out.status === 404) {
      const npmUrl = resolveNpmjs(path);
      out = await fetchOnce(npmUrl, hdrs, 0, false);
      source = 'npmjs';
      resolvedUrl = npmUrl;
    }

    if (out.status === 200 || out.status === 304) {
      logResolve(pathOnly, source, resolvedUrl);
    } else if (out.status === 401 || out.status === 403) {
      console.error(`${source} ${out.status} for ${path}`);
    }

    let raw = isTarball ? out.body : maybeDecode(out.body, out.headers);
    let ct = out.headers['content-type'] || 'application/octet-stream';

    const looksJson =
      !isTarball &&
      ((raw.length > 0 && (raw[0] === 0x7b || raw[0] === 0x5b)) || ct.includes('json'));

    if (looksJson && out.status === 200) {
      // Host rewrite only — do not merge or reshape packuments.
      let text = raw.toString('utf8');
      text = rewriteAbsoluteRegistryHosts(text);
      raw = Buffer.from(text, 'utf8');
      ct = 'application/json; charset=utf-8';
    }

    res.writeHead(out.status, {
      'content-type': ct,
      'content-length': raw.length,
      'x-npm-proxy-source': source,
    });
    res.end(req.method === 'HEAD' ? undefined : raw);
  } catch (err) {
    console.error('proxy error', path, err);
    res.writeHead(502, { 'content-type': 'text/plain' });
    res.end(String(err && err.message ? err.message : err));
  }
});

fs.writeFileSync(MISS_LOG, '');
server.listen(LISTEN_PORT, LISTEN_BIND, () => {
  console.log(`dual-registry proxy on ${LISTEN_BIND}:${LISTEN_PORT}`);
  console.log(`  public:    ${PUBLIC_BASE}`);
  console.log(`  lightwell: ${TARGET}`);
  console.log(`  upstream:  ${UPSTREAM_NPM}`);
  console.log(`  resolve log: ${MISS_LOG}`);
  console.log('  mode:      dumb prefer-Lightwell (no packument merge)');
});
