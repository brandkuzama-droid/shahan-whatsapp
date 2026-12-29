// دالة wa-admin: القوالب، إرسال الحملات، التجربة، والرد على العملاء
// الأسرار المطلوبة: WA_TOKEN , WA_PHONE_ID , WA_WABA_ID
import { createClient } from "npm:@supabase/supabase-js@2";

const env = (k: string) => Deno.env.get(k) ?? "";
const secretKey = () => env("SUPABASE_SERVICE_ROLE_KEY") || JSON.parse(env("SUPABASE_SECRET_KEYS") || "{}").default;
const db = createClient(env("SUPABASE_URL"), secretKey(), { auth: { persistSession: false } });
const GRAPH = `${env("GRAPH_BASE") || "https://graph.facebook.com"}/${env("WA_API_VERSION") || "v24.0"}`;
const DEFAULT_NAME = "عميلنا العزيز";
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
// مشكلة في الحساب أو القالب: نوقف الحملة ويبقى العميل في الانتظار
const STOP = new Set([0, 3, 10, 100, 190, 200, 368, 80007, 130429, 131005, 131008, 131009, 131031, 131042, 131045,
  131048, 132000, 132001, 132005, 132007, 132012, 132015, 132016, 133010]);

class UserError extends Error {}
const json = (body: unknown, status = 200) =>
  new Response(JSON.stringify(body), { status, headers: { ...CORS, "Content-Type": "application/json" } });

async function rpc(fn: string, p: unknown = {}) {
  const { data, error } = await db.rpc(fn, { p });
  if (error) throw new Error(`${fn}: ${error.message}`);
  return data;
}

type Sent = { status: "accepted" | "failed" | "unknown"; wamid?: string; error?: string; code?: number };

async function graph(path: string, init: RequestInit = {}) {
  const res = await fetch(`${GRAPH}/${path}`, {
    ...init,
    headers: { Authorization: `Bearer ${env("WA_TOKEN")}`, "Content-Type": "application/json" },
    signal: AbortSignal.timeout(15000),
  });
  const body = await res.json().catch(() => ({}));
  return { ok: res.ok, status: res.status, body };
}
const errText = (b: any, status: number) =>
  b?.error ? `${b.error.code}: ${b.error.error_data?.details || b.error.message}` : `HTTP ${status}`;

async function send(payload: Record<string, unknown>): Promise<Sent> {
  try {
    const r = await graph(`${env("WA_PHONE_ID")}/messages`, {
      method: "POST",
      body: JSON.stringify({ messaging_product: "whatsapp", recipient_type: "individual", ...payload }),
    });
    const wamid = r.body?.messages?.[0]?.id;
    if (r.ok && wamid) return { status: "accepted", wamid };
    if (r.ok || r.status >= 500) return { status: "unknown", error: errText(r.body, r.status) };
    return { status: "failed", error: errText(r.body, r.status), code: r.body?.error?.code };
  } catch (e) {
    return { status: "unknown", error: String(e) }; // قد تكون خرجت: لا نعيدها
  }
}

const value = (v: string, name: string) => (v === "@name" ? name || DEFAULT_NAME : v).replace(/\s+/g, " ").trim();

function template(c: any, name: string) {
  const components: unknown[] = [];
  if (c.header_type) {
    components.push({ type: "header", parameters: [{ type: c.header_type, [c.header_type]: { link: c.header_url } }] });
  }
  if (c.params?.length) {
    components.push({
      type: "body",
      parameters: c.params.map((x: any) => ({
        type: "text",
        ...(c.named_params ? { parameter_name: x.key } : {}),
        text: value(x.value, name),
      })),
    });
  }
  return { name: c.template_name, language: { code: c.template_lang }, ...(components.length ? { components } : {}) };
}
const render = (c: any, name: string) =>
  (c.params ?? []).reduce((t: string, x: any) => t.replaceAll(`{{${x.key}}}`, value(x.value, name)), c.body_text) ||
  `قالب: ${c.template_name}`;

