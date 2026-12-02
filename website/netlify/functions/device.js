import {
  handleAdminClearMachine,
  handleBindDevice,
  handleDeviceStatus,
  handleSelfUnbind
} from "../../membership/device.js";
import { runtimeFromEnv } from "../../membership/lib.js";
import { json } from "./http.js";

export async function handler(event) {
  try {
    const runtime = runtimeFromEnv(process.env);
    const authorization = event.headers?.authorization || event.headers?.Authorization || "";
    const path = event.path || "";
    if (event.httpMethod === "GET") {
      const result = await handleDeviceStatus(runtime, authorization);
      return json(result.status, result.body);
    }
    const body = event.body ? JSON.parse(event.body) : {};
    if (path.endsWith("/bind-device")) {
      const result = await handleBindDevice(runtime, authorization, body.machineId);
      return json(result.status, result.body);
    }
    if (path.endsWith("/clear-machine")) {
      const secret = event.headers?.["x-vesta-admin-secret"] || event.headers?.["X-Vesta-Admin-Secret"] || "";
      const result = await handleAdminClearMachine(runtime, secret, body);
      return json(result.status, result.body);
    }
    const result = await handleSelfUnbind(runtime, authorization);
    return json(result.status, result.body);
  } catch (error) {
    console.error(`[membership] ${error.message}`);
    return json(500, { error: "device_failed" });
  }
}
