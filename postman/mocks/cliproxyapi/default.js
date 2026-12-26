// Contract fixtures based on the upstream CLIProxyAPI management handlers and quota UI.
// All credentials and account identifiers below are synthetic.
const http = require('http');

http.createServer(async (req, res) => {
  const send = (status, body) => {
    res.writeHead(status, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify(body));
  };
  const key = (req.headers.authorization || '').replace(/^Bearer /, '');
  if (key === 'fixture-denied') return send(401, { error: 'unauthorized' });
  if (key === 'fixture-forbidden') return send(403, { error: 'remote management disabled' });
  if (key === 'fixture-missing') return send(404, { error: 'not found' });
  if (key === 'fixture-html') {
    res.writeHead(502, { 'Content-Type': 'text/html' });
    return res.end('<html>private-provider-detail</html>');
  }
  if (key === 'fixture-redirect') {
    res.writeHead(302, { Location: '/unexpected-redirect' });
    return res.end();
  }
  if (key === 'fixture-oversize') return send(200, { padding: 'x'.repeat(1_048_577) });
  if (key !== 'fixture-management-key') return send(401, { error: 'unauthorized' });

  const path = new URL(req.url, 'http://localhost').pathname;
  // @endpoint GET /v0/management/auth-files
  if (req.method === 'GET' && path === '/v0/management/auth-files') {
    return send(200, { files: [
      { provider: 'codex', auth_index: 'codex-fixture', label: 'Codex fixture', id_token: { chatgpt_account_id: 'workspace-fixture' } },
      { provider: 'claude', auth_index: 'claude-fixture', label: 'Claude fixture' },
      { provider: 'antigravity', auth_index: 'antigravity-fixture', label: 'Antigravity fixture', project_id: 'project-fixture' },
    ] });
  }
  // @endpoint POST /v0/management/api-call
  if (req.method === 'POST' && path === '/v0/management/api-call') {
    let body = req.body;
    if (!body) {
      let raw = '';
      for await (const chunk of req) raw += chunk;
      try { body = JSON.parse(raw); } catch { return send(400, { error: 'invalid JSON' }); }
    }
    if (typeof body === 'string') body = JSON.parse(body);
    if (body.header?.Authorization !== 'Bearer $TOKEN$') return send(400, { error: 'token placeholder required' });
    let quota;
    if (body.auth_index === 'codex-fixture') {
      if (body.url !== 'https://chatgpt.com/backend-api/wham/usage' || body.method !== 'GET'
          || body.header['Chatgpt-Account-Id'] !== 'workspace-fixture') return send(400, { error: 'invalid Codex quota request' });
      quota = { plan_type: 'plus', rate_limit: {
        primary_window: { used_percent: 30, reset_at: 1_893_456_000, limit_window_seconds: 18_000 },
        secondary_window: { used_percent: 70, reset_at: 1_893_974_400, limit_window_seconds: 604_800 },
      } };
    } else if (body.auth_index === 'claude-fixture') {
      if (body.url !== 'https://api.anthropic.com/api/oauth/usage' || body.method !== 'GET'
          || body.header['anthropic-beta'] !== 'oauth-2025-04-20') return send(400, { error: 'invalid Claude quota request' });
      quota = { five_hour: { utilization: 40, resets_at: '2030-01-01T00:00:00Z' },
        seven_day: { utilization: 75, resets_at: '2030-01-07T00:00:00Z' } };
    } else if (body.auth_index === 'antigravity-fixture') {
      if (body.url !== 'https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary'
          || body.method !== 'POST' || JSON.parse(body.data).project !== 'project-fixture') return send(400, { error: 'invalid Antigravity quota request' });
      quota = { groups: [{ displayName: 'Gemini Pro', buckets: [
        { bucketId: 'session', window: '5h', remainingFraction: 0.6, resetTime: '2030-01-01T00:00:00Z' },
      ] }] };
    } else return send(200, { status_code: 401, body: 'private-provider-detail' });
    return send(200, { status_code: 200, header: { 'Content-Type': ['application/json'] }, body: JSON.stringify(quota) });
  }
  send(501, { error: 'Endpoint outside the quota-reading contract' });
}).listen(Number(process.env.PORT || 48318), '127.0.0.1');