async function sendBatch(id: number, n = 10) {
  const claim = await rpc("svc_claim", { id, n });
  const rows = claim.rows ?? [], c = claim.campaign;
  let stop = "", failed = 0;
  for (let i = 0; i < rows.length; i += 10) {
    const part = rows.slice(i, i + 10);
    if (stop) {
      await Promise.all(part.map((r: any) => rpc("svc_finish", { rid: r.rid, status: "queued" })));
      continue;
    }
    await Promise.all(part.map(async (r: any) => {
      const s = await send({ to: r.phone, type: "template", template: template(c, r.name) });
      if (s.status === "failed" && STOP.has(s.code ?? -1)) {
        stop ||= s.error!;
        return rpc("svc_finish", { rid: r.rid, status: "queued" });
      }
      if (s.status !== "accepted") failed++;
      return rpc("svc_finish", { rid: r.rid, status: s.status, wamid: s.wamid, error: s.error, body: render(c, r.name) });
    }));
  }
  if (!stop && failed >= 5) stop = "فشل عدد كبير من الرسائل المتتالية. راجع الأخطاء قبل المتابعة.";
  if (stop) await rpc("svc_pause", { id, reason: stop });
  return { wait_ms: claim.wait_ms ?? 0, state: stop ? "stopped" : claim.state, processed: rows.length, reason: stop || undefined };
}

