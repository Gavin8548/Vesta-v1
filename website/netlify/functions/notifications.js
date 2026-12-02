import { handleMarkRead, handleNotifications, runtimeFromEnv } from "../../membership/lib.js";
import { json } from "./http.js";

export async function handler(event) {
  try {
    const runtime = runtimeFromEnv(process.env);
    const authorization = event.headers?.authorization || event.headers?.Authorization || "";
    const result = event.httpMethod === "POST"
      ? await handleMarkRead(runtime, authorization, JSON.parse(event.body || "{}"))
      : await handleNotifications(runtime, authorization);
    return json(result.status, result.body);
  } catch (error) {
    console.error(`[membership] ${error.message}`);
    return json(500, { error: "notifications_failed" });
  }
}
