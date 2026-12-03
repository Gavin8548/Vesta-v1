import Stripe from "stripe";

const secret = process.env.STRIPE_WEBHOOK_SECRET || "whsec_test_local";
const base = process.env.MEMBERSHIP_BASE_URL || "http://127.0.0.1:8787";
const stripe = new Stripe(process.env.STRIPE_SECRET_KEY || "sk_test_local_placeholder");
const userId = "11111111-1111-4111-8111-111111111111";
const email = "vip@example.com";

async function post(event) {
  const payload = JSON.stringify(event);
  const signature = stripe.webhooks.generateTestHeaderString({ payload, secret });
  const response = await fetch(`${base}/api/stripe/webhook`, {
    method: "POST",
    headers: {
      "content-type": "application/json",
      "stripe-signature": signature
    },
    body: payload
  });
  const body = await response.json();
  return { status: response.status, body };
}

function event(id, type, object) {
  return { id, object: "event", type, data: { object } };
}

const paidSession = {
  id: "cs_test_local000001",
  object: "checkout.session",
  payment_status: "paid",
  client_reference_id: userId,
  customer_details: { email },
  customer_email: email,
  amount_total: 2999,
  currency: "aud",
  payment_intent: "pi_test_local_1",
  created: Math.floor(Date.now() / 1000)
};

const first = await post(event("evt_test_paid_1", "checkout.session.completed", paidSession));
const replay = await post(event("evt_test_paid_1", "checkout.session.completed", paidSession));
const status = await fetch(`${base}/api/membership/status?session_id=${paidSession.id}`).then((response) => response.json());
const inbox = await fetch(`${base}/api/notifications`, {
  headers: { authorization: `Bearer memory:${userId}` }
}).then((response) => response.json());

const unmatched = await post(event("evt_test_unmatched_1", "checkout.session.completed", {
  ...paidSession,
  id: "cs_test_unmatched01",
  client_reference_id: "",
  customer_details: { email: "nobody@example.com" },
  customer_email: "nobody@example.com",
  payment_intent: "pi_test_unmatched_1"
}));

const refund = await post(event("evt_test_refund_1", "charge.refunded", {
  id: "ch_test_local_1",
  object: "charge",
  payment_intent: "pi_test_local_1",
  amount: 2999,
  amount_refunded: 2999,
  currency: "aud",
  refunded: true
}));
const afterRefund = await fetch(`${base}/api/membership/status?session_id=${paidSession.id}`).then((response) => response.json());

const emailOnly = await post(event("evt_test_email_1", "checkout.session.completed", {
  ...paidSession,
  id: "cs_test_email000001",
  client_reference_id: "",
  payment_intent: "pi_test_email_1"
}));
const restored = await fetch(`${base}/api/membership/status?session_id=cs_test_email000001`).then((response) => response.json());
const forged = await fetch(`${base}/api/stripe/webhook`, {
  method: "POST",
  headers: { "content-type": "application/json", "stripe-signature": "t=1,v1=forged" },
  body: "{}"
});

const failures = [];
if (first.status !== 200 || first.body.activated !== true) failures.push(`首次开通失败 ${JSON.stringify(first)}`);
if (replay.status !== 200 || replay.body.duplicate !== true) failures.push(`重放没有被拦住 ${JSON.stringify(replay)}`);
if (inbox.unread !== 1 || inbox.messages?.[0]?.title !== "永久会员已正式开通") failures.push(`站内消息不正确 ${JSON.stringify(inbox)}`);
if (status.isLifetimeVip !== true) failures.push(`支付后状态不是永久会员 ${JSON.stringify(status)}`);
if (unmatched.status !== 200 || unmatched.body.pending !== true) failures.push(`未匹配订单没有进入待认领 ${JSON.stringify(unmatched)}`);
if (emailOnly.status !== 200 || emailOnly.body.activated !== true) failures.push(`邮箱兜底没有匹配 ${JSON.stringify(emailOnly)}`);
if (refund.status !== 200 || refund.body.revoked !== true) failures.push(`退款没有撤销会员 ${JSON.stringify(refund)}`);
if (afterRefund.isLifetimeVip !== false) failures.push(`退款后仍是永久会员 ${JSON.stringify(afterRefund)}`);
if (restored.isLifetimeVip !== true) failures.push(`邮箱兜底后没有重新开通 ${JSON.stringify(restored)}`);
if (forged.status !== 400) failures.push(`伪造签名没有返回 400，实际 ${forged.status}`);

if (failures.length) {
  console.error(failures.join("\n"));
  process.exit(1);
}

console.log("模拟闭环通过：签名校验、开通、幂等、站内消息、邮箱兜底、待认领、退款撤销");