// Meta تطلب رفع عينة من الصورة عند إنشاء قالب رأسه صورة
async function imageHandle(url: string) {
  if (!/^https:\/\//.test(url)) throw new UserError("رابط الصورة يبدأ بـ https");
  const img = await fetch(url, { signal: AbortSignal.timeout(15000) }).catch(() => null);
  const type = img?.headers.get("content-type")?.split(";")[0] ?? "";
  if (!img?.ok || !["image/jpeg", "image/png"].includes(type)) throw new UserError("تعذر فتح الصورة. استخدم رابطًا مباشرًا لملف JPG أو PNG");
  const bytes = new Uint8Array(await img.arrayBuffer());
  if (bytes.length > 5 * 1024 * 1024) throw new UserError("حجم الصورة أكبر من 5 ميجابايت");
  const app = await graph("app?fields=id");
  if (!app.ok) throw new UserError(errText(app.body, app.status));
  const s = await graph(`${app.body.id}/uploads?file_name=header&file_length=${bytes.length}&file_type=${encodeURIComponent(type)}`, { method: "POST" });
  if (!s.ok) throw new UserError(errText(s.body, s.status));
  const up = await fetch(`${GRAPH}/${s.body.id}`, {
    method: "POST", headers: { Authorization: `OAuth ${env("WA_TOKEN")}`, file_offset: "0" }, body: bytes, signal: AbortSignal.timeout(30000),
  });
  const r = await up.json().catch(() => ({}));
  if (!up.ok || !r.h) throw new UserError(errText(r, up.status));
  return r.h as string;
}

// فاصل ثابت: رسالة، ثم انتظار، حتى تبدأ الدقيقة التالية
async function steady(id: number, end: number) {
  let sent = 0;
  while (Date.now() < end) {
    const r = await sendBatch(id, 1);
    sent += r.processed;
    if (r.state === "gap") {
      if (Date.now() + r.wait_ms >= end) break;
      await new Promise((ok) => setTimeout(ok, r.wait_ms + 30));
    } else if (r.state !== "sending") break;
  }
  return sent;
}

// يستدعيه مؤقت قاعدة البيانات كل دقيقة للحملات الموزعة
async function tick() {
  const due = await rpc("svc_due");
  if (!due.length) return { due: 0 };
  // الرقم نفسه يرسل تأكيدات الحجز: إذا ضعفت جودته نوقف كل الحملات
  const q = await graph(`${env("WA_PHONE_ID")}?fields=quality_rating`);
  if (!q.ok) return { error: errText(q.body, q.status) };
  if (["YELLOW", "RED"].includes(q.body.quality_rating)) {
    for (const c of due) await rpc("svc_pause", { id: c.id, reason: "توقف تلقائي لحماية الرقم: انخفضت جودته لدى Meta." });
    return { paused: due.length };
  }
  const now = Date.now(), end = now + 40000;
  const steadyRuns = Promise.all(due.filter((c: any) => c.gap).map((c: any) => steady(c.id, now + 58000)));
  let sent = 0;
  for (const c of due.filter((x: any) => !x.gap)) {
    for (let left = c.n; left > 0 && Date.now() < end;) {
      const r = await sendBatch(c.id, Math.min(20, left));
      sent += r.processed;
      left -= r.processed;
      if (r.state !== "sending" || !r.processed) break;
    }
  }
  for (const n of await steadyRuns) sent += n;
  return { sent };
}

const actions: Record<string, { admin: boolean; run: (b: any, uid: string) => Promise<unknown> }> = {
  templates: {
    admin: true,
    run: async () => {
      const r = await graph(`${env("WA_WABA_ID")}/message_templates?limit=200&fields=name,language,status,category,components,parameter_format`);
      if (!r.ok) throw new UserError(errText(r.body, r.status));
      return r.body.data;
    },
  },
  template_create: {
    admin: true,
    run: async (b) => {
      if (!/^[a-z0-9_]{1,512}$/.test(b.name ?? "")) throw new UserError("اسم القالب: حروف إنجليزية صغيرة وأرقام و _ فقط");
      if (!b.body?.trim()) throw new UserError("اكتب نص القالب");
      const components: any[] = [{
        type: "BODY", text: b.body.trim(),
        ...(b.body.includes("{{1}}") ? { example: { body_text: [["محمد"]] } } : {}),
      }];
      if (b.image) components.unshift({ type: "HEADER", format: "IMAGE", example: { header_handle: [await imageHandle(b.image)] } });
      const footer = String(b.footer ?? "").trim();
      if (footer.length > 60) throw new UserError("التذييل 60 حرفًا كحد أقصى");
      if (footer) components.push({ type: "FOOTER", text: footer });
      const buttons: any[] = [];
      if (b.url) buttons.push({ type: "URL", text: b.url_text || "التفاصيل", url: b.url });
      // طريقة إيقاف واحدة على الأقل: سطر في التذييل، وإلا فالزر
      if (!/[إا]يقاف/.test(footer)) buttons.push({ type: "QUICK_REPLY", text: "إيقاف الرسائل" });
      if (buttons.length) components.push({ type: "BUTTONS", buttons });
      const r = await graph(`${env("WA_WABA_ID")}/message_templates`, {
        method: "POST", body: JSON.stringify({ name: b.name, language: "ar", category: "MARKETING", components }),
      });
      if (!r.ok) throw new UserError(errText(r.body, r.status));
      return { status: r.body.status };
    },
  },
  phone_info: {
    admin: true,
    run: async () => {
      const r = await graph(`${env("WA_PHONE_ID")}?fields=display_phone_number,verified_name,quality_rating,whatsapp_business_manager_messaging_limit`);
      if (!r.ok) throw new UserError(errText(r.body, r.status));
      return r.body;
    },
  },
  subscribe: {
    admin: true,
    run: async () => {
      const r = await graph(`${env("WA_WABA_ID")}/subscribed_apps`, { method: "POST" });
      if (!r.ok) throw new UserError(errText(r.body, r.status));
      return { ok: true };
    },
  },
  test: {
    admin: true,
    run: async (b) => {
      if (!/^9665\d{8}$/.test(b.phone ?? "")) throw new UserError("رقم التجربة غير صالح");
      const s = await send({ to: b.phone, type: "template", template: template(b.campaign, "تجربة") });
      if (s.status !== "accepted") throw new UserError(s.error ?? "لم تتأكد النتيجة");
      return { ok: true };
    },
  },
  send_batch: { admin: true, run: (b) => sendBatch(Number(b.id)) },
  reply: {
    admin: false,
    run: async (b, uid) => {
      const text = String(b.text ?? "").trim().slice(0, 4000);
      if (!text) throw new UserError("اكتب الرد");
      const t = await rpc("svc_reply_target", { id: b.id });
      if (!t) throw new UserError("المحادثة غير موجودة");
      if (!t.open) throw new UserError("مرت 24 ساعة على آخر رسالة من العميل، والرد الحر مغلق");
      const s = await send({ ...(t.phone ? { to: t.phone } : { recipient: t.bsuid }), type: "text", text: { body: text } });
      if (s.status !== "accepted") throw new UserError(s.error ?? "لم تتأكد النتيجة");
      await rpc("svc_log_reply", { id: b.id, body: text, wamid: s.wamid, uid });
      return { ok: true };
    },
  },
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  try {
    const cron = req.headers.get("x-cron-key");
    if (cron) return await rpc("svc_cron_ok", { key: cron }) ? json({ data: await tick() }) : json({ error: "forbidden" }, 403);
    const jwt = (req.headers.get("Authorization") ?? "").replace(/^Bearer /, "");
    const { data } = jwt ? await db.auth.getUser(jwt) : { data: { user: null } };
    if (!data?.user) return json({ error: "سجّل الدخول أولًا" }, 401);
    const role = await rpc("svc_role", { uid: data.user.id });
    const body = await req.json();
    const action = Object.hasOwn(actions, body.action) ? actions[body.action] : null;
    if (!action) return json({ error: "طلب غير معروف" }, 400);
    if (!role || (action.admin && role !== "admin")) return json({ error: "ليس لديك صلاحية" }, 403);
    return json({ data: await action.run(body, data.user.id) });
  } catch (e) {
    if (e instanceof UserError) return json({ error: e.message }, 400);
    console.error(e);
    return json({ error: "خطأ في الخادم. راجع سجل الدالة wa-admin." }, 500);
  }
});
