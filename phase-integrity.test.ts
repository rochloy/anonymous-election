import { beforeEach, describe, expect, it, vi } from 'vitest';

const state = vi.hoisted(() => ({
  phase: 'SETUP',
  votingEnd: '2026-12-20T12:00:00Z' as string | null,
  readError: null as { code: string; message: string } | null,
  writeError: null as { code: string; message: string } | null,
  rpcError: null as { code: string; message: string } | null,
  privateError: null as { code: string; message: string } | null,
  tokenUsed: false,
  tokenWriteError: null as { message: string } | null,
  tokenFilters: [] as Array<[string, unknown]>,
  dateUpdate: vi.fn(),
  rpc: vi.fn(),
  privateRpc: vi.fn(),
  audit: vi.fn(),
}));

vi.mock('@/app/api/admin/auth', () => ({
  requireAdmin: vi.fn(async () => null),
  requireAdminWithCsrf: vi.fn(async () => null),
  getAdminSession: vi.fn(async () => ({ id: 'session-1', ip_address: null, user_agent: null, expires_at: null, scope: 'desktop' as const })),
}));
vi.mock('@/lib/audit-log', () => ({ insertAuditLog: state.audit }));
vi.mock('resend', () => ({ Resend: class {} }));

vi.mock('@/lib/supabase-server', () => {
  state.rpc.mockImplementation(async () => ({ data: null, error: state.rpcError }));
  state.privateRpc.mockImplementation(async () => ({ data: null, error: state.privateError }));
  state.dateUpdate.mockImplementation(() => ({ eq: vi.fn(async () => ({ error: state.writeError })) }));
  return {
    supabaseServer: {
      rpc: state.rpc,
      schema: vi.fn(() => ({ rpc: state.privateRpc })),
      from: vi.fn((table: string) => {
        if (table === 'election_settings') {
          return {
            select: vi.fn((fields: string) => ({
              eq: vi.fn(() => ({
                single: vi.fn(async () => ({
                  data: fields.includes('voting_end')
                    ? { nomination_start: null, nomination_end: null, voting_start: null, voting_end: state.votingEnd }
                    : { current_phase: state.phase },
                  error: fields.includes('voting_end') ? state.readError : null,
                })),
              })),
            })),
            update: state.dateUpdate,
          };
        }
        if (table === 'phase_change_tokens') {
          const readChain = {
            eq: vi.fn(() => readChain),
            // Simulate two overlapping confirmations that both read the unused snapshot.
            single: vi.fn(async () => ({
              data: { used: false, expires_at: new Date(Date.now() + 3600000).toISOString() },
              error: null,
            })),
          };
          return {
            select: vi.fn(() => readChain),
            update: vi.fn(() => {
              state.tokenFilters = [];
              const writeChain = {
                eq: vi.fn((field: string, value: unknown) => {
                  state.tokenFilters.push([field, value]);
                  return writeChain;
                }),
                select: vi.fn(async () => {
                  if (state.tokenWriteError) return { data: null, error: state.tokenWriteError };
                  const guarded = state.tokenFilters.some(([field, value]) => field === 'used' && value === false);
                  const data = guarded && state.tokenUsed ? [] : [{ used: true }];
                  state.tokenUsed = true;
                  return { data, error: null };
                }),
              };
              return writeChain;
            }),
          };
        }
        throw new Error(`unexpected table: ${table}`);
      }),
    },
  };
});

