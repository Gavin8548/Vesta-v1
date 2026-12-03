import express from "express";
import rateLimit from "express-rate-limit";
import path from "node:path";
import { fileURLToPath } from "node:url";
import {
  handleAdminClearMachine,
  handleBindDevice,
  handleDeviceStatus,
  handleSelfUnbind
} from "./device.js";
import {
  handleMarkRead,
  handleNotifications,
  handleStatus,
  handleWebhook,
  publicConfig,
  runtimeFromEnv
} from "./lib.js";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const runtime = runtimeFromEnv(process.env);
const app = express();
app.disable("x-powered-by");
app.set("trust proxy", 1);

const CSP_HEADER = [
  "default-src 'self'",
  "base-uri 'self'",
  "object-src 'none'",
  "frame-ancestors 'none'",
  "script-src 'self' 'unsafe-inline' https://cdn.tailwindcss.com https://cdn.jsdelivr.net",
  "style-src 'self' 'unsafe-inline'",
  "img-src 'self' data:",
  "font-src 'self' data:",
  "connect-src 'self' https://vesta-v1.onrender.com https://*.supabase.co wss://*.supabase.co",
  "frame-src https://buy.stripe.com https://checkout.stripe.com https://js.stripe.com",
  "form-action 'self' https://buy.stripe.com https://checkout.stripe.com"
].join("; ");

app.use((_request, response, next) => {
  response.setHeader("X-Frame-Options", "DENY");
  response.setHeader("X-Content-Type-Options", "nosniff");
  response.setHeader("Referrer-Policy", "strict-origin-when-cross-origin");
  response.setHeader("Strict-Transport-Security", "max-age=31536000; includeSubDomains");
  response.setHeader("Content-Security-Policy", CSP_HEADER);
  next();
});

const adminLimiter = rateLimit({
  windowMs: 15 * 60 * 1000,
  limit: 10,
  standardHeaders: "draft-7",
  legacyHeaders: false,
  message: { error: "rate_limited" }
});

const statusLimiter = rateLimit({
  windowMs: 60 * 1000,
  limit: 30,
  standardHeaders: "draft-7",
  legacyHeaders: false,
  message: { error: "rate_limited" }
});

const apiLimiter = rateLimit({
  windowMs: 60 * 1000,
  limit: 60,
  standardHeaders: "draft-7",
  legacyHeaders: false,
  skip: (request) => request.path.startsWith("/membership/admin") || request.path === "/membership/status",
  message: { error: "rate_limited" }
});

app.use("/api/membership/admin", adminLimiter);
app.use("/api/membership/status", statusLimiter);
app.use("/api", apiLimiter);

app.post("/api/stripe/webhook", express.raw({ type: "application/json" }), async (request, response) => {
  try {
    const result = await handleWebhook(runtime, request.body, request.get("stripe-signature"));
    response.status(result.status).json(result.body);
  } catch (error) {
    console.error(`[membership] webhook 处理失败：${error.message}`);
    response.status(500).json({ error: "webhook_failed" });
  }
});

app.use(express.json({ limit: "32kb" }));
app.use((error, _request, response, next) => {
  if (error?.type === "entity.parse.failed" || (error instanceof SyntaxError && error.status === 400)) {
    response.status(400).json({ error: "invalid_json" });
    return;
  }
  if (error?.type === "entity.too.large") {
    response.status(413).json({ error: "payload_too_large" });
    return;
  }
  next(error);
});

app.get("/api/public-config", (_request, response) => {
  response.json(publicConfig(runtime));
});

app.get("/api/membership/status", async (request, response) => {
  try {
    const result = await handleStatus(runtime, request.query.session_id, request.get("authorization"));
    response.status(result.status).json(result.body);
  } catch (error) {
    console.error(`[membership] 状态查询失败：${error.message}`);
    response.status(500).json({ error: "status_failed" });
  }
});

app.get("/api/notifications", async (request, response) => {
  try {
    const result = await handleNotifications(runtime, request.get("authorization"));
    response.status(result.status).json(result.body);
  } catch (error) {
    console.error(`[membership] 消息查询失败：${error.message}`);
    response.status(500).json({ error: "notifications_failed" });
  }
});

app.post("/api/notifications/read", async (request, response) => {
  try {
    const result = await handleMarkRead(runtime, request.get("authorization"), request.body);
    response.status(result.status).json(result.body);
  } catch (error) {
    console.error(`[membership] 标记已读失败：${error.message}`);
    response.status(500).json({ error: "mark_read_failed" });
  }
});

app.get("/api/membership/device", async (request, response) => {
  try {
    const result = await handleDeviceStatus(runtime, request.get("authorization"));
    response.status(result.status).json(result.body);
  } catch (error) {
    console.error(`[membership] 机器码查询失败：${error.message}`);
    response.status(500).json({ error: "device_status_failed" });
  }
});

app.post("/api/membership/bind-device", async (request, response) => {
  try {
    const result = await handleBindDevice(runtime, request.get("authorization"), request.body?.machineId);
    response.status(result.status).json(result.body);
  } catch (error) {
    console.error(`[membership] 绑定机器码失败：${error.message}`);
    response.status(500).json({ error: "bind_failed" });
  }
});

app.post("/api/membership/unbind-device", async (request, response) => {
  try {
    const result = await handleSelfUnbind(runtime, request.get("authorization"));
    response.status(result.status).json(result.body);
  } catch (error) {
    console.error(`[membership] 自助解绑失败：${error.message}`);
    response.status(500).json({ error: "unbind_failed" });
  }
});

app.post("/api/membership/admin/clear-machine", async (request, response) => {
  try {
    const result = await handleAdminClearMachine(runtime, request.get("x-vesta-admin-secret"), request.body);
    response.status(result.status).json(result.body);
  } catch (error) {
    console.error(`[membership] 管理员清空机器码失败：${error.message}`);
    response.status(500).json({ error: "admin_clear_failed" });
  }
});

const PUBLIC_STATIC_FILES = {
  "/": "index.html",
  "/index.html": "index.html",
  "/login": "login.html",
  "/login.html": "login.html",
  "/checkout": "checkout.html",
  "/checkout.html": "checkout.html",
  "/messages": "messages.html",
  "/messages.html": "messages.html",
  "/account": "account.html",
  "/account.html": "account.html",
  "/payment/success": "payment/success.html",
  "/payment/success.html": "payment/success.html",
  "/auth-client.js": "auth-client.js",
  "/membership.css": "membership.css",
  "/vesta-mark.png": "vesta-mark.png",
  "/downloads/Vesta.dmg": "downloads/Vesta.dmg",
  "/downloads/Vesta-v1.dmg": "downloads/Vesta-v1.dmg"
};

app.get(Object.keys(PUBLIC_STATIC_FILES), (request, response) => {
  const relativePath = PUBLIC_STATIC_FILES[request.path];
  response.sendFile(path.join(root, relativePath));
});

app.use((_request, response) => {
  response.status(404).end();
});

const port = Number(process.env.PORT || 8787);
const host = process.env.HOST || "0.0.0.0";
const server = app.listen(port, host, () => {
  console.log(`[membership] 监听 http://${host}:${port} 存储=${runtime.storeKind}`);
});

export { server };
