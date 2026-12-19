import { beforeEach, describe, expect, it, vi } from 'vitest';

const state = vi.hoisted(() => ({
  phase: 'SETUP',
  sessionId: 'session-current',
  confirmationSessionId: 'session-current',
  phaseTokenExists: true,
  wipeTokenExists: true,
  wipeConfirmed: true,
  wipeExpired: false,
  wipeReadError: false,
  earlierReadError: false,
  ballots: [{ channel: 'DIGITAL' }, { channel: 'PAPER' }, { channel: 'PAPER' }],
  members: 10,
  auditError: null as { code: string; message: string } | null,
  audit: vi.fn(),
  logError: vi.fn(),
  rpc: vi.fn(),
  from: vi.fn(),
  update: vi.fn(),
  wipeFilters: [] as Array<[string, unknown]>,
}));

vi.mock('@/app/api/admin/auth', () => ({
  requireAdmin: vi.fn(async () => null),
  requireAdminWithCsrf: vi.fn(async () => null),
  getAdminSession: vi.fn(async () => ({ id: state.sessionId, ip_address: '127.0.0.1', scope: 'desktop' as const })),
}));
vi.mock('@/lib/audit-log', () => ({ insertAuditLog: state.audit }));
vi.mock('@/lib/safe-log', () => ({ logError: state.logError }));
vi.mock('resend', () => ({ Resend: class {} }));

vi.mock('@/lib/supabase-server', () => {
  const member = { id: 'member-1', full_name: 'Member One', member_code: 'MEMBER1' };
  state.audit.mockImplementation(async () => ({ error: state.auditError }));
  state.update.mockImplementation(() => ({ eq: vi.fn(async () => ({ error: null })) }));
  state.rpc.mockImplementation(async (fn: string) => {
    if (fn === 'create_member' || fn === 'set_member_active') return { data: member, error: null };
    if (fn === 'check_in_paper_voter') {
      return { data: [{ success: true, message: 'Checked in', member_name: member.full_name, member_code: member.member_code, short_code: 'SHORT1', participation_date: '2026-12-19', status: 'ISSUED_TO_VOTER' }], error: null };
    }
    if (fn === 'wipe_election_data') return { data: [{ success: true, message: 'Wiped' }], error: null };
    throw new Error(`unexpected RPC: ${fn}`);
  });
  state.from.mockImplementation((table: string) => {
    if (table === 'election_settings') {
      return {
        select: vi.fn(() => {
          const chain = {
            eq: vi.fn(() => chain),
            single: vi.fn(async () => ({ data: { current_phase: state.phase }, error: null })),
          };
          return chain;
        }),
        update: state.update,
      };
    }
    if (table === 'members' || table === 'ballots' || table === 'tokens') {
      const count = table === 'members' ? state.members : table === 'ballots' ? state.ballots.length : 1;
      const chain = { count, error: null, eq: vi.fn(() => chain) };
      return { select: vi.fn(() => chain) };
    }
    if (table === 'candidates') {
      return {
        insert: vi.fn(() => ({ select: vi.fn(() => ({ single: vi.fn(async () => ({ data: { id: 'candidate-1', full_name: 'Candidate One' }, error: null })) })) })),
      };
    }
    if (table === 'phase_change_tokens') {
      const chain = {
        eq: vi.fn(() => chain),
        order: vi.fn(() => chain),
        limit: vi.fn(() => chain),
        maybeSingle: vi.fn(async () => ({
          data: state.phaseTokenExists ? { admin_session_id: state.confirmationSessionId, used: true, expires_at: new Date(Date.now() + 60000).toISOString() } : null,
          error: null,
        })),
      };
      const deleteChain = { eq: vi.fn(() => deleteChain) };
      return { select: vi.fn(() => chain), delete: vi.fn(() => deleteChain) };
    }
    if (table === 'wipe_confirmation_tokens') {
      return {
        select: vi.fn(() => {
          const filters: Array<[string, unknown]> = [];
          const chain = {
            eq: vi.fn((field: string, value: unknown) => {
              filters.push([field, value]);
              state.wipeFilters.push([field, value]);
              return chain;
            }),
            neq: vi.fn((field: string, value: unknown) => {
              filters.push([`not:${field}`, value]);
              state.wipeFilters.push([`not:${field}`, value]);
              return chain;
            }),
            not: vi.fn((field: string, operator: string, value: unknown) => {
              state.wipeFilters.push([`${field}:${operator}`, value]);
              return chain;
            }),
            gt: vi.fn((field: string, value: unknown) => {
              state.wipeFilters.push([`${field}:gt`, value]);
              return chain;
            }),
            maybeSingle: vi.fn(async () => ({
              data: state.wipeTokenExists && filters.some(([field, value]) => field === 'admin_session_id' && value === state.confirmationSessionId)
                ? { token_hash: 'stored-hash', confirmed_at: state.wipeConfirmed ? '2026-12-19T00:00:00Z' : null, expires_at: new Date(Date.now() + (state.wipeExpired ? -60000 : 60000)).toISOString() }
                : null,
              error: state.wipeReadError ? { code: '42501' } : null,
            })),
            limit: vi.fn(async () => ({
              data: state.wipeTokenExists && state.wipeConfirmed && !state.wipeExpired && filters.some(([field, value]) => field === 'not:admin_session_id' && value !== state.confirmationSessionId)
                ? [{ admin_session_id: state.confirmationSessionId }] : [],
              error: state.earlierReadError ? { code: '42501' } : null,
            })),
          };
          return chain;
        }),
      };
    }
    throw new Error(`unexpected table: ${table}`);
  });
  return { supabaseServer: { from: state.from, rpc: state.rpc } };
});

