import { handleMarkRead, handleNotifications, runtimeFromEnv } from "../../membership/lib.js";
import { json } from "./http.js";

export async function handler(event) {
  try {
    const method = String(event.httpMethod || "").toUpperCase();
    const path = String(event.path || "").replace(/\/+$/, "");
    const authorization = event.headers?.authorization || event.headers?.Authorization || "";

    if (path === "/api/notifications") {
      if (method !== "GET") return json(405, { error: "method_not_allowed" });
      const runtime = runtimeFromEnv(process.env);
      const result = await handleNotifications(runtime, authorization);
      return json(result.status, result.body);
    }

    if (path === "/api/notifications/read") {
      if (method !== "POST") return json(405, { error: "method_not_allowed" });
      const runtime = runtimeFromEnv(process.env);
      let payload = {};
      if (event.body) {
        try {
          payload = JSON.parse(event.body);
        } catch {
          return json(400, { error: "invalid_json" });
        }
      }
      const result = await handleMarkRead(runtime, authorization, payload);
      return json(result.status, result.body);
    }

    return json(404, { error: "not_found" });
  } catch (error) {
    if (error?.statusCode === 503) {
      console.error(`[membership] ${error.message}`);
      return json(503, { error: "service_unavailable" });
    }
    console.error(`[membership] ${error.message}`);
    return json(500, { error: "notifications_failed" });
  }
}
