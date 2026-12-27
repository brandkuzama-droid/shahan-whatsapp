// دالة wa-webhook: تستقبل ردود العملاء وحالات التسليم من Meta
// الأسرار المطلوبة: WA_VERIFY_TOKEN , WA_APP_SECRET , WA_TOKEN , WA_PHONE_ID
// مهم: أوقف خيار Verify JWT لهذه الدالة، فالحماية هنا بتوقيع Meta
import { createClient } from "npm:@supabase/supabase-js@2";

const env = (k: string) => Deno.env.get(k) ?? "";
const secretKey = () => env("SUPABASE_SERVICE_ROLE_KEY") || JSON.parse(env("SUPABASE_SECRET_KEYS") || "{}").default;
const db = createClient(env("SUPABASE_URL"), secretKey(), { auth: { persistSession: false } });
const GRAPH = `${env("GRAPH_BASE") || "https://graph.facebook.com"}/${env("WA_API_VERSION") || "v24.0"}`;

async function rpc(fn: string, p: unknown) {
  const { data, error } = await db.rpc(fn, { p });
  if (error) throw new Error(`${fn}: ${error.message}`);
  return data;
}

async function validSignature(raw: Uint8Array, header: string) {
  const secret = env("WA_APP_SECRET");
  const hex = header.match(/^sha256=([0-9a-f]{64})$/)?.[1];
  if (!secret || !hex) return false;
  const key = await crypto.subtle.importKey("raw", new TextEncoder().encode(secret), { name: "HMAC", hash: "SHA-256" }, false, ["verify"]);
  const sig = Uint8Array.from(hex.match(/../g)!, (h) => parseInt(h, 16));
  return crypto.subtle.verify("HMAC", key, sig, raw as BufferSource);
}

const LABELS: Record<string, string> = {
  image: "📷 صورة", video: "🎬 فيديو", audio: "🎤 رسالة صوتية", document: "📄 ملف", sticker: "ملصق", location: "📍 موقع", contacts: "👤 جهة اتصال",
};
function textOf(m: any): string {
  if (m.type === "text") return m.text?.body ?? "";
  if (m.type === "button") return m.button?.text ?? "";
  if (m.type === "interactive") return m.interactive?.button_reply?.title ?? m.interactive?.list_reply?.title ?? "رد تفاعلي";
  const caption = m[m.type]?.caption;
  return (LABELS[m.type] ?? "رسالة غير مدعومة") + (caption ? `: ${caption}` : "");
}

async function confirm(m: any, uid: number, text: string) {
  try {
    const res = await fetch(`${GRAPH}/${env("WA_PHONE_ID")}/messages`, {
      method: "POST",
      headers: { Authorization: `Bearer ${env("WA_TOKEN")}`, "Content-Type": "application/json" },
      body: JSON.stringify({
        messaging_product: "whatsapp", ...(m.from ? { to: m.from } : { recipient: m.from_user_id }), type: "text", text: { body: text },
      }),
      signal: AbortSignal.timeout(10000),
    });
    const wamid = (await res.json())?.messages?.[0]?.id;
    if (wamid) await rpc("svc_log_reply", { id: uid, body: text, wamid });
  } catch (e) { console.error("confirm", e); }
}

Deno.serve(async (req) => {
  const url = new URL(req.url);
  if (req.method === "GET") {
    const ok = env("WA_VERIFY_TOKEN") && url.searchParams.get("hub.verify_token") === env("WA_VERIFY_TOKEN");
    return ok ? new Response(url.searchParams.get("hub.challenge") ?? "") : new Response("forbidden", { status: 403 });
  }
  if (req.method !== "POST") return new Response("method", { status: 405 });
  const raw = new Uint8Array(await req.arrayBuffer());
  if (!await validSignature(raw, req.headers.get("x-hub-signature-256") ?? "")) return new Response("bad signature", { status: 401 });

  try {
    const payload = JSON.parse(new TextDecoder().decode(raw));
    for (const entry of payload.entry ?? []) {
      for (const { value: v } of entry.changes ?? []) {
        // رقم آخر: نتجاهله. (رقم شاهان قد يظهر تحت أكثر من حساب واتساب، فالمرجع معرّف الرقم)
        if (v?.metadata?.phone_number_id !== env("WA_PHONE_ID")) continue;
        for (const s of v.statuses ?? []) {
          const e = s.errors?.[0];
          await rpc("svc_status", {
            wamid: s.id, status: s.status, bsuid: s.recipient_user_id ?? v.contacts?.[0]?.user_id,
            error: e ? `${e.code}: ${e.error_data?.details || e.title}` : null,
          });
        }
        for (const m of v.messages ?? []) {
          if (["reaction", "system", "unsupported"].includes(m.type) || (!m.from && !m.from_user_id)) continue;
          const who = v.contacts?.find((c: any) => (m.from && c.wa_id === m.from) || (m.from_user_id && c.user_id === m.from_user_id));
          const r = await rpc("svc_inbound", {
            phone: m.from, bsuid: m.from_user_id ?? who?.user_id, name: who?.profile?.name, wamid: m.id, ts: m.timestamp, body: textOf(m),
          });
          if (r?.action === "optout") await confirm(m, r.contact_id, "تم إيقاف الرسائل الإعلانية من شاهان. للعودة أرسل: اشتراك");
          if (r?.action === "optin") await confirm(m, r.contact_id, "أهلًا بك من جديد، تم تفعيل عروض شاهان. للإيقاف أرسل: إيقاف");
        }
        for (const x of v.user_preferences ?? []) {
          if (x.category === "marketing_messages" && (x.wa_id || x.user_id)) {
            await rpc("svc_preference", { phone: x.wa_id, bsuid: x.user_id, value: x.value });
          }
        }
      }
    }
    return new Response("ok");
  } catch (e) {
    console.error(e);
    return new Response("retry", { status: 500 }); // Meta تعيد المحاولة، والتكرار آمن
  }
});
