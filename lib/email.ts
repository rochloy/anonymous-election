import type { Resend } from 'resend';

export type EmailParams = {
  from: string;
  to: string;
  subject: string;
  html: string;
  text: string;
};

export type EmailResult = { ok: true } | { ok: false; error: string };

/**
 * Send an email and report delivery failure. The Resend SDK resolves
 * { data, error } for API-level failures (quota, bad key, unverified domain)
 * and only throws for network/timeout errors — both are surfaced here as
 * { ok:false } so callers never report a false "sent". Mirrors the
 * wipe-database route's .error check (the one route that already did this).
 */
export async function sendEmail(resend: Resend | null, params: EmailParams): Promise<EmailResult> {
  if (!resend) return { ok: false, error: 'Email not configured' };
  try {
    const { error } = await resend.emails.send(params);
    if (error) return { ok: false, error: error.message || 'Email send failed' };
    return { ok: true };
  } catch (e) {
    return { ok: false, error: e instanceof Error ? e.message : 'Email send failed' };
  }
}