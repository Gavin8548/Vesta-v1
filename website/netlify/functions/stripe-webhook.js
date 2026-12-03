import { handleWebhook, runtimeFromEnv } from "../../membership/lib.js";
import { json } from "./http.js";

export async function handler(event) {
  try {
    const raw = event.isBase64Encoded
      ? Buffer.from(event.body || "", "base64").toString("utf8")
      : (event.body || "");
    const signature = event.headers?.["stripe-signature"] || event.headers?.["Stripe-Signature"] || "";
    const result = await handleWebhook(runtimeFromEnv(process.env), raw, signature);
    return json(result.status, result.body);
  } catch (error) {
    console.error(`[membership] ${error.message}`);
    if (error?.statusCode === 503) return json(503, { error: "service_unavailable" });
    return json(500, { error: "webhook_failed" });
  }
}
