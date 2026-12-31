// GET /api/billing/status — the signed-in person's plan. Bearer = Firebase ID token.
const { configured, send, authUser, planFor } = require('../_lib/billing');

module.exports = async (req, res) => {
  if (req.method !== 'GET') return send(res, 405, { error: 'method' });
  if (!configured()) return send(res, 200, { billing: 'off', state: 'none', trialUsed: false });
  try {
    const user = await authUser(req);
    if (!user) return send(res, 401, { error: 'auth' });
    return send(res, 200, await planFor(user));
  } catch (e) {
    console.error('billing status failed', e);
    return send(res, 502, { error: 'unavailable' });
  }
};
