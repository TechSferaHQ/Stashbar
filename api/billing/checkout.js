// POST /api/billing/checkout — creates a Polar checkout and returns its URL.
// First time: the 7-day trial subscription (card required, $0 today).
// Trial already used (or ended / refunded): the one-time Lifetime product, charged now.
const { configured, origin, send, authUser, planFor, polar } = require('../_lib/billing');

module.exports = async (req, res) => {
  if (req.method !== 'POST') return send(res, 405, { error: 'method' });
  if (!configured()) return send(res, 503, { error: 'billing_off' });
  try {
    const user = await authUser(req);
    if (!user) return send(res, 401, { error: 'auth' });
    const plan = await planFor(user);
    if (plan.state === 'lifetime') return send(res, 200, { state: 'lifetime' });
    const trial = !plan.trialUsed;
    const body = {
      products: [trial ? process.env.POLAR_PRODUCT_TRIAL : process.env.POLAR_PRODUCT_LIFETIME],
      external_customer_id: user.uid,
      metadata: { uid: user.uid, kind: trial ? 'trial' : 'lifetime' },
      success_url: `${origin(req)}/billing/done?checkout_id={CHECKOUT_ID}`,
    };
    if (user.email && user.emailVerified) body.customer_email = user.email;
    const c = await polar('POST', '/v1/checkouts/', body);
    return send(res, 200, { url: c.url, mode: trial ? 'trial' : 'lifetime' });
  } catch (e) {
    console.error('checkout failed', e.status, e.body || e);
    return send(res, 502, { error: 'checkout_unavailable' });
  }
};