const paperCases = [
  { route: 'paper-ballot', body: { memberId: 'member-1' }, rpc: 'issue_paper_ballot', message: 'Paper ballots can only be issued while voting is open.' },
  { route: 'paper-check-in', body: { shortCode: 'TEST', memberId: 'member-1' }, rpc: 'check_in_paper_voter', message: 'Paper check-in is only possible while voting is open.' },
  { route: 'paper-invalid', body: { shortCode: 'TEST' }, rpc: 'spoil_paper_check_in', message: 'Spoiling paper check-ins is only possible while voting is open or until results are published (VOTING or VOTING_CLOSED).' },
  { route: 'paper-invalid', body: { ballotId: 'paper-1' }, rpc: 'void_anonymous_paper_blank', message: 'Voiding paper ballots is only possible while voting is open or until results are published (VOTING or VOTING_CLOSED).' },
  { route: 'paper-vote', body: { ballotId: 'paper-1', candidateId: 'candidate-1' }, rpc: 'submit_paper_vote', message: 'Recording paper votes is only possible while voting is open or until results are published (VOTING or VOTING_CLOSED).' },
  { route: 'paper-batch', body: { count: 1 }, rpc: 'generate_anonymous_blank_ballot_pool', message: 'New paper ballots can only be printed before voting closes.' },
  { route: 'paper-void-unused', body: {}, rpc: 'void_unused_anonymous_paper_blanks', message: 'Voiding unused paper ballots is only possible while voting is open or until results are published (VOTING or VOTING_CLOSED).' },
] as const;

async function post(route: string, body: object) {
  const { POST } = await import(`./app/api/admin/${route}/route.ts`);
  return POST(new Request(`http://test/api/admin/${route}`, {
    method: 'POST',
    headers: { 'Content-Type': 'application/json' },
    body: JSON.stringify(body),
  }));
}

const closedMessage = 'Election dates cannot be changed after voting has closed.';
const votingMessage = 'During voting, only the voting end date can be extended.';

