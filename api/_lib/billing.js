// Trial + Lifetime billing through Polar (https://polar.sh), used by /api/billing/*.
//
// Model: the person signs in, then adds a card on Polar's hosted checkout. Polar starts a
// 7-day subscription trial ($0 today). When the trial ends Polar charges $99.99; on that first
// paid order we record Lifetime and revoke the subscription so it never renews.
// People who already used a trial buy the one-time Lifetime product instead.
//
// Plans live in Firestore at entitlements/{firebaseUid}, written only here (service account).
//
// Vercel environment variables (never in code):
//   POLAR_ACCESS_TOKEN        Polar organisation access token
//   POLAR_WEBHOOK_SECRET      secret of the webhook endpoint pointing at /api/billing/webhook
//   POLAR_PRODUCT_TRIAL       product id: $99.99 subscription with a 7-day trial (card required)
//   POLAR_PRODUCT_LIFETIME    product id: $99.99 one-time Lifetime purchase (no trial)
//   POLAR_SERVER=production   use the live API (sandbox otherwise)
//   FIREBASE_SERVICE_ACCOUNT  service-account JSON (already used by /api/pay)
// Until these are set, billing reports "off" and the app keeps everything unlocked.
const crypto = require('crypto');

const PROJECT_ID = 'stashbar-a2455';
const PRICE = { amount: 99.99, currency: 'USD' };

const configured = () => Boolean(process.env.POLAR_ACCESS_TOKEN && process.env.POLAR_PRODUCT_TRIAL
  && process.env.POLAR_PRODUCT_LIFETIME && process.env.FIREBASE_SERVICE_ACCOUNT);
const polarBase = () => (process.env.POLAR_SERVER === 'production' ? 'https://api.polar.sh' : 'https://sandbox-api.polar.sh');

function origin(req) {
  const proto = req.headers['x-forwarded-proto'] || 'https';
  return `${proto}://${req.headers['x-forwarded-host'] || req.headers.host}`;
}

function send(res, status, body) {
  res.setHeader('Cache-Control', 'no-store');
  res.status(status).json(body);
}

// ---- Firebase ID token (from the Mac app) ----
let certCache = { at: 0, certs: null };
async function googleCerts() {
  if (certCache.certs && Date.now() - certCache.at < 3600_000) return certCache.certs;
  const r = await fetch('https://www.googleapis.com/robot/v1/metadata/x509/securetoken@system.gserviceaccount.com');
  if (!r.ok) throw new Error('Could not load Google certificates');
  certCache = { at: Date.now(), certs: await r.json() };
  return certCache.certs;
}

// Verifies the Bearer token and returns { uid, email, emailVerified } or null.
async function authUser(req) {
  const m = /^Bearer\s+(.+)$/i.exec(req.headers.authorization || '');
  if (!m) return null;
  const parts = m[1].split('.');
  if (parts.length !== 3) return null;
  let header, payload;
  try {
    header = JSON.parse(Buffer.from(parts[0], 'base64url').toString());
    payload = JSON.parse(Buffer.from(parts[1], 'base64url').toString());
  } catch { return null; }
  if (header.alg !== 'RS256') return null;
  const cert = (await googleCerts())[header.kid];
  if (!cert) return null;
  const ok = crypto.createVerify('RSA-SHA256').update(`${parts[0]}.${parts[1]}`).verify(cert, Buffer.from(parts[2], 'base64url'));
  const now = Math.floor(Date.now() / 1000);
  if (!ok || payload.aud !== PROJECT_ID || payload.iss !== `https://securetoken.google.com/${PROJECT_ID}`
    || !payload.sub || payload.exp < now || payload.iat > now + 300) return null;
  return { uid: payload.sub, email: (payload.email || '').toLowerCase(), emailVerified: payload.email_verified === true };
}

// ---- Firestore (service account, REST) ----
let cachedToken = null;
async function googleToken() {
  if (cachedToken && cachedToken.exp > Date.now() + 60_000) return cachedToken;
  const sa = JSON.parse(process.env.FIREBASE_SERVICE_ACCOUNT);
  const now = Math.floor(Date.now() / 1000);
  const b64 = o => Buffer.from(JSON.stringify(o)).toString('base64url');
  const unsigned = `${b64({ alg: 'RS256', typ: 'JWT' })}.${b64({ iss: sa.client_email, scope: 'https://www.googleapis.com/auth/datastore', aud: 'https://oauth2.googleapis.com/token', iat: now, exp: now + 3600 })}`;
  const jwt = `${unsigned}.${crypto.createSign('RSA-SHA256').update(unsigned).sign(sa.private_key, 'base64url')}`;
  const r = await fetch('https://oauth2.googleapis.com/token', { method: 'POST', headers: { 'Content-Type': 'application/x-www-form-urlencoded' }, body: new URLSearchParams({ grant_type: 'urn:ietf:params:oauth:grant-type:jwt-bearer', assertion: jwt }) });
  const t = await r.json();
  if (!t.access_token) throw new Error('Service account token failed');
  cachedToken = { token: t.access_token, project: sa.project_id, exp: Date.now() + t.expires_in * 1000 };
  return cachedToken;
}

