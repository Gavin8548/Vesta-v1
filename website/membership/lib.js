import Stripe from "stripe";
import { createClient } from "@supabase/supabase-js";

const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const SESSION_ID_PATTERN = /^cs_(test|live)_[A-Za-z0-9]{10,128}$/;
const MAX_MARK_READ_IDS = 100;
const ACTIVATION_TITLE = "永久会员已正式开通";
const ACTIVATION_BODY = "感谢你对 Vesta 的支持！你的账号已成功升级为【永久会员】，所有永久会员权益与 Steam 游戏导入/使用权限现已生效。";
const REFUND_TITLE = "退款导致会员权益已变更";
const REFUND_BODY = "这笔付款已退款，永久会员权益已收回。如果这不是你本人的操作，请联系支持。";

export function isProductionEnv(env = process.env) {
  return env.NODE_ENV === "production" || env.RENDER === "true" || env.NETLIFY === "true";
}

function configError(message) {
  const error = new Error(message);
  error.statusCode = 503;
  return error;
}

export function runtimeFromEnv(env = process.env) {
  const production = isProductionEnv(env);
  const requestedStore = (env.MEMBERSHIP_STORE || "").trim();

  if (production) {
    if (requestedStore && requestedStore !== "supabase") {
      throw configError("生产环境禁止使用非 supabase 存储模式");
    }
    const missing = [];
    if (!env.SUPABASE_SERVICE_ROLE_KEY) missing.push("SUPABASE_SERVICE_ROLE_KEY");
    if (!env.STRIPE_WEBHOOK_SECRET) missing.push("STRIPE_WEBHOOK_SECRET");
    if (!env.STRIPE_SECRET_KEY) missing.push("STRIPE_SECRET_KEY");
    if (missing.length > 0) {
      throw configError(`生产环境缺少必需配置：${missing.join(", ")}`);
    }
  }

  const storeKind = !production && requestedStore === "memory" ? "memory" : "supabase";
  if (storeKind === "supabase" && !env.SUPABASE_SERVICE_ROLE_KEY) {
    throw configError("SUPABASE_SERVICE_ROLE_KEY 未设置，不能连接正式会员库（本地调试请显式设置 MEMBERSHIP_STORE=memory）");
  }
  const stripeKey = env.STRIPE_SECRET_KEY || (storeKind === "memory" ? "sk_test_local_placeholder" : "");
  return {
    env,
    production,
    storeKind,
    webhookSecret: env.STRIPE_WEBHOOK_SECRET || (storeKind === "memory" ? "whsec_test_local" : ""),
    stripe: new Stripe(stripeKey || "sk_test_unconfigured"),
    store: storeKind === "supabase" ? createSupabaseStore(env) : createMemoryStore(),
    paymentLink: env.STRIPE_PAYMENT_LINK || "https://buy.stripe.com/7sY7sL14b4RDfI6gKAbV604",
    supabaseUrl: env.SUPABASE_URL || "https://dcjizvqlqfczxxzafdrn.supabase.co",
    supabaseAnonKey: env.SUPABASE_ANON_KEY || ""
  };
}

export function publicConfig(runtime) {
  return {
    supabaseUrl: runtime.supabaseUrl,
    supabaseKey: runtime.supabaseAnonKey,
    stripePaymentLink: runtime.paymentLink
  };
}

export function constructStripeEvent(runtime, rawBody, signature) {
  if (!runtime.webhookSecret) {
    const error = new Error("STRIPE_WEBHOOK_SECRET 未设置");
    error.statusCode = 500;
    throw error;
  }
  return runtime.stripe.webhooks.constructEvent(rawBody, signature, runtime.webhookSecret);
}

export async function handleWebhook(runtime, rawBody, signature) {
  let event;
  try {
    event = constructStripeEvent(runtime, rawBody, signature || "");
  } catch (error) {
    const status = error.statusCode || 400;
    console.error(`[membership] 签名校验失败：${error.message}`);
    return { status, body: { error: status === 500 ? "webhook_not_configured" : "invalid_signature" } };
  }

  if (event.type === "checkout.session.completed") {
    const session = event.data.object;
    if (session.payment_status !== "paid") {
      console.log(`[membership] 忽略未支付的会话 ${session.id} status=${session.payment_status}`);
      return { status: 200, body: { ignored: true, reason: "not_paid" } };
    }
    const amount = Number(session.amount_total);
    const currency = stringOrEmpty(session.currency).toLowerCase();
    if (amount !== 2999 || currency !== "aud") {
      console.error(`[membership] 忽略金额或币种不符的会话 ${session.id} amount=${amount} currency=${currency || "无"}`);
      return { status: 200, body: { ignored: true, reason: "unexpected_amount" } };
    }
    const result = await activatePaidSession(runtime, event.id, session);
    return { status: 200, body: result };
  }

  if (event.type === "charge.refunded") {
    const charge = event.data.object;
    const result = await runtime.store.revokeRefund({
      eventId: event.id,
      paymentIntent: stringOrEmpty(charge.payment_intent),
      chargeId: stringOrEmpty(charge.id)
    });
    console.log(`[membership] 退款事件 ${event.id} matched=${result.matched === true} duplicate=${result.duplicate === true}`);
    return { status: 200, body: result };
  }

  return { status: 200, body: { ignored: true } };
}

