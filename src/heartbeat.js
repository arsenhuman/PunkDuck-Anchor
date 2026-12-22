// Healthchecks.io heartbeat ("dead man's switch").
//
// After a run where EVERY selected database succeeded, we POST a short summary to the
// configured ping URL. After a run with failures we POST to <ping URL>/fail, and Healthchecks.io
// alerts at once. When the program cannot run at all (machine off, task removed), the pings stop
// and Healthchecks.io alerts after Period + Grace.
//
// The ping is best-effort: it never throws and never changes the backup result.

import { fmtBytes } from './format.js';

const MAX_BODY = 10_000; // Healthchecks.io stores up to 100 kB; keep it small

/**
 * Plain-text summary of a run. Contains no secrets: failed databases are only named, because SQL Server's
 * messages can contain login names and paths. The details are in the log on the machine.
 */
export function buildSummary(results, problem) {
  const ok = results.filter((r) => r.ok);
  const lines = [
    ...(problem ? [problem] : []),
    `${ok.length}/${results.length} OK`,
    ...results.filter((r) => !r.ok).map((r) => `FAILED  ${r.server}/${r.db}  (see the log on the machine)`),
    ...ok.map((r) => `${r.server}/${r.db}  ${r.name}  ${fmtBytes(r.bytes)}${r.retentionError ? '  (retention failed)' : ''}`),
  ];
  const text = lines.join('\n');
  return text.length > MAX_BODY ? text.slice(0, MAX_BODY - 15) + '\n…(truncated)' : text;
}

/** For logs: show only the host, the UUID in the path is effectively a secret. */
function safeTarget(url) {
  try {
    return new URL(url).host;
  } catch {
    return '(invalid url)';
  }
}

/** Healthchecks.io: <ping URL>/fail reports a failure. */
function failUrl(url) {
  const u = new URL(url);
  u.pathname = `${u.pathname.replace(/\/+$/, '')}/fail`;
  return u.href;
}

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

/**
 * Success ping, or a failure alert when `failed` > 0. `problem`: what stopped a run before any database was tried.
 * @returns {Promise<{sent: boolean, reason?: string}>}
 */
export async function sendHeartbeat({
  url,
  results,
  failed,
  problem,
  logger,
  fetchImpl = globalThis.fetch,
  timeoutMs = 10_000,
  attempts = 3,
  retryDelayMs = 2_000,
}) {
  if (!url) return { sent: false, reason: 'disabled' };
  const isFailure = failed > 0;
  if (!isFailure && !results?.length) {
    logger.warn('heartbeat not sent because no database was backed up');
    return { sent: false, reason: 'empty' };
  }

  const what = isFailure ? 'failure alert' : 'heartbeat';
  const pingUrl = isFailure ? failUrl(url) : url;
  const body = buildSummary(results ?? [], problem);
  const target = safeTarget(url);
  for (let attempt = 1; attempt <= attempts; attempt++) {
    try {
      const res = await fetchImpl(pingUrl, {
        method: 'POST',
        headers: { 'Content-Type': 'text/plain; charset=utf-8', 'User-Agent': 'backup-manager' },
        body,
        signal: AbortSignal.timeout(timeoutMs),
      });
      await Promise.resolve(res.body?.cancel?.()).catch(() => {}); // free the connection; we don't need the body
      if (res.ok) {
        logger.info(`${what} sent`, { target });
        return { sent: true };
      }
      if (res.status >= 400 && res.status < 500 && res.status !== 429) {
        // e.g. 404 = unknown check UUID: retrying will not help
        logger.warn(`${what} rejected; check HEALTHCHECK_URL`, { target, status: res.status });
        return { sent: false, reason: `http ${res.status}` };
      }
      logger.warn(`${what} attempt failed`, { target, attempt, status: res.status });
    } catch (err) {
      logger.warn(`${what} attempt failed`, { target, attempt, error: err?.name === 'TimeoutError' ? 'timeout' : err?.message });
    }
    if (attempt < attempts) await sleep(retryDelayMs * attempt);
  }
  logger.warn(isFailure ? 'failure alert could not be delivered' : 'heartbeat could not be delivered; backups themselves are unaffected', { target });
  return { sent: false, reason: 'unreachable' };
}
