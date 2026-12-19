import { beforeEach, describe, expect, it, vi } from 'vitest';

const state = vi.hoisted(() => ({
  phase: 'SETUP',
  phaseError: null as { message: string } | null,
  writeError: null as { code: string; message: string } | null,
  insert: vi.fn(),
  update: vi.fn(),
  delete: vi.fn(),
}));

vi.mock('@/app/api/admin/auth', () => ({
  requireAdminWithCsrf: vi.fn(async () => null),
  getAdminSession: vi.fn(async () => ({ id: 'session-1', ip_address: null, user_agent: null, expires_at: null, scope: 'desktop' as const })),
}));

vi.mock('@/lib/audit-log', () => ({
  insertAuditLog: vi.fn(async () => undefined),
}));

vi.mock('@/lib/supabase-server', () => {
  const writeResult = async () => ({
    data: state.writeError ? null : { id: 'candidate-1', full_name: 'Candidate One' },
    error: state.writeError,
  });
  state.insert.mockImplementation(() => ({
    select: vi.fn(() => ({ single: vi.fn(writeResult) })),
  }));
  state.update.mockImplementation(() => ({
    eq: vi.fn(() => ({
      select: vi.fn(() => ({ single: vi.fn(writeResult) })),
    })),
  }));
  state.delete.mockImplementation(() => ({ eq: vi.fn(writeResult) }));

  return {
    supabaseServer: {
      from: vi.fn((table: string) => {
        if (table === 'election_settings') {
          return {
            select: vi.fn(() => ({
              eq: vi.fn(() => ({
                single: vi.fn(async () => ({
                  data: state.phaseError ? null : { current_phase: state.phase },
                  error: state.phaseError,
                })),
              })),
            })),
          };
        }
        if (table === 'candidates') {
          return { insert: state.insert, update: state.update, delete: state.delete };
        }
        if (table === 'ballots') {
          return {
            select: vi.fn(() => ({
              eq: vi.fn(() => ({ limit: vi.fn(async () => ({ data: [], error: null })) })),
            })),
          };
        }
        throw new Error(`unexpected table: ${table}`);
      }),
    },
  };
});

const operations = [
  { name: 'POST', method: 'POST', body: { full_name: 'Candidate One' }, write: 'insert' },
  // Include a valid name so the existing required-name validator does not mask the freeze guard.
  { name: 'PATCH is_active:false', method: 'PATCH', body: { id: 'candidate-1', full_name: 'Candidate One', is_active: false }, write: 'update' },
  { name: 'PATCH full_name', method: 'PATCH', body: { id: 'candidate-1', full_name: 'Renamed Candidate' }, write: 'update' },
  { name: 'DELETE', method: 'DELETE', body: undefined, write: 'delete' },
] as const;

async function invoke(operation: typeof operations[number]) {
  const route = await import('@/app/api/admin/candidates/route');
  return route[operation.method](new Request(
    `http://test/api/admin/candidates${operation.method === 'DELETE' ? '?id=candidate-1' : ''}`,
    {
      method: operation.method,
      headers: { 'Content-Type': 'application/json' },
      body: operation.body === undefined ? undefined : JSON.stringify(operation.body),
    }
  ));
}

function expectNoWrites() {
  expect(state.insert).not.toHaveBeenCalled();
  expect(state.update).not.toHaveBeenCalled();
  expect(state.delete).not.toHaveBeenCalled();
}

describe('admin candidates freeze once voting opens', () => {
  beforeEach(() => {
    vi.resetModules();
    vi.clearAllMocks();
    state.phase = 'SETUP';
    state.phaseError = null;
    state.writeError = null;
  });

  describe.each(['VOTING', 'VOTING_CLOSED', 'COMPLETED'])('%s', (phase) => {
    it.each(operations)('blocks $name without writing candidates', async (operation) => {
      state.phase = phase;
      const res = await invoke(operation);

      expect(res.status).toBe(409);
      expect((await res.json()).error).toContain('once voting has opened');
      expectNoWrites();
    });
  });

  it.each(operations)('SETUP control permits $name and writes candidates', async (operation) => {
    const res = await invoke(operation);

    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ success: true });
    expect(state[operation.write]).toHaveBeenCalledTimes(1);
    if (operation.method === 'POST') {
      expect(state.insert).toHaveBeenCalledWith({ full_name: 'Candidate One', statement: null, is_active: true });
    } else if (operation.method === 'PATCH') {
      const updates = 'is_active' in operation.body
        ? { full_name: operation.body.full_name, is_active: operation.body.is_active }
        : { full_name: operation.body.full_name };
      expect(state.update).toHaveBeenCalledWith(updates);
    }
  });

  it('NOMINATION_CLOSED control permits POST and writes candidates', async () => {
    state.phase = 'NOMINATION_CLOSED';
    const res = await invoke(operations[0]);

    expect(res.status).toBe(200);
    expect(await res.json()).toMatchObject({ success: true });
    expect(state.insert).toHaveBeenCalledTimes(1);
  });

  it('returns 409 when PATCH races with the database freeze trigger', async () => {
    state.writeError = { code: '23514', message: 'candidate list is frozen...' };
    const res = await invoke(operations[1]);

    expect(state.update).toHaveBeenCalledWith({ full_name: 'Candidate One', is_active: false });
    expect(res.status).toBe(409);
    expect((await res.json()).error).toContain('once voting has opened');
  });

  it.each(operations)('returns 500 without writing on a phase read error for $name', async (operation) => {
    state.phaseError = { message: 'election_settings read failed' };
    const res = await invoke(operation);

    expect(res.status).toBe(500);
    expect(await res.json()).toEqual({ error: 'Could not read election phase' });
    expectNoWrites();
  });
});