export async function handleStatus(runtime, sessionId, authorization) {
  const cleanSessionId = stringOrEmpty(sessionId);
  if (cleanSessionId) {
    if (!SESSION_ID_PATTERN.test(cleanSessionId)) {
      return { status: 400, body: { error: "invalid_session_id" } };
    }
    const row = await runtime.store.statusBySession(cleanSessionId);
    if (!row) {
      return { status: 200, body: { isLifetimeVip: false, ready: false, paymentStatus: "pending" } };
    }
    return {
      status: 200,
      body: {
        isLifetimeVip: row.isLifetimeVip === true,
        ready: true,
        paymentStatus: row.paymentStatus
      }
    };
  }

  const user = await userFromAuthorization(runtime, authorization);
  if (!user) {
    return { status: 401, body: { error: "unauthorized" } };
  }
  const membership = await runtime.store.membershipForUser(user.id);
  return { status: 200, body: membership };
}

export async function handleNotifications(runtime, authorization) {
  const user = await userFromAuthorization(runtime, authorization);
  if (!user) return { status: 401, body: { error: "unauthorized" } };
  const messages = await runtime.store.listNotifications(user.id);
  const unread = messages.filter((item) => item.isRead !== true).length;
  return { status: 200, body: { unread, isLifetimeVip: await runtime.store.isLifetime(user.id), messages } };
}

export async function handleMarkRead(runtime, authorization, payload) {
  const user = await userFromAuthorization(runtime, authorization);
  if (!user) return { status: 401, body: { error: "unauthorized" } };
  if (Array.isArray(payload?.ids) && payload.ids.length > MAX_MARK_READ_IDS) {
    return { status: 400, body: { error: "too_many_ids" } };
  }
  const ids = Array.isArray(payload?.ids) ? payload.ids.filter((id) => UUID_PATTERN.test(String(id))) : [];
  await runtime.store.markRead(user.id, { all: payload?.all === true, ids });
  const messages = await runtime.store.listNotifications(user.id);
  const unread = messages.filter((item) => item.isRead !== true).length;
  return { status: 200, body: { unread, isLifetimeVip: await runtime.store.isLifetime(user.id), messages } };
}

async function activatePaidSession(runtime, eventId, session) {
  const email = stringOrEmpty(session.customer_details?.email || session.customer_email).toLowerCase();
  const reference = stringOrEmpty(session.client_reference_id);
  const paidAt = new Date((session.created || Math.floor(Date.now() / 1000)) * 1000).toISOString();
  const payment = {
    eventId,
    sessionId: session.id,
    email,
    amountTotal: Number.isFinite(session.amount_total) ? session.amount_total : null,
    currency: stringOrEmpty(session.currency),
    paymentIntent: stringOrEmpty(session.payment_intent),
    paidAt
  };

  let userId = null;
  if (UUID_PATTERN.test(reference)) {
    userId = await runtime.store.userIdIfExists(reference.toLowerCase());
  }
  if (!userId && email) {
    userId = await runtime.store.userIdByEmail(email);
    if (userId) {
      console.log(`[membership] client_reference_id 为空或无效，已用邮箱匹配 ${redactEmail(email)}`);
    }
  }
  if (!userId) {
    const pending = await runtime.store.recordPending({
      ...payment,
      reason: reference ? "user_not_found" : "missing_client_reference_id"
    });
    console.error(`[membership] 付款未能绑定账号 session=${session.id} email=${redactEmail(email) || "无"} reason=${pending.reason || "unmatched"}`);
    return { ok: true, pending: true, duplicate: pending.duplicate === true, isLifetimeVip: false };
  }

  const result = await runtime.store.activate({ ...payment, userId });
  console.log(`[membership] 会话 ${session.id} user=${userId} duplicate=${result.duplicate === true}`);
  return result;
}

