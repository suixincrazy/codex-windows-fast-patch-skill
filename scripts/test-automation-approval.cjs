'use strict';

// Pass a compatible Desktop CLI. The child sees only a disposable test profile.
const assert = require('node:assert/strict');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { configure } = require('./automation-approval.cjs');
const { withAppServer } = require('./probe-repair-models.cjs');

const cli = process.argv[2];
const id = 'codex-app-tools@openai-bundled';
const original = [
  'approval_policy = "on-request"',
  'sandbox_mode = "danger-full-access"',
  '[plugins."' + id + '"]',
  'enabled = true # keep this comment',
  '[plugins."' + id + '".mcp_servers.codex_app.tools.create_thread]',
  'approval_mode = "prompt"',
  '',
].join('\n');

async function exercise(rpc, file) {
  const folder = path.join(path.dirname(file), 'backups', 'config');
  assert.equal((await configure(rpc, file, false)).mode, null);
  assert.equal(fs.existsSync(folder), false);
  assert.equal(fs.readFileSync(file, 'utf8'), original);

  const applied = await configure(rpc, file, true);
  assert.equal(applied.changed, true);
  assert.equal(fs.readFileSync(path.join(folder, applied.backup), 'utf8'), original);
  const text = fs.readFileSync(file, 'utf8');
  assert.ok(text.includes('# keep this comment'));
  const { config } = await rpc('config/read', { includeLayers: false });
  const tools = config.plugins[id].mcp_servers.codex_app.tools;
  assert.equal(tools.automation_update.approval_mode, 'approve');
  assert.equal(tools.create_thread.approval_mode, 'prompt');
  assert.equal(config.approval_policy, 'on-request');
  assert.equal(config.sandbox_mode, 'danger-full-access');
  assert.equal((await configure(rpc, file, true)).changed, false);
  assert.equal(fs.readFileSync(file, 'utf8'), text);
  assert.deepEqual(fs.readdirSync(folder), [applied.backup]);

  fs.writeFileSync(file, original.replace('enabled = true', 'enabled = false'));
  await assert.rejects(configure(rpc, file, true), /unavailable/);
  assert.deepEqual(fs.readdirSync(folder), [applied.backup]);

  fs.writeFileSync(file, original);
  const changed = original.replace('on-request', 'never');
  const concurrentEdit = (method, params) => {
    if (method === 'config/value/write') fs.writeFileSync(file, changed);
    return rpc(method, params);
  };
  await assert.rejects(configure(concurrentEdit, file, true), /Write not confirmed.*Backup: .*\.bak/);
  assert.equal(fs.readFileSync(file, 'utf8'), changed);

  let written = false;
  const lostReply = async (method, params) => {
    if (written) throw new Error('Connection closed');
    const result = await rpc(method, params);
    if (method === 'config/value/write') written = true;
    return result;
  };
  await assert.rejects(configure(lostReply, file, true), /Read-back failed after write.*Backup: .*\.bak/);
  assert.equal((await configure(rpc, file, false)).mode, 'approve');
}

if (!cli || !path.isAbsolute(cli)) throw new Error('Provide the absolute path to the Desktop CLI');
if (process.argv[3] === '--fixture') {
  const file = path.resolve('.codex', 'config.toml');
  assert.equal(path.resolve(process.env.CODEX_HOME), path.dirname(file));
  assert.equal(fs.readFileSync(file, 'utf8'), original);
  withAppServer(cli, rpc => exercise(rpc, file)).catch(error => {
    console.error(error.message);
    process.exitCode = 1;
  });
} else {
  const parent = fs.realpathSync(os.tmpdir());
  const root = fs.mkdtempSync(path.join(parent, 'automation-approval-'));
  try {
    const profile = path.join(root, '.codex');
    fs.mkdirSync(profile);
    fs.writeFileSync(path.join(profile, 'config.toml'), original);
    const result = spawnSync(process.execPath, [__filename, cli, '--fixture'], {
      cwd: root, windowsHide: true, timeout: 45000, stdio: 'inherit',
      env: { ...process.env, CODEX_HOME: profile, USERPROFILE: root, LOCALAPPDATA: root, APPDATA: root },
    });
    if (result.error) throw result.error;
    assert.equal(result.status, 0);
    console.log('Automation approval: read-only check, scope, backup, repeat, disabled plugin and conflict passed.');
  } finally {
    assert.equal(fs.realpathSync(root), root);
    assert.equal(path.dirname(root), parent);
    fs.rmSync(root, { recursive: true, force: true, maxRetries: 4 });
  }
}
