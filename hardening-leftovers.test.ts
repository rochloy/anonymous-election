import { beforeEach, describe, expect, it, vi } from 'vitest';
import { NextRequest } from 'next/server';

type ErrorLike = { code?: string; message?: string };

const state = vi.hoisted(() => ({
  authFail: null as Response | null,
  settingsReadError: null as ErrorLike | null,
  settingsReadErrorAt: null as number | null,
  settingsCalls: 0,
  createMemberError: null as ErrorLike | null,
  updateErrors: [] as ErrorLike[],
  updateCalls: [] as Array<Record<string, unknown>>,
  upserts: [] as Array<Record<string, unknown>>,
  upsertError: null as ErrorLike | null,
  memberCount: 0,
  phase: 'SETUP',
  settings: {
    age_requirement_enabled: true,
    minimum_voting_age: 18,
    undetermined_eligibility_defaults_ineligible: true,
    voting_start: '2026-12-19T00:00:00Z',
  },
  tokenRecord: {
    id: 'token-1',
    type: 'voting',
    is_used: false,
    expires_at: '2099-01-01T00:00:00Z',
    voided_at: null,
  } as Record<string, unknown> | null,
  tokenLookupCalls: 0,
  rpcCalls: [] as Array<{ fn: string; params: Record<string, unknown> }>,
  rateLimitResult: { data: { allowed: true }, error: null } as { data: unknown; error: unknown },
  audit: vi.fn(async () => ({ error: null })),
  logError: vi.fn(),
  from: vi.fn(),
  rpc: vi.fn(),
}));

vi.mock('@/app/api/admin/auth', () => ({
  requireAdmin: vi.fn(async () => state.authFail),
  requireAdminWithCsrf: vi.fn(async () => state.authFail),
  getAdminSession: vi.fn(async () => ({ id: 'session-1', ip_address: '127.0.0.1', scope: 'desktop' as const })),
}));
vi.mock('@/lib/audit-log', () => ({ insertAuditLog: state.audit }));
vi.mock('@/lib/safe-log', () => ({ logError: state.logError }));
vi.mock('resend', () => ({ Resend: class {} }));

vi.mock('@/lib/supabase-server', () => {
  state.from.mockImplementation((table: string) => {
    if (table === 'election_settings') {
      const chain: Record<string, unknown> = {};
      chain.select = vi.fn(() => chain);
      chain.eq = vi.fn(() => chain);
      const result = () => {
        state.settingsCalls++;
        const shouldFail =
          state.settingsReadError !== null &&
          (state.settingsReadErrorAt === null || state.settingsReadErrorAt === state.settingsCalls);
        return shouldFail
          ? { data: null, error: state.settingsReadError }
          : { data: { ...state.settings, current_phase: state.phase, digital_write_mode: 'TWO_PHASE' }, error: null };
      };
      chain.single = vi.fn(async () => result());
      chain.maybeSingle = vi.fn(async () => result());
      return chain;
    }
    if (table === 'members') {
      return {
        select: vi.fn(() => ({ count: state.memberCount, error: null })),
        update: vi.fn((patch: Record<string, unknown>) => {
          state.updateCalls.push(patch);
          const err = state.updateErrors.length > 0 ? state.updateErrors.shift()! : null;
          return { eq: vi.fn(() => ({ error: err })) };
        }),
        upsert: vi.fn(async (row: Record<string, unknown>) => {
          state.upserts.push(row);
          return { error: state.upsertError };
        }),
      };
    }
    if (table === 'tokens') {
      return {
        select: vi.fn(() => {
          state.tokenLookupCalls++;
          return {
            eq: vi.fn(() => ({
              single: vi.fn(async () => ({
                data: state.tokenRecord,
                error: state.tokenRecord ? null : { code: 'PGRST116' },
              })),
            })),
          };
        }),
      };
    }
    throw new Error(`unexpected table: ${table}`);
  });
  state.rpc.mockImplementation(async (fn: string, params: Record<string, unknown> = {}) => {
    state.rpcCalls.push({ fn, params });
    if (fn === 'create_member') {
      return state.createMemberError
        ? { data: null, error: state.createMemberError }
        : { data: { id: 'member-1', full_name: params.p_full_name }, error: null };
    }
    if (fn === 'cast_anonymous_digital_vote') {
      return { data: [{ o_success: true, o_message: 'ok', o_receipt_code: 'R1', o_ballot_id: 'B1' }], error: null };
    }
    if (fn === 'check_rate_limit') return state.rateLimitResult;
    throw new Error(`unexpected rpc: ${fn}`);
  });
  return { supabaseServer: { from: state.from, rpc: state.rpc } };
});

