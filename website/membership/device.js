import crypto from "node:crypto";
import { createClient } from "@supabase/supabase-js";
import { userFromAuthorization } from "./lib.js";

const OTHER_MESSAGE = "该账号已绑定其他 Mac，请先在原设备解绑或点击下方自助换机解绑";
const UUID_PATTERN = /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i;
const memoryDevices = new Map();

function normalizeMachine(value) {
  const text = typeof value === "string" ? value.trim() : "";
  if (!/^[A-Za-z0-9-]{8,128}$/.test(text)) return "";
  return text;
}

function admin(runtime) {
  return createClient(runtime.env.SUPABASE_URL, runtime.env.SUPABASE_SERVICE_ROLE_KEY, {
    auth: { persistSession: false, autoRefreshToken: false }
  });
}

function safeEqual(left, right) {
  const a = Buffer.from(String(left || ""));
  const b = Buffer.from(String(right || ""));
  if (a.length === 0 || a.length !== b.length) return false;
  return crypto.timingSafeEqual(a, b);
}

function memoryRow(userId) {
  return memoryDevices.get(userId) || { machineId: "", boundAt: null, unboundAt: null, lastSelfUnbindAt: null };
}

export async function handleDeviceStatus(runtime, authorization) {
  const user = await userFromAuthorization(runtime, authorization);
  if (!user) return { status: 401, body: { error: "unauthorized" } };
  if (runtime.storeKind === "memory") {
    const row = memoryRow(user.id);
    return { status: 200, body: publicDevice(row) };
  }
  const { data, error } = await admin(runtime)
    .from("profiles")
    .select("machine_id,machine_bound_at,machine_unbound_at,last_self_unbind_at")
    .eq("id", user.id)
    .limit(1);
  if (error) {
    console.error(`[membership] 读取机器码失败：${error.message}`);
    return { status: 500, body: { error: "device_status_failed" } };
  }
  const row = data?.[0] || {};
  return {
    status: 200,
    body: publicDevice({
      machineId: row.machine_id || "",
      boundAt: row.machine_bound_at || null,
      unboundAt: row.machine_unbound_at || null,
      lastSelfUnbindAt: row.last_self_unbind_at || null
    })
  };
}

export async function handleBindDevice(runtime, authorization, machineId) {
  const user = await userFromAuthorization(runtime, authorization);
  if (!user) return { status: 401, body: { error: "unauthorized" } };
  const clean = normalizeMachine(machineId);
  if (!clean) return { status: 400, body: { error: "invalid_machine" } };
  if (runtime.storeKind === "memory") {
    const row = memoryRow(user.id);
    if (!row.machineId) {
      memoryDevices.set(user.id, { ...row, machineId: clean, boundAt: new Date().toISOString() });
      return { status: 200, body: { ok: true, bound: true, same: false } };
    }
    if (row.machineId === clean) return { status: 200, body: { ok: true, bound: true, same: true } };
    return { status: 409, body: { ok: false, code: "other_machine", message: OTHER_MESSAGE } };
  }
  const { data, error } = await admin(runtime).rpc("bind_machine_for_user", {
    p_user_id: user.id,
    p_machine_id: clean
  });
  if (error) {
    console.error(`[membership] 绑定机器码失败：${error.message}`);
    return { status: 500, body: { error: "bind_failed" } };
  }
  if (data?.code === "other_machine") {
    return { status: 409, body: { ok: false, code: "other_machine", message: OTHER_MESSAGE } };
  }
  return { status: 200, body: data };
}

export async function handleSelfUnbind(runtime, authorization) {
  const user = await userFromAuthorization(runtime, authorization);
  if (!user) return { status: 401, body: { error: "unauthorized" } };
  if (runtime.storeKind === "memory") {
    const row = memoryRow(user.id);
    if (row.lastSelfUnbindAt && Date.now() - Date.parse(row.lastSelfUnbindAt) < 30 * 24 * 60 * 60 * 1000) {
      return { status: 429, body: { ok: false, code: "cooldown", retryAt: new Date(Date.parse(row.lastSelfUnbindAt) + 30 * 24 * 60 * 60 * 1000).toISOString() } };
    }
    const now = new Date().toISOString();
    memoryDevices.set(user.id, { machineId: "", boundAt: null, unboundAt: now, lastSelfUnbindAt: now });
    return { status: 200, body: { ok: true, unbound: true, unboundAt: now } };
  }
  const { data, error } = await admin(runtime).rpc("self_unbind_machine", { p_user_id: user.id });
  if (error) {
    console.error(`[membership] 自助解绑失败：${error.message}`);
    return { status: 500, body: { error: "unbind_failed" } };
  }
  if (data?.code === "cooldown") {
    return { status: 429, body: { ...data, message: "每 30 天只能自助换机 1 次，请稍后再试。" } };
  }
  if (!data || data.ok === false) {
    return { status: 409, body: data || { ok: false, error: "unbind_failed" } };
  }
  return { status: 200, body: data };
}

export async function handleAdminClearMachine(runtime, secretHeader, payload) {
  const expected = String(runtime.env.MEMBERSHIP_ADMIN_SECRET || "");
  if (!expected) return { status: 503, body: { error: "admin_not_configured" } };
  if (!safeEqual(secretHeader, expected)) return { status: 401, body: { error: "unauthorized" } };
  const rawUserId = typeof payload?.userId === "string" ? payload.userId.trim() : "";
  const email = typeof payload?.email === "string" ? payload.email.trim().toLowerCase() : "";
  if (rawUserId && !UUID_PATTERN.test(rawUserId)) {
    return { status: 400, body: { error: "invalid_user_id" } };
  }
  if (email && (email.length > 254 || !email.includes("@"))) {
    return { status: 400, body: { error: "invalid_email" } };
  }
  if (!rawUserId && !email) {
    return { status: 400, body: { error: "missing_user" } };
  }
  let userId = rawUserId.toLowerCase();
  if (!userId && email) userId = await runtime.store.userIdByEmail(email);
  if (!userId) return { status: 404, body: { error: "user_not_found" } };
  if (runtime.storeKind === "memory") {
    memoryDevices.set(userId, { machineId: "", boundAt: null, unboundAt: new Date().toISOString(), lastSelfUnbindAt: null });
    return { status: 200, body: { ok: true, cleared: true } };
  }
  const { data, error } = await admin(runtime).rpc("admin_clear_machine", { p_user_id: userId });
  if (error) {
    console.error(`[membership] 管理员清空机器码失败：${error.message}`);
    return { status: 500, body: { error: "admin_clear_failed" } };
  }
  return { status: 200, body: data };
}

function publicDevice(row) {
  const bound = Boolean(row.machineId && String(row.machineId).trim());
  return {
    bound,
    boundAt: row.boundAt || null,
    unboundAt: row.unboundAt || null,
    cooldownUntil: cooldownUntil(row.lastSelfUnbindAt)
  };
}

function cooldownUntil(lastSelfUnbindAt) {
  if (!lastSelfUnbindAt) return null;
  const start = Date.parse(lastSelfUnbindAt);
  if (!Number.isFinite(start)) return null;
  const until = start + 30 * 24 * 60 * 60 * 1000;
  return until > Date.now() ? new Date(until).toISOString() : null;
}
