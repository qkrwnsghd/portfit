// 포트핏 플러스 정기결제 서버 (Supabase Edge Function: billing) — 토스페이먼츠 자동결제(빌링)
//
// ⚠️ 지금은 꺼져 있어요. 아래 비밀값(Edge Function Secrets)을 넣고 BILLING_ENABLED=true로 바꿔야 동작해요.
//    켜는 순서는 docs/결제_켜는_방법.md 를 보세요.
//    - TOSS_SECRET_KEY : 토스페이먼츠 시크릿 키 (테스트는 test_sk_…, 실제는 live_sk_…) — 절대 앱·채팅에 넣지 말 것
//    - CRON_SECRET     : 매일 자동결제를 돌리는 GitHub Actions와 이 함수만 아는 임의의 긴 문자열
//    - BILLING_ENABLED : "true"일 때만 결제를 진행 (급할 때 "false"로 바꾸면 바로 멈춤)
//    - PLUS_PRICE      : (선택) 월 요금, 기본 3000
//
// 하는 일 (요청 본문 action):
//    status : 로그인한 본인의 구독 상태
//    issue  : 카드 등록 창에서 돌아온 authKey로 빌링키를 발급 → 첫 달 결제 → 구독 시작
//    cancel : 다음 결제부터 멈춤 (이미 낸 기간이 끝날 때까지는 계속 사용)
//    renew  : (GitHub Actions 전용, x-cron-secret 필요) 결제일이 된 구독을 매월 자동 결제
//
// 카드번호는 토스페이먼츠 창에서만 입력되고 포트핏 서버에는 오지 않아요. 저장하는 건 빌링키와 가려진 카드번호뿐이에요.
import { createClient } from "jsr:@supabase/supabase-js@2";

const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type, x-cron-secret",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};
const json = (b: unknown, status = 200) =>
  new Response(JSON.stringify(b), { status, headers: { ...CORS, "Content-Type": "application/json" } });

const ON = Deno.env.get("BILLING_ENABLED") === "true";
const SECRET = Deno.env.get("TOSS_SECRET_KEY") ?? "";
const CRON = Deno.env.get("CRON_SECRET") ?? "";
const PRICE = Math.max(100, Number(Deno.env.get("PLUS_PRICE") ?? "3000") || 3000);
const ORDER_NAME = "포트핏 플러스 1개월";
const MAX_FAILS = 4;                                   // 매월 결제가 4일 연속 실패하면 구독 종료

type Sub = {
  user_id: string; customer_key: string; billing_key: string | null; status: string;
  amount: number; current_period_end: string | null; fail_count: number;
};

const admin = () => createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!);
const nowIso = () => new Date().toISOString();
const customerKeyOf = (uid: string) => `pf_${uid}`;          // 토스 규칙: 2~50자, 영문·숫자·-_=.@
const orderIdOf = (uid: string, kind: string) => `pf-${kind}-${uid.slice(0, 8)}-${Date.now()}`;   // 6~64자
function addMonth(d: Date) {
  const x = new Date(d), day = x.getUTCDate();
  x.setUTCMonth(x.getUTCMonth() + 1);
  if (x.getUTCDate() < day) x.setUTCDate(0);                 // 1/31 → 2/28 처럼 달 끝 맞춤
  return x;
}
async function toss(path: string, body: unknown) {
  const r = await fetch("https://api.tosspayments.com" + path, {
    method: "POST",
    headers: { Authorization: "Basic " + btoa(SECRET + ":"), "Content-Type": "application/json" },
    body: JSON.stringify(body),
  });
  const j = await r.json().catch(() => ({}));
  return { ok: r.ok, j: j as Record<string, any> };
}
const publicSub = (s: Partial<Sub> & Record<string, any> | null) => s ? {
  status: s.status, amount: s.amount, current_period_end: s.current_period_end,
  card_company: s.card_company ?? null, card_number: s.card_number ?? null,
} : null;