async function post(route: string, body: object, method: 'POST' | 'PATCH' = 'POST') {
  const handlers = await import(`./app/api/admin/${route}/route.ts`);
  return handlers[method](new Request(`http://test/api/admin/${route}`, {
    method,
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  }));
}

const earlierMessage = 'This confirmation was requested in an earlier login session. Please request a new confirmation email.';
const forbiddenKeys = ['full_name', 'member_name', 'member_code', 'email', 'phone', 'participation_date', 'short_code'];
const auditCases = [
  { route: 'candidates', method: 'POST', body: { full_name: 'Candidate One' }, action: 'CANDIDATE_CREATED', context: 'admin/candidates create audit failed' },
  { route: 'members-manage', method: 'PATCH', body: { id: 'member-1', is_active: false }, action: 'MEMBER_DEACTIVATED', context: 'admin/members-manage active audit failed' },
  { route: 'members-manage', method: 'POST', body: { full_name: 'Member One' }, action: 'MEMBER_CREATED', context: 'admin/members-manage create audit failed' },
  { route: 'paper-check-in', method: 'POST', body: { shortCode: 'SHORT1', memberId: 'member-1' }, action: 'PAPER_CHECK_IN_API', context: 'admin/paper-check-in audit failed' },
] as const;

describe('admin data quality', () => {
  beforeEach(() => {
    vi.resetModules();
    vi.clearAllMocks();
    state.phase = 'SETUP';
    state.sessionId = 'session-current';
    state.confirmationSessionId = 'session-current';
    state.phaseTokenExists = true;
    state.wipeTokenExists = true;
    state.wipeConfirmed = true;
    state.wipeExpired = false;
    state.wipeReadError = false;
    state.earlierReadError = false;
    state.ballots = [{ channel: 'DIGITAL' }, { channel: 'PAPER' }, { channel: 'PAPER' }];
    state.members = 10;
    state.auditError = null;
    state.wipeFilters = [];
  });

  it('stats counts digital and paper ballots, not used voting tokens', async () => {
    state.phase = 'VOTING_CLOSED';
    const { GET } = await import('@/app/api/admin/stats/route');
    const res = await GET();
    expect(res.status).toBe(200);
    expect(await res.json()).toEqual({ totalMembers: 10, votesCast: 3, remainingVotes: 7, turnoutPercentage: 30, currentPhase: 'VOTING_CLOSED' });
    expect(state.from).toHaveBeenCalledWith('ballots');
    expect(state.from).not.toHaveBeenCalledWith('tokens');
  });

  it('stats preserves the VOTING anti-coercion response exactly', async () => {
    state.phase = 'VOTING';
    const { GET } = await import('@/app/api/admin/stats/route');
    expect(await (await GET()).json()).toEqual({ totalMembers: 10, currentPhase: 'VOTING', liveTurnoutHidden: true });
  });

  it('stats handles zero members and clamps remaining votes', async () => {
    state.members = 0;
    const { GET } = await import('@/app/api/admin/stats/route');
    expect(await (await GET()).json()).toMatchObject({ votesCast: 3, remainingVotes: 0, turnoutPercentage: 0 });
  });

  it.each(auditCases)('$action uses non-personal audit details without changing the UI response', async (testCase) => {
    const res = await post(testCase.route, testCase.body, testCase.method);
    expect(res.status).toBe(200);
    const payload = await res.json();
    expect(payload.success).toBe(true);
    expect(state.audit).toHaveBeenCalledTimes(1);
    const audit = state.audit.mock.calls[0][0];
    expect(audit.action).toBe(testCase.action);
    for (const key of forbiddenKeys) expect(audit.details).not.toHaveProperty(key);
    if (testCase.route === 'candidates') {
      expect(audit.details).toEqual({ candidate_id: 'candidate-1', admin_ip: '127.0.0.1' });
      expect(payload.candidate.full_name).toBe('Candidate One');
    } else {
      expect(audit.memberId).toBe('member-1');
      if (testCase.route === 'paper-check-in') {
        expect(audit.details).toEqual({ status: 'ISSUED_TO_VOTER', admin_ip: '127.0.0.1' });
        expect(payload).toMatchObject({ memberName: 'Member One', memberCode: 'MEMBER1', shortCode: 'SHORT1', participationDate: '2026-12-19' });
      } else {
        expect(audit.details).toEqual({ admin_ip: '127.0.0.1' });
        expect(payload.member).toMatchObject({ full_name: 'Member One', member_code: 'MEMBER1' });
      }
    }
    expect(state.logError).not.toHaveBeenCalled();
  });

  it.each(auditCases)('$action safely logs audit failure but still succeeds', async (testCase) => {
    state.auditError = { code: '23514', message: 'sensitive database details' };
    const res = await post(testCase.route, testCase.body, testCase.method);
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ success: true });
    expect(state.logError).toHaveBeenCalledExactlyOnceWith(testCase.context, state.auditError);
  });

  it.each(['verify_token', 'execute', 'execute_reset'])('phase %s rejects an earlier session distinctly', async (action) => {
    state.confirmationSessionId = 'session-earlier';
    state.phase = action === 'execute_reset' ? 'COMPLETED' : 'SETUP';
    const res = await post('phase', { action, phase: 'NOMINATION', confirmText: action === 'execute_reset' ? 'RESET' : 'CONFIRM' });
    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({ error: earlierMessage });
    expect(state.update).not.toHaveBeenCalled();
    expect(state.audit).not.toHaveBeenCalled();
  });

  it.each(['verify_token', 'execute', 'execute_reset'])('phase %s still accepts same-session confirmation', async (action) => {
    state.phase = action === 'execute_reset' ? 'COMPLETED' : 'SETUP';
    const res = await post('phase', { action, phase: 'NOMINATION', confirmText: action === 'execute_reset' ? 'RESET' : 'CONFIRM' });
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ success: true });
  });

  it('phase missing confirmation keeps its existing error', async () => {
    state.phaseTokenExists = false;
    const res = await post('phase', { action: 'execute', phase: 'NOMINATION', confirmText: 'CONFIRM' });
    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({ error: 'Email confirmation required. Please click the link in the confirmation email first.' });
  });

  const wipeBody = { action: 'execute', confirm1: 'WIPE', confirm2: 'DELETE ALL DATA' };

  it('wipe identifies earlier-session confirmation without authorizing execution', async () => {
    state.confirmationSessionId = 'session-earlier';
    const res = await post('wipe-database', wipeBody);
    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({ error: earlierMessage });
    expect(state.rpc).not.toHaveBeenCalled();
    expect(state.wipeFilters).toContainEqual(['admin_session_id', 'session-current']);
    expect(state.wipeFilters).toContainEqual(['not:admin_session_id', 'session-current']);
    expect(state.wipeFilters).toContainEqual(['confirmed_at:is', null]);
    expect(state.wipeFilters.some(([field]) => field === 'expires_at:gt')).toBe(true);
  });

  it('wipe still executes only with the current-session hash and ID', async () => {
    const res = await post('wipe-database', wipeBody);
    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ success: true });
    expect(state.rpc).toHaveBeenCalledExactlyOnceWith('wipe_election_data', { p_admin_id: 'session-current', p_token_hash: 'stored-hash' });
    expect(state.wipeFilters).toEqual([['admin_session_id', 'session-current']]);
  });

  it.each(['absent', 'unconfirmed-earlier', 'expired-earlier'])('wipe keeps the missing-confirmation error for %s tokens', async (kind) => {
    state.wipeTokenExists = kind !== 'absent';
    state.confirmationSessionId = 'session-earlier';
    state.wipeConfirmed = kind !== 'unconfirmed-earlier';
    state.wipeExpired = kind === 'expired-earlier';
    const res = await post('wipe-database', wipeBody);
    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({ error: 'Email confirmation required. Please request a confirmation email first.' });
    expect(state.rpc).not.toHaveBeenCalled();
  });

  it.each(['current', 'earlier'])('wipe fails closed when the %s token lookup fails', async (lookup) => {
    state.wipeReadError = lookup === 'current';
    state.earlierReadError = lookup === 'earlier';
    state.confirmationSessionId = 'session-earlier';
    const res = await post('wipe-database', wipeBody);
    expect(res.status).toBe(500);
    expect(await res.json()).toEqual({ error: 'Server error' });
    expect(state.rpc).not.toHaveBeenCalled();
  });
});