export async function userFromAuthorization(runtime, authorization) {
  const header = stringOrEmpty(authorization);
  const allowMemoryAuth =
    runtime.storeKind === "memory"
    && !runtime.production
    && !isProductionEnv(runtime.env)
    && (runtime.env?.MEMBERSHIP_STORE || "").trim() === "memory";
  if (allowMemoryAuth) {
    const matched = /^Bearer memory:([0-9a-f-]{36})$/i.exec(header);
    if (!matched || !UUID_PATTERN.test(matched[1])) return null;
    return { id: matched[1].toLowerCase() };
  }
  const token = /^Bearer\s+(.+)$/i.exec(header)?.[1] || "";
  if (!token || !runtime.supabaseAnonKey) return null;
  const client = createClient(runtime.supabaseUrl, runtime.supabaseAnonKey, {
    auth: { persistSession: false, autoRefreshToken: false },
    global: { headers: { Authorization: `Bearer ${token}` } }
  });
  const { data, error } = await client.auth.getUser(token);
  if (error || !data?.user?.id) return null;
  return { id: data.user.id };
}

function createMemoryStore() {
  const users = new Map();
  const emails = new Map();
  const events = new Set();
  const orders = new Map();
  const notices = [];
  const pending = [];
  let chain = Promise.resolve();

  function exclusive(work) {
    const run = chain.then(work, work);
    chain = run.then(() => undefined, () => undefined);
    return run;
  }

  return {
    async userIdIfExists(id) {
      return id;
    },
    async userIdByEmail(email) {
      return emails.get(email) || null;
    },
    async activate(payment) {
      return exclusive(async () => {
        if (events.has(payment.eventId) && orders.get(payment.sessionId)?.paymentStatus === "paid") {
          return { ok: true, duplicate: true, activated: true, userId: payment.userId };
        }
        const alreadyPaid = orders.get(payment.sessionId)?.paymentStatus === "paid";
        events.add(payment.eventId);
        users.set(payment.userId, true);
        if (payment.email) emails.set(payment.email, payment.userId);
        orders.set(payment.sessionId, {
          userId: payment.userId,
          paymentStatus: "paid",
          paymentIntent: payment.paymentIntent,
          isLifetimeVip: true
        });
        if (!alreadyPaid) {
          notices.unshift(notice(payment.userId, ACTIVATION_TITLE, ACTIVATION_BODY, {
            sessionId: payment.sessionId,
            plan: "lifetime",
            activatedAt: payment.paidAt,
            category: "system"
          }));
        }
        return { ok: true, duplicate: false, activated: true, userId: payment.userId };
      });
    },
    async recordPending(payment) {
      return exclusive(async () => {
        if (events.has(payment.eventId)) {
          return { duplicate: true, reason: payment.reason };
        }
        events.add(payment.eventId);
        pending.push(payment);
        orders.set(payment.sessionId, { paymentStatus: "pending_claim", isLifetimeVip: false, userId: null });
        return { duplicate: false, reason: payment.reason };
      });
    },
    async revokeRefund({ eventId, paymentIntent }) {
      return exclusive(async () => {
        if (events.has(eventId)) return { ok: true, duplicate: true };
        events.add(eventId);
        const match = [...orders.entries()].find(([, order]) => order.paymentIntent === paymentIntent && order.paymentStatus === "paid");
        if (!match) return { ok: true, matched: false };
        const [sessionId, order] = match;
        order.paymentStatus = "refunded";
        order.isLifetimeVip = false;
        const stillPaid = [...orders.values()].some((item) => item.userId === order.userId && item.paymentStatus === "paid");
        if (!stillPaid) users.set(order.userId, false);
        notices.unshift(notice(order.userId, REFUND_TITLE, REFUND_BODY, {
          sessionId,
          plan: "lifetime",
          category: "system",
          refunded: true
        }));
        return { ok: true, matched: true, revoked: !stillPaid, userId: order.userId };
      });
    },
    async statusBySession(sessionId) {
      const order = orders.get(sessionId);
      if (!order) return null;
      const vip = order.userId ? users.get(order.userId) === true && order.paymentStatus === "paid" : false;
      return { isLifetimeVip: vip, paymentStatus: order.paymentStatus };
    },
    async membershipForUser(userId) {
      return {
        isLifetimeVip: users.get(userId) === true,
        membershipType: users.get(userId) === true ? "lifetime" : "none"
      };
    },
    async isLifetime(userId) {
      return users.get(userId) === true;
    },
    async listNotifications(userId) {
      return notices.filter((item) => item.userId === userId).map(publicNotice);
    },
    async markRead(userId, request) {
      for (const item of notices) {
        if (item.userId !== userId) continue;
        if (request.all || request.ids.includes(item.id)) item.isRead = true;
      }
    }
  };
}