// 한 번 결제하고 결과를 기록
async function charge(db: ReturnType<typeof admin>, sub: Sub, kind: "first" | "renew", email?: string) {
  const oid = orderIdOf(sub.user_id, kind);
  const now = new Date();
  // 매월 결제는 원래 결제일부터 한 달(며칠 늦게 결제돼도 결제일이 밀리지 않게), 첫 결제·오래 끊긴 경우는 오늘부터
  const prevEnd = sub.current_period_end ? new Date(sub.current_period_end) : null;
  const base = kind === "renew" && prevEnd && prevEnd.getTime() > now.getTime() - 7 * 864e5 ? prevEnd : now;
  const end = addMonth(base);
  const { ok, j } = await toss(`/v1/billing/${encodeURIComponent(sub.billing_key!)}`, {
    customerKey: sub.customer_key, amount: sub.amount, orderId: oid, orderName: ORDER_NAME,
    ...(email ? { customerEmail: email } : {}),
  });
  const done = ok && j.status === "DONE";
  await db.from("payments").insert({
    order_id: oid, user_id: sub.user_id, amount: sub.amount, status: done ? "DONE" : "FAILED",
    payment_key: j.paymentKey ?? null, kind, period_end: done ? end.toISOString() : null,
    receipt_url: j.receipt?.url ?? null, error: done ? null : `${j.code ?? ""} ${j.message ?? ""}`.trim().slice(0, 300),
  });
  if (done) {
    await db.from("subscriptions").update({ status: "active", current_period_end: end.toISOString(), fail_count: 0, updated_at: nowIso() }).eq("user_id", sub.user_id);
    return { ok: true, current_period_end: end.toISOString() };
  }
  if (kind === "renew") {
    const fails = (sub.fail_count ?? 0) + 1;
    await db.from("subscriptions").update({ status: fails >= MAX_FAILS ? "ended" : "past_due", fail_count: fails, updated_at: nowIso() }).eq("user_id", sub.user_id);
  }
  return { ok: false, code: j.code ?? "FAILED", message: j.message ?? "결제에 실패했어요." };
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });
  if (req.method !== "POST") return json({ error: "method" }, 405);
  const body = await req.json().catch(() => ({})) as Record<string, any>;
  const action = String(body.action ?? "");
  const db = admin();

  // ----- 매일 자동결제 (GitHub Actions가 부름) -----
  if (action === "renew") {
    if (!CRON || req.headers.get("x-cron-secret") !== CRON) return json({ error: "denied" }, 401);
    if (!ON || !SECRET) return json({ ok: true, skipped: "billing off" });
    // 해지한 구독 중 기간이 끝난 것은 종료로
    await db.from("subscriptions").update({ status: "ended", updated_at: nowIso() }).eq("status", "canceled").lt("current_period_end", nowIso());
    const soon = new Date(Date.now() + 60 * 60 * 1000).toISOString();          // 1시간 안에 끝나는 것까지
    const { data: due, error } = await db.from("subscriptions")
      .select("user_id, customer_key, billing_key, status, amount, current_period_end, fail_count")
      .in("status", ["active", "past_due"]).not("billing_key", "is", null).lte("current_period_end", soon).limit(500);
    if (error) return json({ error: "db", detail: error.message }, 500);
    let paid = 0, failed = 0;
    for (const s of (due ?? []) as Sub[]) {
      const { data: u } = await db.auth.admin.getUserById(s.user_id);
      const r = await charge(db, s, "renew", u?.user?.email ?? undefined);
      r.ok ? paid++ : failed++;
    }
    return json({ ok: true, due: (due ?? []).length, paid, failed });
  }

  // ----- 여기부터는 로그인한 본인만 -----
  const token = (req.headers.get("Authorization") ?? "").replace(/^Bearer\s+/i, "");
  const { data: auth } = await db.auth.getUser(token);
  const user = auth?.user;
  if (!user) return json({ error: "login" }, 401);
  const { data: cur } = await db.from("subscriptions").select("*").eq("user_id", user.id).maybeSingle();

  if (action === "status") return json({ on: ON, price: PRICE, subscription: publicSub(cur) });

  if (!ON || !SECRET) return json({ error: "off", message: "아직 결제를 받지 않고 있어요." }, 503);

  if (action === "issue") {
    const authKey = String(body.authKey ?? ""), customerKey = String(body.customerKey ?? "");
    if (!authKey || customerKey !== customerKeyOf(user.id)) return json({ error: "bad_request" }, 400);
    const { ok, j } = await toss("/v1/billing/authorizations/issue", { authKey, customerKey });
    if (!ok || !j.billingKey) return json({ error: "issue", code: j.code, message: j.message ?? "카드 등록에 실패했어요." }, 400);
    const row = {
      user_id: user.id, customer_key: customerKey, billing_key: j.billingKey,
      amount: cur?.amount ?? PRICE, card_company: j.cardCompany ?? j.card?.issuerCode ?? null,
      card_number: j.cardNumber ?? j.card?.number ?? null, updated_at: nowIso(),
      status: cur?.status ?? "none", current_period_end: cur?.current_period_end ?? null, fail_count: 0,
    };
    const { error: upErr } = await db.from("subscriptions").upsert(row, { onConflict: "user_id" });
    if (upErr) return json({ error: "db", detail: upErr.message }, 500);
    // 이미 낸 기간이 남아 있으면(카드만 바꾼 경우) 지금 결제하지 않고 다음 결제일에 새 카드로 결제
    const paidUntil = cur?.current_period_end ? new Date(cur.current_period_end).getTime() : 0;
    if (paidUntil > Date.now() && cur?.status !== "ended") {
      await db.from("subscriptions").update({ status: "active", updated_at: nowIso() }).eq("user_id", user.id);
      return json({ ok: true, charged: false, current_period_end: cur!.current_period_end });
    }
    const r = await charge(db, row as Sub, "first", user.email ?? undefined);
    if (!r.ok) return json({ error: "charge", code: r.code, message: r.message }, 402);
    return json({ ok: true, charged: true, current_period_end: r.current_period_end });
  }

  if (action === "cancel") {
    if (!cur || !["active", "past_due"].includes(cur.status)) return json({ error: "no_subscription" }, 400);
    // 빌링키를 지워서 더 이상 결제되지 않게 하고, 이미 낸 기간이 끝날 때까지는 계속 쓰게 함
    await db.from("subscriptions").update({ status: "canceled", billing_key: null, updated_at: nowIso() }).eq("user_id", user.id);
    return json({ ok: true, current_period_end: cur.current_period_end });
  }

  return json({ error: "action" }, 400);
});
