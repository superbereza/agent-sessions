/**
 * OpenCode plugin — registers this repo's `skills/` so OpenCode discovers them.
 * Adapted from obra/superpowers (MIT). Install via opencode.json:
 *   { "plugin": ["agent-sessions@git+https://github.com/superbereza/agent-sessions.git"] }
 * NOTE: OpenCode's plugin API evolves — verify against your version.
 */
import path from 'path';
import { fileURLToPath } from 'url';

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const skillsDir = path.resolve(__dirname, '../../skills');

export const ClaudeRemotePlugin = async ({ client, directory }) => ({
  config: async (config) => {
    config.skills = config.skills || {};
    config.skills.paths = config.skills.paths || [];
    if (!config.skills.paths.includes(skillsDir)) config.skills.paths.push(skillsDir);
  },
});
