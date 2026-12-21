'use strict';
// New Relic Node.js agent. NEW_RELIC_APP_NAME is injected by the platform from the management
// sheet (newrelic_app_name). NEW_RELIC_LICENSE_KEY comes from Secret Manager (secret_env).
exports.config = {
  app_name: [process.env.NEW_RELIC_APP_NAME || 'orders-api-local'],
  license_key: process.env.NEW_RELIC_LICENSE_KEY || '',
  agent_enabled: Boolean(process.env.NEW_RELIC_LICENSE_KEY),
  distributed_tracing: { enabled: true },
  logging: { level: 'info', filepath: 'stdout' },
  allow_all_headers: true,
  attributes: { exclude: ['request.headers.authorization', 'request.headers.cookie'] },
};
