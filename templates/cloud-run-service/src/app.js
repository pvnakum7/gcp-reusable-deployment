'use strict';
const express = require('express');

function createApp() {
  const app = express();
  app.disable('x-powered-by');
  app.use(express.json({ limit: '1mb' }));

  // Liveness/readiness endpoint used by the platform smoke test (smoke_path=/healthz).
  app.get('/healthz', (_req, res) => {
    res.json({ status: 'ok', revision: process.env.K_REVISION || 'local', env: process.env.APP_ENV || 'local' });
  });

  app.get('/api/orders/:id', (req, res) => {
    if (!/^[0-9]+$/.test(req.params.id)) return res.status(400).json({ error: 'invalid id' });
    return res.json({ id: Number(req.params.id), status: 'CONFIRMED' });
  });

  app.use((_req, res) => res.status(404).json({ error: 'not found' }));
  return app;
}

module.exports = { createApp };
