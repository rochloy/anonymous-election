import { defineConfig } from 'vitest/config';
import path from 'path';

export default defineConfig({
  test: {
    environment: 'node',
    include: [
      'f4-public-routes.test.ts',
      'rate-limit-policy.test.ts',
      'safe-log.test.ts',
      'wipe-confirmation.test.ts',
      'datetime-local.test.ts',
      'adjudication-export-regressions.test.ts',
      'reporting-route.test.ts',
      'wipe-completeness-regression.test.ts',
      'email-send.test.ts',
      'phase-email-failure.test.ts',
      'candidates-freeze.test.ts',
      'phase-integrity.test.ts',
      'admin-data-quality.test.ts',
      'hardening-leftovers.test.ts',
    ],
    clearMocks: true,
  },
  resolve: {
    alias: {
      '@': path.resolve(__dirname, '.'),
    },
  },
});
