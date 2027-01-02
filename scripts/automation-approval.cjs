'use strict';

const fs = require('node:fs');
const path = require('node:path');
const { isDeepStrictEqual } = require('node:util');
const { withAppServer } = require('./probe-repair-models.cjs');

const plugin = 'codex-app-tools@openai-bundled';
const keyPath = 'plugins.' + plugin + '.mcp_servers.codex_app.tools.automation_update.approval_mode';
const modeOf = config => config.plugins?.[plugin]?.mcp_servers?.codex_app?.tools?.automation_update?.approval_mode ?? null;

class ConfigWriteError extends Error {}

function backupConfig(file) {
  const dir = path.join(path.dirname(file), 'backups', 'config');
  const name = 'config.toml.' + new Date().toISOString().replace(/[:.]/g, '-') + '.automation-approval.bak';
  fs.mkdirSync(dir, { recursive: true });
  const backup = path.join(dir, name);
  fs.copyFileSync(file, backup, fs.constants.COPYFILE_EXCL);
  if (!fs.readFileSync(file).equals(fs.readFileSync(backup))) throw new Error('Config backup mismatch');
  return name;
}

async function inspect(rpc, file) {
  const response = await rpc('config/read', { includeLayers: true, cwd: null });
  const user = response.layers.find(layer => layer.name.type === 'user' && !layer.name.profile);
  if (!user?.version || path.resolve(user.name.file).toLowerCase() !== path.resolve(file).toLowerCase()) {
    throw new Error('Expected the Desktop user config layer');
  }
  const server = response.config.plugins?.[plugin]?.mcp_servers?.codex_app;
  if (user.config.plugins?.[plugin]?.enabled !== true || response.config.plugins?.[plugin]?.enabled !== true ||
      server?.enabled === false ||
      server?.disabled_tools?.includes('automation_update') ||
      (server?.enabled_tools && !server.enabled_tools.includes('automation_update'))) {
    throw new Error('The plugin or tool is unavailable; no enabling changes are permitted');
  }
  const mode = modeOf(user.config);
  if (modeOf(response.config) !== mode) throw new Error('Another layer controls automation_update');
  return { user, mode };
}

async function configure(rpc, file, apply) {
  const { user, mode } = await inspect(rpc, file);
  const result = { mode, changed: false, backup: null };
  if (!apply || mode === 'approve') return result;

  const expected = user.config;
  const settings = expected.plugins[plugin];
  settings.mcp_servers ??= {};
  const server = settings.mcp_servers.codex_app ??= {};
  server.tools ??= {};
  server.tools.automation_update ??= {};
  server.tools.automation_update.approval_mode = 'approve';

  result.backup = backupConfig(file);
  let write;
  try {
    write = await rpc('config/value/write', {
      keyPath, value: 'approve', mergeStrategy: 'replace', filePath: file, expectedVersion: user.version,
    });
    const after = await inspect(rpc, file);
    if (write.status !== 'ok' || after.user.version !== write.version ||
        !isDeepStrictEqual(after.user.config, expected)) {
      throw new Error('Unexpected user config');
    }
  } catch {
    const stage = write ? 'Read-back failed after write' : 'Write not confirmed';
    throw new ConfigWriteError(stage + '; recheck the user preference before retrying. Backup: backups/config/' + result.backup);
  }
  return { ...result, mode: 'approve', changed: true };
}

module.exports = { configure };
if (require.main === module) {
  const [, , cli, action] = process.argv;
  if (process.env.CODEX_HOME || !['check', 'approve'].includes(action)) {
    throw new Error('Expected a Desktop check or approve operation');
  }
  const file = path.join(process.env.USERPROFILE, '.codex', 'config.toml');
  withAppServer(cli, rpc => configure(rpc, file, action === 'approve'))
    .then(result => console.log(JSON.stringify(result)))
    .catch(error => {
      console.error(error instanceof ConfigWriteError ? error.message :
        'Could not verify the automation override. Check the enabled plugin, config layers and backups/config.');
      process.exitCode = 1;
    });
}
