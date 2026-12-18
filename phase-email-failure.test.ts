import { beforeEach, describe, expect, it, vi } from 'vitest';

const state = vi.hoisted(() => ({
  phase: 'SETUP',
  resendError: null as unknown,
  deletedHash: '',
  tokenInserted: false,
}));

vi.mock('resend', () => {
  class Resend {
    emails = { send: vi.fn(async () => ({ error: state.resendError })) };
  }
  return { Resend };
});

vi.mock('@/app/api/admin/auth', () => ({
  requireAdminWithCsrf: vi.fn(async () => null),
  getAdminSession: vi.fn(async () => ({ id: 'session-1', ip_address: null, user_agent: null, expires_at: null, scope: 'desktop' as const })),
}));

vi.mock('@/lib/supabase-server', () => {
  const from = vi.fn((table: string) => {
    if (table === 'election_settings') {
      return {
        select: vi.fn(() => ({
          eq: vi.fn(() => ({
            single: vi.fn(async () => ({ data: { current_phase: state.phase }, error: null })),
          })),
        })),
      };
    }
    if (table === 'phase_change_tokens') {
      return {
        // pending-token check: select -> eq(from_phase) -> eq(used) -> gte(expires_at) -> limit(1)
        select: vi.fn(() => ({
          eq: vi.fn(() => ({
            eq: vi.fn(() => ({
              gte: vi.fn(() => ({
                limit: vi.fn(async () => ({ data: [], error: null })),
              })),
            })),
          })),
        })),
        // stale-invalidation delete chains two eqs; the failure-cleanup delete chains one (token_hash).
        // The first eq returns a chainable object; the route awaits whatever the final link returns.
        delete: vi.fn(() => ({
          eq: vi.fn((f: string, v: string) => {
            if (f === 'token_hash') state.deletedHash = v;
            return { eq: vi.fn(async () => ({ error: null })) };
          }),
        })),
        insert: vi.fn(async () => {
          state.tokenInserted = true;
          return { error: null };
        }),
      };
    }
    throw new Error(`unexpected table: ${table}`);
  });
  return {
    supabaseServer: {
      from,
      rpc: vi.fn(async () => ({ data: null, error: null })),
    },
  };
});

describe('phase request email failure (F1)', () => {
  beforeEach(() => {
    state.phase = 'SETUP';
    state.resendError = null;
    state.deletedHash = '';
    state.tokenInserted = false;
    process.env.ADMIN_EMAIL = 'admin@example.com';
    process.env.RESEND_API_KEY = 're_test';
  });

  it('returns 502 and deletes the token when Resend reports an error', async () => {
    state.resendError = { message: 'quota exceeded' };
    const { POST } = await import('@/app/api/admin/phase/route');
    const res = await POST(
      new Request('http://test/api/admin/phase', {
        method: 'POST',
        body: JSON.stringify({ action: 'request', phase: 'NOMINATION' }),
      })
    );
    expect(res.status).toBe(502);
    expect(state.tokenInserted).toBe(true);
    expect(state.deletedHash).toBeTruthy();
  });

  it('returns 200 when the send succeeds', async () => {
    const { POST } = await import('@/app/api/admin/phase/route');
    const res = await POST(
      new Request('http://test/api/admin/phase', {
        method: 'POST',
        body: JSON.stringify({ action: 'request', phase: 'NOMINATION' }),
      })
    );
    expect(res.status).toBe(200);
    expect(state.deletedHash).toBe('');
  });
});