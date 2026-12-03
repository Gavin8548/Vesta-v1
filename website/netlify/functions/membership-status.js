import { handleStatus, runtimeFromEnv } from "../../membership/lib.js";
import { json } from "./http.js";

export async function handler(event) {
  try {
    const result = await handleStatus(
      runtimeFromEnv(process.env),
      event.queryStringParameters?.session_id || "",
      event.headers?.authorization || event.headers?.Authorization || ""
    );
    return json(result.status, result.body);
  } catch (error) {
    console.error(`[membership] ${error.message}`);
    if (error?.statusCode === 503) return json(503, { error: "service_unavailable" });
    return json(500, { error: "status_failed" });
  }
}
