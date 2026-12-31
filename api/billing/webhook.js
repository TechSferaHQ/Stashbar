// POST /api/billing/webhook — Polar events (Standard Webhooks signature).
// Point a Polar webhook at https://stashbar.vercel.app/api/billing/webhook with these events:
//   subscription.created, subscription.updated, subscription.active, subscription.canceled,
//   subscription.uncanceled, subscription.revoked, order.paid, order.refunded
const { send, fsGet, fsMerge, entPath, polar, verifyWebhook, readRaw } = require('../_lib/billing');

const uidOf = d => (d && (d.customer?.external_id || d.metadata?.uid || d.customer_external_id)) || null;
const when = s => (s ? new Date(s) : null);

async function onSubscription(sub) {
  const uid = uidOf(sub);
  if (!uid) return 'no uid';
  const path = entPath(uid);
  const cur = (await fsGet(path)) || {};
  if (cur.state === 'lifetime') return 'already lifetime';
  const base = { subscriptionId: sub.id, customerId: sub.customer_id || sub.customer?.id || null, updatedAt: new Date() };
  const status = sub.status;
  if (status === 'trialing') {
    await fsMerge(path, { ...base, state: sub.cancel_at_period_end ? 'trial_cancelled' : 'trial', trialUsed: true,
      trialEndsAt: when(sub.trial_end || sub.current_period_end) });
  } else if (status === 'past_due' || status === 'unpaid') {
    await fsMerge(path, { ...base, state: 'payment_failed', trialUsed: true });
  } else if (status === 'canceled' || status === 'incomplete_expired' || sub.ended_at) {
    await fsMerge(path, { ...base, state: 'expired', trialUsed: true });
  } else if (status === 'active') {
    // Paid: order.paid records Lifetime. Nothing to change here.
    await fsMerge(path, { ...base, trialUsed: true });
  }
  return status;
}

async function onOrderPaid(order) {
  const uid = uidOf(order);
  if (!uid) return 'no uid';
  const amount = (order.total_amount ?? order.amount ?? 0) / 100;
  if (amount <= 0) return 'zero order';
  await fsMerge(entPath(uid), { state: 'lifetime', trialUsed: true, paidAt: when(order.created_at) || new Date(),
    amount, currency: (order.currency || 'usd').toUpperCase(), orderId: order.id, customerId: order.customer_id || null, updatedAt: new Date() });
  // Lifetime is ours to keep now: end the subscription so Polar never charges again.
  if (order.subscription_id) {
    try { await polar('DELETE', `/v1/subscriptions/${order.subscription_id}`); } catch (e) { if (e.status !== 404 && e.status !== 403) throw e; }
  }
  return 'lifetime';
}

async function onRefund(order) {
  const uid = uidOf(order);
  if (!uid) return 'no uid';
  if (order.status && order.status !== 'refunded') return 'partial refund';
  await fsMerge(entPath(uid), { state: 'refunded', refundedAt: new Date(), updatedAt: new Date() });
  return 'refunded';
}

module.exports = async (req, res) => {
  if (req.method !== 'POST') return send(res, 405, { error: 'method' });
  const raw = await readRaw(req);
  if (!verifyWebhook(raw, req.headers)) return send(res, 401, { error: 'signature' });
  let evt; try { evt = JSON.parse(raw); } catch { return send(res, 400, { error: 'json' }); }
  const id = String(req.headers['webhook-id']).replace(/[^\w-]/g, '_');
  try {
    if (await fsGet(`billingEvents/${id}`)) return send(res, 200, { ok: true, duplicate: true });
    let result = 'ignored';
    if (evt.type?.startsWith('subscription.')) result = await onSubscription(evt.data);
    else if (evt.type === 'order.paid') result = await onOrderPaid(evt.data);
    else if (evt.type === 'order.refunded') result = await onRefund(evt.data);
    await fsMerge(`billingEvents/${id}`, { type: evt.type || '', result: String(result), at: new Date() });
    return send(res, 200, { ok: true, result });
  } catch (e) {
    console.error('webhook failed', evt.type, e.status, e.body || e);
    return send(res, 500, { error: 'retry' }); // Polar retries
  }
};

module.exports.config = { api: { bodyParser: false } };