describe('phase integrity', () => {
  beforeEach(() => {
    vi.resetModules();
    vi.clearAllMocks();
    state.phase = 'SETUP';
    state.votingEnd = '2026-12-20T12:00:00Z';
    state.readError = null;
    state.writeError = null;
    state.rpcError = null;
    state.privateError = null;
    state.tokenUsed = false;
    state.tokenWriteError = null;
    state.tokenFilters = [];
  });

  it.each(paperCases)('$route / $rpc maps 23514 to a fixed 409', async (testCase) => {
    state.rpcError = { code: '23514', message: 'private database row details' };
    const res = await post(testCase.route, testCase.body);
    expect(res.status).toBe(409);
    expect(await res.json()).toEqual({ error: testCase.message });
    expect(state.rpc).toHaveBeenCalledWith(testCase.rpc, expect.any(Object));
    expect(state.privateRpc).not.toHaveBeenCalled();
  });

  it.each(paperCases)('$route / $rpc preserves non-23514 status', async (testCase) => {
    state.rpcError = { code: '42501', message: 'ordinary RPC failure' };
    const res = await post(testCase.route, testCase.body);
    expect(res.status).toBe(400);
    expect(await res.json()).toEqual({ error: testCase.route === 'paper-vote' ? 'Paper vote failed.' : 'ordinary RPC failure' });
  });

  it('paper-vote maps a private fallback 23514 to 409', async () => {
    state.rpcError = { code: 'PGRST202', message: 'wrapper missing' };
    state.privateError = { code: '23514', message: 'private database row details' };
    const res = await post('paper-vote', paperCases[4].body);
    expect(res.status).toBe(409);
    expect(await res.json()).toEqual({ error: paperCases[4].message });
    expect(state.privateRpc).toHaveBeenCalledTimes(1);
  });

  it.each([
    { name: 'SETUP permits dates', phase: 'SETUP', fields: { nomination_start: '2026-12-20T10:00:00Z' }, status: 200, message: undefined },
    { name: 'VOTING permits extension', phase: 'VOTING', fields: { voting_end: '2026-12-20T13:00:00Z' }, status: 200, message: undefined },
    { name: 'VOTING rejects shortening', phase: 'VOTING', fields: { voting_end: '2026-12-20T11:00:00Z' }, status: 409, message: votingMessage },
    { name: 'VOTING allows re-saving an unchanged end (no-op)', phase: 'VOTING', fields: { voting_end: '2026-12-20T12:00:00Z' }, status: 200, message: undefined },
    { name: 'VOTING dashboard save: all four dates, only end extended', phase: 'VOTING', fields: { nomination_start: null, nomination_end: null, voting_start: null, voting_end: '2026-12-20T13:00:00Z' }, status: 200, message: undefined },
    { name: 'VOTING dashboard save: all four dates, start changed', phase: 'VOTING', fields: { nomination_start: null, nomination_end: null, voting_start: '2026-12-19T09:00:00Z', voting_end: '2026-12-20T13:00:00Z' }, status: 409, message: votingMessage },
    { name: 'VOTING rejects another field', phase: 'VOTING', fields: { voting_start: '2026-12-20T10:00:00Z', voting_end: '2026-12-20T13:00:00Z' }, status: 409, message: votingMessage },
    { name: 'VOTING rejects null end', phase: 'VOTING', fields: { voting_end: null }, status: 409, message: votingMessage },
    { name: 'VOTING_CLOSED rejects dates', phase: 'VOTING_CLOSED', fields: { voting_end: '2026-12-20T13:00:00Z' }, status: 409, message: closedMessage },
    { name: 'COMPLETED rejects dates', phase: 'COMPLETED', fields: { voting_end: '2026-12-20T13:00:00Z' }, status: 409, message: closedMessage },
  ])('update_dates: $name', async ({ phase, fields, status, message }) => {
    state.phase = phase;
    const res = await post('phase', { action: 'update_dates', ...fields });
    expect(res.status).toBe(status);
    if (status === 200) {
      expect(await res.json()).toMatchObject({ success: true });
      expect(state.dateUpdate).toHaveBeenCalledWith(expect.objectContaining(fields));
    } else {
      expect(await res.json()).toEqual({ error: message });
      expect(state.dateUpdate).not.toHaveBeenCalled();
    }
  });

  it('update_dates maps a 23514 race to fixed 409', async () => {
    state.writeError = { code: '23514', message: 'private database row details' };
    const res = await post('phase', { action: 'update_dates', voting_end: '2026-12-20T13:00:00Z' });
    expect(res.status).toBe(409);
    expect(await res.json()).toEqual({ error: 'Election dates cannot be changed in the current phase.' });
    expect(state.dateUpdate).toHaveBeenCalledTimes(1);
  });

  it('update_dates preserves non-23514 update errors', async () => {
    state.writeError = { code: '42501', message: 'ordinary error' };
    const res = await post('phase', { action: 'update_dates', voting_end: '2026-12-20T13:00:00Z' });
    expect(res.status).toBe(500);
    expect(await res.json()).toEqual({ error: 'Failed to update election dates' });
  });

  it('update_dates fails without a write when reading the current end fails', async () => {
    state.phase = 'VOTING';
    state.readError = { code: '42501', message: 'ordinary error' };
    const res = await post('phase', { action: 'update_dates', voting_end: '2026-12-20T13:00:00Z' });
    expect(res.status).toBe(500);
    expect(state.dateUpdate).not.toHaveBeenCalled();
  });

  it('confirm accepts the first claim but rejects the second stale-read claim with zero updated rows', async () => {
    const body = { action: 'confirm', token: 'test-confirmation-token', phase: 'NOMINATION' };
    const first = await post('phase', body);
    expect(first.status).toBe(200);
    expect(await first.json()).toMatchObject({ success: true });
    expect(state.tokenUsed).toBe(true);
    expect(state.audit).toHaveBeenCalledTimes(1);

    const second = await post('phase', body);
    expect(second.status).toBe(400);
    expect(await second.json()).toEqual({ error: 'Confirmation link already used' });
    expect(state.tokenFilters).toContainEqual(['used', false]);
    expect(state.audit).toHaveBeenCalledTimes(1);
  });

  it('confirm fails closed on a token update error without an audit', async () => {
    state.tokenWriteError = { message: 'ordinary error' };
    const res = await post('phase', { action: 'confirm', token: 'test-confirmation-token', phase: 'NOMINATION' });
    expect(res.status).toBe(500);
    expect(await res.json()).toEqual({ error: 'Failed to confirm phase change' });
    expect(state.audit).not.toHaveBeenCalled();
  });
});