const jsonReq = (url: string, body: unknown) =>
  new Request(url, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  });

const rawReq = (url: string, raw: string) =>
  new Request(url, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: raw });

const rpcFor = (fn: string) => state.rpcCalls.filter(c => c.fn === fn);

beforeEach(() => {
  vi.resetModules();
  vi.clearAllMocks();
  state.authFail = null;
  state.settingsReadError = null;
  state.settingsReadErrorAt = null;
  state.settingsCalls = 0;
  state.createMemberError = null;
  state.updateErrors = [];
  state.updateCalls = [];
  state.upserts = [];
  state.upsertError = null;
  state.memberCount = 0;
  state.phase = 'SETUP';
  state.settings = {
    age_requirement_enabled: true,
    minimum_voting_age: 18,
    undetermined_eligibility_defaults_ineligible: true,
    voting_start: '2026-12-19T00:00:00Z',
  };
  state.tokenRecord = {
    id: 'token-1',
    type: 'voting',
    is_used: false,
    expires_at: '2099-01-01T00:00:00Z',
    voided_at: null,
  };
  state.tokenLookupCalls = 0;
  state.rpcCalls = [];
  state.rateLimitResult = { data: { allowed: true }, error: null };
});

describe('F8a members-manage eligibility fails closed', () => {
  it('settings read failure returns 500 before creating the member', async () => {
    state.settingsReadError = { message: 'settings unavailable' };
    const { POST } = await import('@/app/api/admin/members-manage/route');
    const res = await POST(
      jsonReq('http://test/api/admin/members-manage', { full_name: 'Member One', dob: '1990-01-01' })
    );
    expect(res.status).toBe(500);
    expect(await res.json()).toEqual({
      error: 'Could not read election settings; the member was not created. Please retry.',
    });
    expect(rpcFor('create_member')).toHaveLength(0);
    expect(state.updateCalls).toHaveLength(0);
    expect(state.audit).not.toHaveBeenCalled();
    expect(state.logError).toHaveBeenCalledWith(
      'admin/members-manage eligibility settings read failed',
      state.settingsReadError
    );
  });

  it('eligibility update failure marks the member ineligible and returns 500', async () => {
    const updateError = { message: 'write failed' };
    state.updateErrors = [updateError];
    const { POST } = await import('@/app/api/admin/members-manage/route');
    const res = await POST(
      jsonReq('http://test/api/admin/members-manage', { full_name: 'Member One', age_eligible_asserted: true })
    );
    expect(res.status).toBe(500);
    expect(await res.json()).toEqual({
      error: 'Member created but eligibility could not be saved. Review this member before voting opens.',
    });
    expect(rpcFor('create_member')).toHaveLength(1);
    expect(state.updateCalls).toEqual([
      { voting_eligible: true, eligibility_reason: 'ELIGIBLE', eligibility_source: 'ADMIN_ADJUDICATION' },
      { voting_eligible: false, eligibility_reason: 'UNDETERMINED', eligibility_source: 'SYSTEM_RECOMPUTE' },
    ]);
    expect(state.logError).toHaveBeenCalledWith(
      'admin/members-manage eligibility update failed',
      updateError
    );
    expect(state.audit).not.toHaveBeenCalled();
  });

  it('applies age eligibility after a successful create and still audits', async () => {
    const { POST } = await import('@/app/api/admin/members-manage/route');
    const res = await POST(
      jsonReq('http://test/api/admin/members-manage', { full_name: 'Young Member', dob: '2010-01-01' })
    );
    expect(res.status).toBe(200);
    expect(state.updateCalls).toEqual([
      { voting_eligible: false, eligibility_reason: 'AGE_UNDER_MIN', eligibility_source: 'SYSTEM_RECOMPUTE' },
    ]);
    expect(state.audit).toHaveBeenCalledTimes(1);
    expect(state.logError).not.toHaveBeenCalled();
  });
});

