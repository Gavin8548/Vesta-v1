import express from "express";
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

app.get(["/payment/success", "/login", "/checkout", "/messages", "/account"], (request, response) => {
  const file = {
    "/payment/success": "payment/success.html",
    "/login": "login.html",
    "/checkout": "checkout.html",
    "/messages": "messages.html",
    "/account": "account.html"
  }[request.path];
  response.sendFile(path.join(root, file));
});

app.use((request, response, next) => {
  if (request.path.startsWith("/membership") || request.path.startsWith("/netlify")) {
    response.status(404).end();
    return;
  }
  next();
});
app.use(express.static(root));

const port = Number(process.env.PORT || 8787);
const host = process.env.HOST || "0.0.0.0";
const server = app.listen(port, host, () => {
  console.log(`[membership] 监听 http://${host}:${port} 存储=${runtime.storeKind}`);
});

export { server };
