// Emails Shop users when a vehicle enters CDJR Shop or CDJR Shop Approved,
// and Approvers plus Admins when a vehicle enters Pending Approval.
// Invoked by a database trigger over pg_net (private.notify_recon_stage).
// Auth is the same shared secret header as notify-pending-staff (x-notify-secret),
// not a user JWT. Recipients are chosen by the database and go in Bcc.

import { SMTPClient } from "https://deno.land/x/denomailer@1.6.0/mod.ts";

const GMAIL_USER = Deno.env.get("GMAIL_USER") ?? "baysidekg@gmail.com";
const GMAIL_APP_PASSWORD = (Deno.env.get("GMAIL_APP_PASSWORD") ?? "").replaceAll(" ", "");
const HOOK_SECRET = Deno.env.get("NOTIFY_PENDING_STAFF_SECRET") ?? "";
const FROM_NAME = "Bayside Recon";
// Recon now lives on its own site. Links the database builds still point at the
// payment tool, so they are rewritten to the Recon site before the email goes out.
const SITE_URL = "https://adimego.github.io/bayside-recon";
const OLD_SITE_URL = "https://adimego.github.io/bayside-payment-tool";
const QUEUE_URL = `${SITE_URL}/#/recon/approvals`;
const EMAIL_RE = /^[^\s@<>",;]+@[^\s@<>",;]+\.[^\s@<>",;]+$/;
// Recon alerts are email only. Carrier email-to-text gateways are never recipients.
const SMS_GATEWAY_DOMAIN_RE = /(^|\.)(vtext\.com|vzwpix\.com|tmomail\.net|txt\.att\.net|mms\.att\.net|messaging\.sprintpcs\.com|pm\.sprint\.com|sms\.myboostmobile\.com|email\.uscc\.net|mms\.uscc\.net|sms\.uscc\.net|mms\.cricketwireless\.net|sms\.cricketwireless\.net|msg\.fi\.google\.com|mymetropcs\.com|tmomail\.net|sms\.rogers\.com|pcs\.rogers\.com|txt\.bell\.ca|vmobl\.com|sms\.virginmobile\.com|mymetropcs\.com)$/;

function isGatewayAddress(addr: string): boolean {
  const domain = addr.slice(addr.lastIndexOf("@") + 1);
  return SMS_GATEWAY_DOMAIN_RE.test(domain);
}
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

function vehicleTitle(body: {
  title?: string;
  year?: unknown;
  make?: string;
  model?: string;
  stock?: string;
}): string {
  const fromParts = [body.year, body.make, body.model]
    .map((part) => (part == null || part === "" ? "" : String(part).trim()))
    .filter(Boolean)
    .join(" ");
  const title = (body.title || "").trim() || fromParts;
  const stock = (body.stock || "").trim();
  return title || (stock ? `Stock ${stock}` : "a vehicle");
}

function vehicleUrl(body: { vehicle_url?: string; stock?: string }): string {
  const given = (body.vehicle_url || "").trim();
  if (given.startsWith(`${SITE_URL}/`)) return given;
  if (given.startsWith(`${OLD_SITE_URL}/#/recon`)) return SITE_URL + given.slice(OLD_SITE_URL.length);
  const stock = (body.stock || "").trim();
  if (!stock) return `${SITE_URL}/#/recon`;
  return `${SITE_URL}/#/recon/vehicle/${encodeURIComponent(stock)}`;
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
    year?: unknown;
    make?: string;
    model?: string;
    stage?: string;
    moved_by?: string;
    moved_at?: string;
    requested_by?: string;
    requested_at?: string;
    vehicle_url?: string;
    line_count?: number;
    total?: number;
    emails?: unknown;
    resent?: boolean;
    new_lines?: unknown;
    current_stage?: string;
  };
  try {
    body = await req.json();
  } catch {
    return json(400, { error: "invalid json" });
  }

  const recipients = Array.isArray(body.emails)
    ? [...new Set(body.emails.map((e) => String(e).trim().toLowerCase()).filter((e) => EMAIL_RE.test(e) && !isGatewayAddress(e)))]
    : [];
  // Any text recipient list in the request is ignored.
  if (recipients.length === 0) return json(400, { error: "no valid recipients" });

  const stock = (body.stock || "").trim() || "unknown";
  const title = vehicleTitle(body);
  const stage = (body.stage || "Pending Approval").trim() || "Pending Approval";
  const by = (body.moved_by || body.requested_by || "").trim() || "Someone on the recon team";
  const when = formatEastern(body.moved_at || body.requested_at);
  const link = vehicleUrl(body);
  const isApproval = stage === "Pending Approval";
  const lines = Math.max(0, Number(body.line_count) || 0);
  const lineWord = lines === 1 ? "line" : "lines";
  let subject = isApproval
    ? `Approval needed: ${title} (stock ${stock})`
    : `${title} entered ${stage} (stock ${stock})`;

  const details = [
    `Vehicle: ${title}`,
    `Stock: ${stock}`,
    `Stage: ${stage}`,
    `Moved by: ${by}`,
    `When: ${when}`,
  ];
  if (isApproval) details.splice(3, 0, `Work requested: ${lines} ${lineWord}, ${money(body.total)} total`);

  let text = [
    isApproval
      ? `${by} asked for approval on ${title}.`
      : `${by} moved ${title} to ${stage}.`,
    "",
    ...details,
    "",
    isApproval ? "Open the vehicle or the approval queue:" : "Open the vehicle page:",
    link,
    ...(isApproval ? [QUEUE_URL] : []),
  ].join("\
");

  let html = `<!DOCTYPE html>
<html>
  <body style="font-family: Arial, Helvetica, sans-serif; color: #1a1a1a; line-height: 1.5;">
    <p>${escapeHtml(isApproval
      ? `${by} asked for approval on ${title}.`
      : `${by} moved ${title} to ${stage}.`)}</p>
    <p>
      <strong>Vehicle:</strong> ${escapeHtml(title)}<br>
      <strong>Stock:</strong> ${escapeHtml(stock)}<br>
      <strong>Stage:</strong> ${escapeHtml(stage)}<br>
      ${isApproval ? `<strong>Work requested:</strong> ${lines} ${lineWord}, ${escapeHtml(money(body.total))} total<br>` : ""}
      <strong>Moved by:</strong> ${escapeHtml(by)}<br>
      <strong>When:</strong> ${escapeHtml(when)}
    </p>
    <p><a href="${escapeHtml(link)}">Open the vehicle page</a></p>
    ${isApproval ? `<p><a href="${QUEUE_URL}">Open the approval queue to approve or decline each line</a></p>` : ""}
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

  let emailSent = 0;
  let emailFailed = false;

  // A re-sent approval request (lines added later by Shop). Emails list the new lines
  // with amounts.
  const resent = body.resent === true;
  if (resent) {
    const newLines = (Array.isArray(body.new_lines) ? body.new_lines : []).map((l) => {
      const row = (l ?? {}) as { description?: unknown; amount?: unknown };
      return { description: String(row.description ?? "").trim(), amount: money(row.amount) };
    });
    const n = newLines.length;
    const word = n === 1 ? "line" : "lines";
    const currentStage = (body.current_stage || "").trim();
    const heading = `${by} sent a new approval request for ${title}: ${n} new ${word} added later.`;
    subject = `New approval request: ${title} (stock ${stock})`;
    text = [
      heading,
      "",
      `Vehicle: ${title}`,
      `Stock: ${stock}`,
      ...(currentStage ? [`Current stage: ${currentStage} (unchanged)`] : []),
      "",
      "New lines:",
      ...newLines.map((l) => `- ${l.description} (${l.amount})`),
      "",
      `Requested by: ${by}`,
      `When: ${when}`,
      "",
      "Open the vehicle or the approval queue:",
      link,
      QUEUE_URL,
    ].join("\n");
    html = `<!DOCTYPE html>
<html>
  <body style="font-family: Arial, Helvetica, sans-serif; color: #1a1a1a; line-height: 1.5;">
    <p>${escapeHtml(heading)}</p>
    <p>
      <strong>Vehicle:</strong> ${escapeHtml(title)}<br>
      <strong>Stock:</strong> ${escapeHtml(stock)}<br>
      ${currentStage ? `<strong>Current stage:</strong> ${escapeHtml(currentStage)} (unchanged)<br>` : ""}
      <strong>Requested by:</strong> ${escapeHtml(by)}<br>
      <strong>When:</strong> ${escapeHtml(when)}
    </p>
    <p><strong>New lines:</strong></p>
    <ul>
      ${newLines.map((l) => `<li>${escapeHtml(l.description)} (${escapeHtml(l.amount)})</li>`).join("")}
    </ul>
    <p><a href="${escapeHtml(link)}">Open the vehicle page</a></p>
    <p><a href="${QUEUE_URL}">Open the approval queue to approve or decline each line</a></p>
  </body>
</html>`;
  }

  try {
    if (recipients.length > 0) {
      try {
        await client.send({
          from: `${FROM_NAME} <${GMAIL_USER}>`,
          to: GMAIL_USER,
          bcc: recipients,
          subject,
          content: text,
          html,
        });
        emailSent = recipients.length;
      } catch (error) {
        emailFailed = true;
        console.error("smtp email failed", error instanceof Error ? error.message : "unknown error");
      }
    }

  } finally {
    try {
      await client.close();
    } catch {
      // ignore close errors
    }
  }

  console.log(`recon-stage alert (${stage}): email ${emailSent}`);
  if (emailFailed) {
    return json(502, { error: "email send failed" });
  }
  return json(200, { ok: true, sent: emailSent, stage });
});