describe('F8a import eligibility fails closed and CSV import does not mutate values', () => {
  it('settings read failure returns 500 without importing rows', async () => {
    // First settings read is the phase lookup; the eligibility read is second.
    state.settingsReadError = { message: 'settings unavailable' };
    state.settingsReadErrorAt = 2;
    const { POST } = await import('@/app/api/admin/members-import/route');
    const res = await POST(jsonReq('http://test/api/admin/members-import', { csv: 'full_name\nAlice' }));
    expect(res.status).toBe(500);
    expect(await res.json()).toEqual({
      error: 'Could not read election settings; no members were imported. Please retry.',
    });
    expect(state.upserts).toHaveLength(0);
    expect(state.audit).not.toHaveBeenCalled();
    expect(state.logError).toHaveBeenCalledWith(
      'admin/members-import eligibility settings read failed',
      state.settingsReadError
    );
  });

  it('undoes only the export-side formula guard and never adds a prefix', async () => {
    state.memberCount = 0;
    const csv = [
      'member_code,full_name,email,phone',
      "'=M1,'=Alice,'=alice@example.com,'+6012345",
      "M2,O'Brien,obrien@example.com,+6011122",
      "'plain,P'hello,'trailing@example.com,0123",
    ].join('\n');
    const { POST } = await import('@/app/api/admin/members-import/route');
    const res = await POST(jsonReq('http://test/api/admin/members-import', { csv }));
    expect(res.status).toBe(200);
    expect(state.upserts).toHaveLength(3);
    expect(state.upserts[0]).toMatchObject({
      member_code: '=M1',
      full_name: '=Alice',
      email: '=alice@example.com',
      phone: '+6012345',
    });
    expect(state.upserts[1]).toMatchObject({
      member_code: 'M2',
      full_name: "O'Brien",
      email: 'obrien@example.com',
      phone: '+6011122',
    });
    expect(state.upserts[2]).toMatchObject({
      member_code: "'plain",
      full_name: "P'hello",
      email: "'trailing@example.com",
      phone: '0123',
    });
  });
});

