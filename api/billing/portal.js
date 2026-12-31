// POST /api/billing/portal — a one-time link to Polar's customer portal
// (update card, cancel or resume the trial, receipts).
const { configured, send, authUser, polar } = require('../_lib/billing');

module.exports = async (req, res) => {
  if (req.method !== 'POST') return send(res, 405, { error: 'method' });
  if (!configured()) return send(res, 503, { error: 'billing_off' });
  try {
    const user = await authUser(req);
    if (!user) return send(res, 401, { error: 'auth' });
    const s = await polar('POST', '/v1/customer-sessions/', { external_customer_id: user.uid });
    return send(res, 200, { url: s.customer_portal_url });
  } catch (e) {
    console.error('portal failed', e.status, e.body || e);
    return send(res, e.status === 404 || e.status === 422 ? 404 : 502, { error: 'portal_unavailable' });
  }
};