const enc = v => (v === null || v === undefined ? { nullValue: null }
  : typeof v === 'boolean' ? { booleanValue: v }
  : typeof v === 'number' ? (Number.isInteger(v) ? { integerValue: String(v) } : { doubleValue: v })
  : v instanceof Date ? { timestampValue: v.toISOString() }
  : { stringValue: String(v) });
const dec = v => {
  if (!v) return null;
  if ('stringValue' in v) return v.stringValue;
  if ('booleanValue' in v) return v.booleanValue;
  if ('integerValue' in v) return Number(v.integerValue);
  if ('doubleValue' in v) return v.doubleValue;
  if ('timestampValue' in v) return new Date(v.timestampValue);
  return null;
};
const docURL = (project, path) => `https://firestore.googleapis.com/v1/projects/${project}/databases/(default)/documents/${path}`;

async function fsGet(path) {
  const { token, project } = await googleToken();
  const r = await fetch(docURL(project, path), { headers: { Authorization: `Bearer ${token}` } });
  if (r.status === 404) return null;
  if (!r.ok) throw new Error(`Firestore read failed: ${r.status}`);
  const d = await r.json();
  return Object.fromEntries(Object.entries(d.fields || {}).map(([k, v]) => [k, dec(v)]));
}

// Merges fields into the document (other fields are kept).
async function fsMerge(path, data) {
  const { token, project } = await googleToken();
  const mask = Object.keys(data).map(k => `updateMask.fieldPaths=${encodeURIComponent(k)}`).join('&');
  const fields = Object.fromEntries(Object.entries(data).map(([k, v]) => [k, enc(v)]));
  const r = await fetch(`${docURL(project, path)}?${mask}`, { method: 'PATCH', headers: { Authorization: `Bearer ${token}`, 'Content-Type': 'application/json' }, body: JSON.stringify({ fields }) });
  if (!r.ok) throw new Error(`Firestore write failed: ${r.status}`);
}

const entPath = uid => `entitlements/${uid}`;

// Lifetime bought on the website with SSLCommerz is stored by email (older format).
async function legacyLifetime(user) {
  if (!user.email || !user.emailVerified) return null;
  const e = await fsGet(entPath(user.email.replace(/\//g, '_')));
  return e && e.plan === 'lifetime' ? e : null;
}

// The plan the app sees. States: none, trial, trial_cancelled, lifetime, payment_failed, expired, refunded.
async function planFor(user) {
  const e = (await fsGet(entPath(user.uid))) || {};
  let state = e.state || 'none';
  if (state !== 'lifetime') {
    const legacy = await legacyLifetime(user);
    if (legacy) return { billing: 'on', state: 'lifetime', trialUsed: true, paidAt: legacy.updatedAt || null, amount: null, currency: null };
  }
  const trialEndsAt = e.trialEndsAt || null;
  if (state === 'trial_cancelled' && trialEndsAt && trialEndsAt < new Date()) state = 'expired';
  return {
    billing: 'on', state, trialUsed: Boolean(e.trialUsed), trialEndsAt,
    paidAt: e.paidAt || null, amount: e.amount ?? null, currency: e.currency || null, refundedAt: e.refundedAt || null,
  };
}

// ---- Polar ----
async function polar(method, path, body) {
  const r = await fetch(polarBase() + path, {
    method,
    headers: { Authorization: `Bearer ${process.env.POLAR_ACCESS_TOKEN}`, 'Content-Type': 'application/json', Accept: 'application/json' },
    body: body ? JSON.stringify(body) : undefined,
  });
  const text = await r.text();
  let json = null; try { json = text ? JSON.parse(text) : null; } catch { /* not JSON */ }
  if (!r.ok) { const err = new Error(`Polar ${method} ${path} → ${r.status}`); err.status = r.status; err.body = json || text; throw err; }
  return json;
}

// Standard Webhooks signature check (headers webhook-id, webhook-timestamp, webhook-signature).
function verifyWebhook(raw, headers) {
  const secret = process.env.POLAR_WEBHOOK_SECRET || '';
  const id = headers['webhook-id'], ts = headers['webhook-timestamp'], sig = headers['webhook-signature'];
  if (!secret || !id || !ts || !sig) return false;
  if (Math.abs(Date.now() / 1000 - Number(ts)) > 300) return false;
  const key = secret.startsWith('whsec_') ? Buffer.from(secret.slice(6), 'base64') : Buffer.from(secret, 'utf8');
  const expected = crypto.createHmac('sha256', key).update(`${id}.${ts}.${raw}`).digest();
  return String(sig).split(' ').some(part => {
    const [, value] = part.split(',');
    if (!value) return false;
    const got = Buffer.from(value, 'base64');
    return got.length === expected.length && crypto.timingSafeEqual(got, expected);
  });
}

async function readRaw(req) {
  if (typeof req.body === 'string') return req.body;
  if (Buffer.isBuffer(req.body)) return req.body.toString('utf8');
  const chunks = [];
  for await (const c of req) chunks.push(Buffer.isBuffer(c) ? c : Buffer.from(c));
  return Buffer.concat(chunks).toString('utf8');
}

module.exports = { PRICE, configured, origin, send, authUser, fsGet, fsMerge, entPath, planFor, polar, verifyWebhook, readRaw };
