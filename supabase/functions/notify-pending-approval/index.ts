// Emails every Approver and Admin when a vehicle goes to Pending Approval.
// Invoked by a database trigger over pg_net (private.notify_pending_approval).
// Auth is the same shared secret header as notify-pending-staff (x-notify-secret),
// not a user JWT. Recipients are chosen by the database and go in Bcc.

import { SMTPClient } from "https://deno.land/x/denomailer@1.6.0/mod.ts";

const GMAIL_USER = Deno.env.get("GMAIL_USER") ?? "baysidekg@gmail.com";
const GMAIL_APP_PASSWORD = (Deno.env.get("GMAIL_APP_PASSWORD") ?? "").replaceAll(" ", "");
const HOOK_SECRET = Deno.env.get("NOTIFY_PENDING_STAFF_SECRET") ?? "";
const FROM_NAME = "Bayside Pricing Tool";
const QUEUE_URL = "https://adimego.github.io/bayside-payment-tool/#/recon/approvals";
const EMAIL_RE = /^[^\s@<>",;]+@[^\s@<>",;]+\.[^\s@<>",;]+$/;

function timingSafeEqual(a: string, b: string): boolean {
  const enc = new TextEncoder();
  const aa = enc.encode(a);
  const bb = enc.encode(b);
  const len = Math.max(aa.length, bb.length);
  let out = aa.length ^ bb.length;
  for (let i = 0; i < len; i++) out |= (aa[i] ?? 0) ^ (bb[i] ?? 0);
  return out === 0;
}

function escapeHtml(value: string): string {
  return value
    .replaceAll("&", "&amp;")
    .replaceAll("<", "&lt;")
    .replaceAll(">", "&gt;")
    .replaceAll('"', "&quot;");
}

function formatEastern(iso: string | null | undefined): string {
  const date = iso ? new Date(iso) : new Date();
  if (Number.isNaN(date.getTime())) return iso || "unknown";
  return new Intl.DateTimeFormat("en-US", {
    timeZone: "America/New_York",
    weekday: "long",
    year: "numeric",
    month: "long",
    day: "numeric",
    hour: "numeric",
    minute: "2-digit",
    timeZoneName: "short",
  }).format(date);
}

function money(n: unknown): string {
  const value = Number(n);
  if (!Number.isFinite(value)) return "$0.00";
  return new Intl.NumberFormat("en-US", { style: "currency", currency: "USD" }).format(value);
}

function json(status: number, body: Record<string, unknown>): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response(null, { status: 204 });
  if (req.method !== "POST") return json(405, { error: "method not allowed" });

  const provided =
    req.headers.get("x-notify-secret") ??
    req.headers.get("authorization")?.replace(/^Bearer\s+/i, "") ??
    "";
  if (!HOOK_SECRET || !timingSafeEqual(provided, HOOK_SECRET)) {
    return json(401, { error: "unauthorized" });
  }
  if (!GMAIL_APP_PASSWORD) {
    console.error("GMAIL_APP_PASSWORD is not configured");
    return json(500, { error: "email not configured" });
  }

  let body: {
    stock?: string;
    title?: string;
    requested_by?: string;
    requested_at?: string;
    line_count?: number;
    total?: number;
    emails?: unknown;
  };
  try {
    body = await req.json();
  } catch {
    return json(400, { error: "invalid json" });
  }

  const recipients = Array.isArray(body.emails)
    ? [...new Set(body.emails.map((e) => String(e).trim().toLowerCase()).filter((e) => EMAIL_RE.test(e)))]
    : [];
  if (recipients.length === 0) return json(400, { error: "no valid recipients" });

  const stock = (body.stock || "").trim() || "unknown";
  const title = (body.title || "").trim() || `Stock ${stock}`;
  const by = (body.requested_by || "").trim() || "Someone in the shop";
  const when = formatEastern(body.requested_at);
  const lines = Math.max(0, Number(body.line_count) || 0);
  const lineWord = lines === 1 ? "line" : "lines";
  const subject = `Approval needed: ${title} (stock ${stock})`;

  const text = [
    `${by} asked for approval on ${title}.`,
    "",
    `Vehicle: ${title}`,
    `Stock: ${stock}`,
    `Work requested: ${lines} ${lineWord}, ${money(body.total)} total`,
    `Requested: ${when}`,
    "",
    "Approve or decline each line here:",
    QUEUE_URL,
  ].join("\n");

  const html = `<!DOCTYPE html>
<html>
  <body style="font-family: Arial, Helvetica, sans-serif; color: #1a1a1a; line-height: 1.5;">
    <p>${escapeHtml(by)} asked for approval on <strong>${escapeHtml(title)}</strong>.</p>
    <p>
      <strong>Stock:</strong> ${escapeHtml(stock)}<br>
      <strong>Work requested:</strong> ${lines} ${lineWord}, ${escapeHtml(money(body.total))} total<br>
      <strong>Requested:</strong> ${escapeHtml(when)}
    </p>
    <p><a href="${QUEUE_URL}">Open the approval queue to approve or decline each line</a></p>
  </body>
</html>`;

  const client = new SMTPClient({
    connection: {
      hostname: "smtp.gmail.com",
      port: 465,
      tls: true,
      auth: { username: GMAIL_USER, password: GMAIL_APP_PASSWORD },
    },
  });

  try {
    await client.send({
      from: `${FROM_NAME} <${GMAIL_USER}>`,
      to: GMAIL_USER,
      bcc: recipients,
      subject,
      content: text,
      html,
    });
  } catch (error) {
    console.error("smtp send failed", error instanceof Error ? error.message : "unknown error");
    return json(502, { error: "email send failed" });
  } finally {
    try {
      await client.close();
    } catch {
      // ignore close errors
    }
  }

  console.log(`pending-approval alert sent to ${recipients.length} recipient(s)`);
  return json(200, { ok: true, sent: recipients.length });
});
