import {
  handleAdminClearMachine,
  handleBindDevice,
  handleDeviceStatus,
  handleSelfUnbind
} from "../../membership/device.js";
import { runtimeFromEnv } from "../../membership/lib.js";
import { json } from "./http.js";

function parseJsonBody(raw) {
  if (!raw) return {};
  try {
    return JSON.parse(raw);
  } catch {
    const error = new Error("invalid_json");
    error.statusCode = 400;
    throw error;
  }
}

export async function handler(event) {
  try {
    const method = String(event.httpMethod || "").toUpperCase();
    const path = String(event.path || "").replace(/\/+$/, "");
    const authorization = event.headers?.authorization || event.headers?.Authorization || "";

    if (path === "/api/membership/device") {
      if (method !== "GET") return json(405, { error: "method_not_allowed" });
      const runtime = runtimeFromEnv(process.env);
      const result = await handleDeviceStatus(runtime, authorization);
      return json(result.status, result.body);
    }

    if (path === "/api/membership/bind-device") {
      if (method !== "POST") return json(405, { error: "method_not_allowed" });
      const runtime = runtimeFromEnv(process.env);
      const body = parseJsonBody(event.body);
      const result = await handleBindDevice(runtime, authorization, body?.machineId);
      return json(result.status, result.body);
    }

    if (path === "/api/membership/unbind-device") {
      if (method !== "POST") return json(405, { error: "method_not_allowed" });
      const runtime = runtimeFromEnv(process.env);
      const result = await handleSelfUnbind(runtime, authorization);
      return json(result.status, result.body);
    }

    if (path === "/api/membership/admin/clear-machine") {
      if (method !== "POST") return json(405, { error: "method_not_allowed" });
      const runtime = runtimeFromEnv(process.env);
      const body = parseJsonBody(event.body);
      const secret = event.headers?.["x-vesta-admin-secret"] || event.headers?.["X-Vesta-Admin-Secret"] || "";
      const result = await handleAdminClearMachine(runtime, secret, body);
      return json(result.status, result.body);
    }

    return json(404, { error: "not_found" });
  } catch (error) {
    if (error?.statusCode === 400) return json(400, { error: "invalid_json" });
    if (error?.statusCode === 503) {
      console.error(`[membership] ${error.message}`);
      return json(503, { error: "service_unavailable" });
    }
    console.error(`[membership] ${error.message}`);
    return json(500, { error: "device_failed" });
  }
}
