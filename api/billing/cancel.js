// POST /api/billing/cancel — called by the app right before "Delete account".
// Ends a running trial so the person is never charged. Lifetime purchases are not touched.
const { configured, send, authUser, fsGet, fsMerge, entPath, polar } = require('../_lib/billing');

module.exports = async (req, res) => {
  if (req.method !== 'POST') return send(res, 405, { error: 'method' });
  if (!configured()) return send(res, 200, { ok: true, billing: 'off' });
  try {
    const user = await authUser(req);
    if (!user) return send(res, 401, { error: 'auth' });
    const e = (await fsGet(entPath(user.uid))) || {};
    if (e.subscriptionId && e.state !== 'lifetime') {
      try { await polar('DELETE', `/v1/subscriptions/${e.subscriptionId}`); } catch (err) { if (err.status !== 404) throw err; }
      await fsMerge(entPath(user.uid), { state: 'expired', updatedAt: new Date() });
    }
    return send(res, 200, { ok: true });
  } catch (e) {
    console.error('cancel failed', e.status, e.body || e);
    return send(res, 502, { error: 'cancel_failed' });
  }
};