function createSupabaseStore(env) {
  const admin = createClient(env.SUPABASE_URL, env.SUPABASE_SERVICE_ROLE_KEY, {
    auth: { persistSession: false, autoRefreshToken: false }
  });

  return {
    async userIdIfExists(id) {
      const { data, error } = await admin.auth.admin.getUserById(id);
      if (error || !data?.user?.id) return null;
      return data.user.id;
    },
    async userIdByEmail(email) {
      const { data, error } = await admin.rpc("find_user_id_by_email", { lookup: email });
      if (error) {
        console.error(`[membership] 邮箱反查失败：${error.message}`);
        return null;
      }
      return data || null;
    },
    async activate(payment) {
      const { data, error } = await admin.rpc("activate_lifetime_membership", {
        p_event_id: payment.eventId,
        p_session_id: payment.sessionId,
        p_user_id: payment.userId,
        p_email: payment.email,
        p_amount: payment.amountTotal,
        p_currency: payment.currency,
        p_payment_intent: payment.paymentIntent,
        p_paid_at: payment.paidAt
      });
      if (error) throw new Error(error.message);
      return data;
    },
    async recordPending(payment) {
      const { data, error } = await admin.rpc("record_pending_activation", {
        p_event_id: payment.eventId,
        p_session_id: payment.sessionId,
        p_email: payment.email,
        p_amount: payment.amountTotal,
        p_currency: payment.currency,
        p_reason: payment.reason,
        p_payload: {
          sessionId: payment.sessionId,
          amountTotal: payment.amountTotal,
          currency: payment.currency
        }
      });
      if (error) throw new Error(error.message);
      return { ...data, reason: payment.reason };
    },
    async revokeRefund(refund) {
      const { data, error } = await admin.rpc("revoke_lifetime_for_refund", {
        p_event_id: refund.eventId,
        p_payment_intent: refund.paymentIntent,
        p_charge_id: refund.chargeId
      });
      if (error) throw new Error(error.message);
      return data;
    },
    async statusBySession(sessionId) {
      const { data, error } = await admin
        .from("orders")
        .select("payment_status, user_id")
        .eq("stripe_session_id", sessionId)
        .limit(1);
      if (error) throw new Error(error.message);
      const order = data?.[0];
      if (!order) {
        const pendingRow = await admin
          .from("pending_activations")
          .select("stripe_session_id")
          .eq("stripe_session_id", sessionId)
          .limit(1);
        if (pendingRow.error) throw new Error(pendingRow.error.message);
        if (!pendingRow.data?.length) return null;
        return { isLifetimeVip: false, paymentStatus: "pending_claim" };
      }
      if (order.payment_status !== "paid") {
        return { isLifetimeVip: false, paymentStatus: order.payment_status };
      }
      const profile = await admin
        .from("profiles")
        .select("is_lifetime_vip")
        .eq("id", order.user_id)
        .limit(1);
      if (profile.error) throw new Error(profile.error.message);
      return {
        isLifetimeVip: profile.data?.[0]?.is_lifetime_vip === true,
        paymentStatus: "paid"
      };
    },
    async membershipForUser(userId) {
      const { data, error } = await admin
        .from("profiles")
        .select("is_lifetime_vip, membership_type, vip_activated_at")
        .eq("id", userId)
        .limit(1);
      if (error) throw new Error(error.message);
      const row = data?.[0];
      return {
        isLifetimeVip: row?.is_lifetime_vip === true,
        membershipType: row?.membership_type || "none",
        vipActivatedAt: row?.vip_activated_at || null
      };
    },
    async isLifetime(userId) {
      const membership = await this.membershipForUser(userId);
      return membership.isLifetimeVip === true;
    },
    async listNotifications(userId) {
      const { data, error } = await admin
        .from("notifications")
        .select("id, user_id, title, category, body, is_read, priority, metadata, created_at")
        .eq("user_id", userId)
        .order("created_at", { ascending: false })
        .limit(50);
      if (error) throw new Error(error.message);
      return (data || []).map((row) => publicNotice({
        id: row.id,
        userId: row.user_id,
        title: row.title,
        category: row.category,
        body: row.body,
        isRead: row.is_read,
        priority: row.priority,
        metadata: row.metadata,
        createdAt: row.created_at
      }));
    },
    async markRead(userId, request) {
      let query = admin.from("notifications").update({ is_read: true }).eq("user_id", userId);
      if (!request.all) query = query.in("id", request.ids);
      const { error } = await query;
      if (error) throw new Error(error.message);
    }
  };
}

function notice(userId, title, body, metadata) {
  return {
    id: crypto.randomUUID(),
    userId,
    title,
    category: "membership",
    body,
    isRead: false,
    priority: "high",
    metadata,
    createdAt: new Date().toISOString()
  };
}

function publicNotice(item) {
  return {
    id: item.id,
    title: item.title,
    category: item.category,
    body: item.body,
    isRead: item.isRead,
    priority: item.priority,
    metadata: item.metadata,
    createdAt: item.createdAt
  };
}

function stringOrEmpty(value) {
  return typeof value === "string" ? value.trim() : "";
}

function redactEmail(email) {
  if (!email || !email.includes("@")) return "";
  const [name, domain] = email.split("@");
  return `${name.slice(0, 1)}***@${domain}`;
}
