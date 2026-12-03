import { publicConfig, runtimeFromEnv } from "../../membership/lib.js";
import { json } from "./http.js";

export async function handler() {
  try {
    return json(200, publicConfig(runtimeFromEnv(process.env)));
  } catch (error) {
    console.error(`[membership] ${error.message}`);
    if (error?.statusCode === 503) return json(503, { error: "service_unavailable" });
    return json(500, { error: "config_failed" });
  }
}
