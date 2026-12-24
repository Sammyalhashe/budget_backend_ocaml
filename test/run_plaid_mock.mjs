#!/usr/bin/env node
import { mkdtemp, rm } from 'node:fs/promises';
import { tmpdir } from 'node:os';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';
import { execFileSync, spawnSync } from 'node:child_process';

const mockRevision = '0d1ded9883293211e2e984d190561e0f191930f1';
const mockRepository = 'https://github.com/pametan/open-banking-mock.git';

if (Number(process.versions.node.split('.')[0]) < 24) {
  throw new Error('Node.js 24 or newer is required; enter the devenv shell first.');
}

const duneCheck = spawnSync('dune', ['--version'], { stdio: 'ignore' });
if (duneCheck.error || duneCheck.status !== 0) {
  throw new Error('dune is required; enter the devenv shell first.');
}

const mockDirectory = await mkdtemp(resolve(tmpdir(), 'plaid-mock-'));
let mock;

try {
  execFileSync(
    'git',
    ['clone', '--quiet', '--no-checkout', mockRepository, mockDirectory],
    { stdio: 'inherit' },
  );
  execFileSync('git', ['-C', mockDirectory, 'checkout', '--quiet', mockRevision], {
    stdio: 'inherit',
  });
  execFileSync('npm', ['ci', '--no-audit', '--no-fund'], {
    cwd: mockDirectory,
    stdio: 'inherit',
  });
  execFileSync('npm', ['run', 'build'], {
    cwd: mockDirectory,
    stdio: 'inherit',
  });

  const { startMockServer } = await import(
    pathToFileURL(resolve(mockDirectory, 'dist/index.js')).href
  );
  mock = await startMockServer({ seed: 42 });

  const result = spawnSync('dune', ['exec', 'test/test_plaid_mock.exe'], {
    env: {
      ...process.env,
      PLAID_BASE_URL: mock.url,
      PLAID_CLIENT_ID: 'mock-client',
      PLAID_SECRET: 'mock-secret',
    },
    stdio: 'inherit',
  });

  if (result.error) throw result.error;
  if (result.status !== 0) process.exitCode = result.status ?? 1;
} finally {
  if (mock) await mock.close();
  await rm(mockDirectory, { recursive: true, force: true });
}
