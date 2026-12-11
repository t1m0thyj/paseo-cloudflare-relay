/**
 * Self-hosted Paseo relay: Cloudflare Worker entry point.
 *
 * The relay itself is Paseo's own Cloudflare adapter (@getpaseo/relay/cloudflare,
 * Apache-2.0), used unmodified. This wrapper adds one optional guard: when
 * ALLOWED_SERVER_IDS is set, only those daemon server IDs may open relay sessions.
 */
import upstreamWorker, { RelayDurableObject } from "@getpaseo/relay/cloudflare";

export { RelayDurableObject };

type UpstreamEnv = Parameters<typeof upstreamWorker.fetch>[1];

interface Env extends UpstreamEnv {
  /** Comma- or whitespace-separated daemon server IDs (contents of ~/.paseo/server-id). */
  ALLOWED_SERVER_IDS?: string;
}

function parseAllowlist(raw: string | undefined): Set<string> | null {
  const ids = (raw ?? "")
    .split(/[\s,]+/)
    .map((id) => id.trim())
    .filter(Boolean);
  return ids.length > 0 ? new Set(ids) : null;
}

export default {
  async fetch(request: Request, env: Env): Promise<Response> {
    const allowlist = parseAllowlist(env.ALLOWED_SERVER_IDS);
    if (allowlist) {
      const url = new URL(request.url);
      if (url.pathname === "/ws") {
        const serverId = url.searchParams.get("serverId");
        if (!serverId || !allowlist.has(serverId)) {
          return new Response("Forbidden", { status: 403 });
        }
      }
    }
    // Never forward to Paseo's hosted relay: this Worker is the relay.
    return upstreamWorker.fetch(request, { ...env, PASEO_RELAY_UPSTREAM: undefined });
  },
};