describe('F8c malformed request bodies return 400 instead of 500', () => {
  it('vote/cast rejects malformed JSON with 400 and never calls the RPC', async () => {
    const { POST } = await import('@/app/api/vote/cast/route');
    const res = await POST(rawReq('http://test/api/vote/cast', '{broken'));
    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({ success: false, message: 'Invalid request body' });
    expect(rpcFor('cast_anonymous_digital_vote')).toHaveLength(0);
  });

  it('vote/cast rejects a non-object JSON body with 400 Missing input', async () => {
    const { POST } = await import('@/app/api/vote/cast/route');
    const res = await POST(rawReq('http://test/api/vote/cast', '"just-a-string"'));
    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({ success: false, message: 'Missing input' });
    expect(rpcFor('cast_anonymous_digital_vote')).toHaveLength(0);
  });

  it('vote/cast accepts a valid body and calls the RPC', async () => {
    const { POST } = await import('@/app/api/vote/cast/route');
    const res = await POST(
      jsonReq('http://test/api/vote/cast', { credential: 'cred-1', candidateId: 'cand-1' })
    );
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ success: true, ballotId: 'B1' });
    expect(rpcFor('cast_anonymous_digital_vote')).toHaveLength(1);
  });

  it('verify-token rejects malformed JSON with 400', async () => {
    const { POST } = await import('@/app/api/auth/verify-token/route');
    const res = await POST(rawReq('http://test/api/auth/verify-token', '{broken'));
    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({ error: 'Invalid request body' });
    expect(state.tokenLookupCalls).toBe(0);
  });

  it.each([
    [{}, 'Token required'],
    [{ rawToken: 123 }, 'Token required'],
    [{ rawToken: null }, 'Token required'],
    [{ rawToken: 'abc' }, 'Invalid token format'],
    [{ rawToken: 'g'.repeat(64) }, 'Invalid token format'],
    [{ rawToken: 'a'.repeat(63) }, 'Invalid token format'],
  ])('verify-token rejects %j with 400 %s without touching tokens', async (body, message) => {
    const { POST } = await import('@/app/api/auth/verify-token/route');
    const res = await POST(jsonReq('http://test/api/auth/verify-token', body));
    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({ error: message });
    expect(state.tokenLookupCalls).toBe(0);
    expect(state.from).not.toHaveBeenCalledWith('tokens');
  });

  it('verify-token accepts a 64-hex token and reports validity', async () => {
    const { POST } = await import('@/app/api/auth/verify-token/route');
    const res = await POST(jsonReq('http://test/api/auth/verify-token', { rawToken: 'a'.repeat(64) }));
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ valid: true, tokenType: 'voting', currentPhase: 'SETUP' });
    expect(state.tokenLookupCalls).toBe(1);
  });
});

describe('F5 proxy public endpoint rate limits', () => {
  const callProxy = async (path: string, ip = '203.0.113.9') => {
    const { proxy } = await import('@/proxy');
    return proxy(new NextRequest(`http://test.local${path}`, { headers: { 'x-forwarded-for': ip } }));
  };

  it.each([
    ['/api/results', 'public_read:203.0.113.9', 3000],
    ['/api/candidates', 'public_read:203.0.113.9', 3000],
    ['/api/election/status', 'public_read:203.0.113.9', 3000],
    ['/api/verify', 'public_read:203.0.113.9', 3000],
    ['/api/auth/verify-token', 'verify_token:203.0.113.9', 3000],
    ['/api/vote', 'public_vote:203.0.113.9', 6000],
    ['/api/vote/cast', 'public_vote:203.0.113.9', 6000],
    ['/api/vote/redeem', 'public_vote:203.0.113.9', 6000],
    ['/api/admin/stats', '203.0.113.9', 1000],
  ])('rate-limits %s with its own bucket', async (path, identifier, max) => {
    const res = await callProxy(path);
    expect(res.status).toBe(200);
    const calls = rpcFor('check_rate_limit');
    expect(calls).toHaveLength(1);
    expect(calls[0].params).toEqual({
      p_identifier: identifier,
      p_window_seconds: 60,
      p_max_requests: max,
    });
  });

  it.each(['/', '/admin', '/api/nominate', '/api/nominate/search', '/api/otherwise'])(
    'leaves %s to its own handler',
    async (path) => {
      const res = await callProxy(path);
      expect(res.status).toBe(200);
      expect(rpcFor('check_rate_limit')).toHaveLength(0);
    }
  );

  it('returns 429 with CSP and Retry-After when a public bucket is denied', async () => {
    state.rateLimitResult = { data: { allowed: false }, error: null };
    const res = await callProxy('/api/vote/cast');
    expect(res.status).toBe(429);
    expect(res.headers.get('Retry-After')).toBe('60');
    expect(res.headers.get('Content-Security-Policy')).toContain("default-src 'self'");
  });

  it('fails open (with CSP) when the limiter faults on a public endpoint', async () => {
    state.rateLimitResult = { data: null, error: { message: 'limiter down' } };
    const res = await callProxy('/api/results');
    expect(res.status).toBe(200);
    expect(res.headers.get('Content-Security-Policy')).toContain("default-src 'self'");
  });
});
