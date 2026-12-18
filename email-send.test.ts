import { describe, expect, it, vi } from 'vitest';
import type { Resend } from 'resend';
import { sendEmail } from '@/lib/email';

describe('sendEmail', () => {
  it('returns ok:true when resend resolves with no error', async () => {
    const resend = { emails: { send: vi.fn(async () => ({ data: { id: 'x' }, error: null })) } } as unknown as Resend;
    const r = await sendEmail(resend, { from: 'a@b.c', to: 'd@e.f', subject: 's', html: '<p>h</p>', text: 't' });
    expect(r).toEqual({ ok: true });
  });

  it('returns ok:false when resend resolves with an error object (the F1 bug)', async () => {
    const resend = { emails: { send: vi.fn(async () => ({ data: null, error: { message: 'quota exceeded' } })) } } as unknown as Resend;
    const r = await sendEmail(resend, { from: 'a@b.c', to: 'd@e.f', subject: 's', html: '<p>h</p>', text: 't' });
    expect(r.ok).toBe(false);
    if (!r.ok) expect(r.error).toContain('quota exceeded');
  });

  it('returns ok:false when resend throws (network/timeout)', async () => {
    const resend = { emails: { send: vi.fn(async () => { throw new Error('socket hang up'); }) } } as unknown as Resend;
    const r = await sendEmail(resend, { from: 'a@b.c', to: 'd@e.f', subject: 's', html: '<p>h</p>', text: 't' });
    expect(r.ok).toBe(false);
    if (!r.ok) expect(r.error).toContain('socket hang up');
  });

  it('returns ok:false when resend is null (not configured)', async () => {
    const r = await sendEmail(null, { from: 'a@b.c', to: 'd@e.f', subject: 's', html: '<p>h</p>', text: 't' });
    expect(r.ok).toBe(false);
  });
});