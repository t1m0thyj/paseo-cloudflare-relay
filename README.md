# paseo-cloudflare-relay

Use the [Paseo](https://paseo.sh) phone app to run Claude Code or Codex on a server behind a
firewall, through **your own** relay on a free Cloudflare Worker.

The server and your phone both make **outbound** connections to the Worker, which forwards
traffic between them. Nothing on the server listens to the internet, and the traffic is
end-to-end encrypted between the Paseo daemon and the app, so the relay can't read it.

> Unofficial. Not affiliated with Paseo. The relay is Paseo's own Cloudflare relay
> ([`@getpaseo/relay`](https://www.npmjs.com/package/@getpaseo/relay), Apache-2.0), used
> unmodified; this repo adds deployment config, an optional allowlist, and a server setup script.

```
  Phone (Paseo app)                Cloudflare Worker                 Server (behind firewall)
 ┌──────────────────┐   wss://   ┌──────────────────────┐   wss://   ┌──────────────────────────┐
 │ Paseo iOS/Android│ ─────────▶ │ paseo-relay          │ ◀───────── │ Paseo daemon (your user) │
 │                  │            │ Durable Object per   │  outbound  │  └─ Claude Code / Codex  │
 └──────────────────┘            │ daemon, forwards     │    only    │     in your repos        │
                                 │ encrypted frames     │            └──────────────────────────┘
                                 └──────────────────────┘
```

## Contents

- [What's in this repo](#whats-in-this-repo)
- [Before you start](#before-you-start)
- [1. Deploy the relay Worker](#1-deploy-the-relay-worker)
- [2. Set up the server](#2-set-up-the-server)
- [3. Pair your phone](#3-pair-your-phone)
- [4. Lock the relay to your daemon](#4-lock-the-relay-to-your-daemon)
- [5. Work from your phone](#5-work-from-your-phone)
- [setup.sh reference](#setupsh-reference)
- [Updating](#updating)
- [Troubleshooting](#troubleshooting)
- [Security notes](#security-notes)
- [Cloudflare free tier](#cloudflare-free-tier)

## What's in this repo

| Path | What it is |
|---|---|
| [`worker/`](worker/) | The Cloudflare Worker. [`src/index.ts`](worker/src/index.ts) is a ~40-line wrapper around `@getpaseo/relay/cloudflare` that adds the optional `ALLOWED_SERVER_IDS` allowlist. |
| [`server/setup.sh`](server/setup.sh) | Server-side setup: installs Paseo for a non-root user, detects Claude Code and Codex, points the daemon at your relay, installs a systemd service, and prints the pairing QR code. |

## Before you start

- **A Cloudflare account** (the free plan is enough) and Node.js 22+ on the machine you deploy from.
- **A Linux server** with systemd (Ubuntu, Debian, RHEL and similar), `curl`, and `git`. It needs
  outbound HTTPS to your Worker and to the npm registry, and to your agent's API (for Claude Code:
  Anthropic, or Google Vertex AI if you use Claude through GCP).
- **The Paseo app** on your phone (iOS or Android).
- **At least one agent account:** a Claude plan that includes Claude Code, Claude via Vertex AI,
  or an OpenAI/Codex account.
- **Permission.** If the server belongs to your employer, check with IT before tunnelling out of
  their network. That's on you, not on this repo.

## 1. Deploy the relay Worker

On your laptop:

```bash
git clone https://github.com/t1m0thyj/paseo-cloudflare-relay.git
cd paseo-cloudflare-relay/worker
npm install
npx wrangler login
npm run deploy
```

Wrangler prints the Worker's URL, for example `https://paseo-relay.<your-subdomain>.workers.dev`.
(If it's your first Worker, the Cloudflare dashboard asks you to pick a `workers.dev` subdomain first.)

Check it:

```bash
curl https://paseo-relay.<your-subdomain>.workers.dev/health    # {"status":"ok"}
```

**Custom domain.** If your network blocks `*.workers.dev`, add a domain you control to Cloudflare,
then in [`worker/wrangler.toml`](worker/wrangler.toml) uncomment the `routes` line with your
hostname and deploy again.

## 2. Set up the server

Get `server/setup.sh` onto the server. It's the only file the server needs. Any of these works:

```bash
git clone https://github.com/t1m0thyj/paseo-cloudflare-relay.git            # if the server can reach GitHub
curl -fsSLO https://raw.githubusercontent.com/t1m0thyj/paseo-cloudflare-relay/main/server/setup.sh
gcloud compute scp server/setup.sh <vm-name>:~                           # copy from your laptop
```

The script refuses to run as root, because Claude Code won't run as root, and an agent
running as root can change anything on the machine. Which path you take depends on whether you
have a normal user account.

### A. You have a normal user account

```bash
bash setup.sh install --relay paseo-relay.<your-subdomain>.workers.dev
```

Useful options (all are listed in the [reference](#setupsh-reference)):

```bash
  --install-node                 # install Node.js 22 with nvm if it's missing or too old
  --install-agents claude,codex  # install agent CLIs that are missing
  --proxy http://proxy:3128      # if outbound traffic must go through a proxy
  --ca-cert /path/to/corp-ca.pem # if your network inspects TLS
```

Installing the systemd service needs root once. If your user can use `sudo`, the script does it
for you. Otherwise it stops and prints one command for root to run, followed by `setup.sh pair`.

### B. Root is the only user on the server

As root, create a user for Paseo. `--migrate-root-state` moves an existing root Paseo setup
(and its phone pairing) across, and disables a root-owned `paseo.service`:

```bash
bash setup.sh create-user dev --migrate-root-state
```

This also installs a root-owned copy of the script at `/opt/paseo-relay/server/setup.sh`, which
the new user can run but not change. Then:

```bash
# Move repos out of /root, which the new user can't read
mv /root/my-repo /home/dev/ && chown -R dev: /home/dev/my-repo

su - dev
/opt/paseo-relay/server/setup.sh install --relay paseo-relay.<your-subdomain>.workers.dev \
    --install-node --install-agents claude
claude          # sign in once (skip if you use Vertex AI or an API key)
exit

# Back as root: install and start the service
/opt/paseo-relay/server/setup.sh install-service dev

# Pair
su - dev -c '/opt/paseo-relay/server/setup.sh pair'
```

From here on, run Paseo commands as `dev` (for example `su - dev -c 'paseo daemon status'`).
Running `paseo` as root starts a separate, empty daemon under root.

### What `install` does

1. **Checks the relay:** HTTPS to `/health` and a WebSocket upgrade, and warns if the TLS
   certificate looks like it's been replaced by a proxy.
2. **Checks Node.js 22.16+**, installing it with nvm if you passed `--install-node`. If npm's
   global folder needs root, it uses `~/.local` instead.
3. **Installs or updates the Paseo CLI** (`@getpaseo/cli`), version 0.7.0 or newer, the first
   Apache-2.0 release.
4. **Detects Claude Code and Codex**, installing them with `--install-agents`, and enables each one
   it finds in Paseo. It warns if it can't find a saved sign-in.
5. **Points the daemon at your relay:** `daemon.relay.endpoint`, `useTls`, and `enabled` in
   `~/.paseo/config.json`.
6. **Writes the service environment** to `~/.config/paseo-relay/paseo.env` (mode 600): PATH, plus
   any proxy, CA, Vertex, or API-key variables set in your shell.
7. **Installs and starts the service** `paseo-<user>.service`, which runs `paseo daemon run` as
   your user. Without sudo, it hands this step to root.
8. **Shows Paseo's diagnostic for each agent**, then prints the pairing QR code.

It's safe to re-run. Each run also updates Paseo to the latest version.

## 3. Pair your phone

`setup.sh install` (or `setup.sh pair`) prints a QR code and a link ending in `#offer=…`.

1. In the Paseo app, tap **Add host**, then **Scan QR code**. If you can't scan the terminal,
   copy the link and use **Paste pairing link** instead.
2. On the **Connect to this host?** screen, check that **Relay** shows your Worker, not
   `relay.paseo.sh`, then tap **Connect**.

Treat the pairing link like a password. Anyone who has it can connect, unless you also set a
daemon password with `paseo daemon set-password`.

## 4. Lock the relay to your daemon

Without this, any Paseo daemon that knows your Worker's URL can use it, and your free quota.
Traffic stays encrypted either way. `setup.sh pair` prints your daemon's ID (`~/.paseo/server-id`).
On your laptop:

```bash
cd worker
npx wrangler secret put ALLOWED_SERVER_IDS     # paste the srv_… ID; comma-separate several
```

Relay connections for any other ID now get `403`. `/health` stays open. To remove the lock:
`npx wrangler secret delete ALLOWED_SERVER_IDS`.

## 5. Work from your phone

1. **Add a project:** in the sidebar, tap **Add project** and pick a repo folder on the server,
   or run `paseo project create` inside the repo on the server.
2. **Create a workspace:** tap **New workspace**. For **Isolation**, choose **Project directory**
   to work in your checkout, or **New worktree** to give each task its own branch.
3. **Pick what to launch:** under **What to launch**, choose **Chat**, then pick **Claude** or
   **Codex** and a model. **Chat** is Paseo's touch-friendly interface with tap-to-approve and
   diffs. The **Terminal → Claude** entry opens the plain CLI in a terminal instead.
4. **Choose a mode.** For Claude: **Plan Mode** (read only), **Always Ask**, **Accept File
   Edits** (a good default on a phone), **Auto mode**, or **Bypass**. Avoid Bypass on shared or
   work machines.

Sessions keep running when you close the app. Approve permission requests in the app, or on
the server with `paseo permit ls` and `paseo permit allow <id>`.

## setup.sh reference

```
setup.sh [command] [options]

As your normal user:
  install            Full setup (default). Safe to re-run; also updates Paseo.
  check              Test that this machine can reach the relay.
  pair               Print the pairing QR code and link.
  status             Daemon, relay settings, service, and agent diagnostics.

As root:
  create-user NAME   Create a non-root user and install /opt/paseo-relay/server/setup.sh.
  install-service NAME
                     Install and start paseo-NAME.service (after 'install' as NAME).

Options:
  --relay HOST[:PORT]       Relay host; port defaults to 443. Remembered after the first run.
  --install-node            Install Node.js 22 with nvm if missing or too old.
  --install-agents LIST     claude, codex, or all.
  --proxy URL               HTTP(S) proxy for outbound traffic.
  --ca-cert PATH            Extra CA certificate (PEM) for TLS-inspecting networks.
  --no-service              Use 'paseo daemon start' instead of systemd (no restart on reboot).
  --migrate-root-state      With create-user: move root's ~/.paseo and disable root's paseo.service.
```

**Files it writes** (all under the user running Paseo):

| File | Contents |
|---|---|
| `~/.paseo/config.json` | Paseo's config. The script sets the relay settings and `agents.providers.<agent>.enabled`. |
| `~/.config/paseo-relay/settings` | Remembered `--relay`, `--proxy`, and `--ca-cert` values. |
| `~/.config/paseo-relay/paseo.env` | The service environment. Regenerated on every `install`. |
| `~/.config/paseo-relay/paseo.local.env` | Your own additions, such as `CLAUDE_CODE_USE_VERTEX=1`. Never overwritten. |
| `/etc/systemd/system/paseo-<user>.service` | Written by `install-service`, as root. |

After editing either env file, restart as root: `systemctl restart paseo-<user>`.

## Updating

- **Paseo on the server:** re-run `setup.sh install`.
- **The relay:** bump `@getpaseo/relay` in [`worker/package.json`](worker/package.json), then
  run `npm install`, `npm run typecheck`, and `npm run deploy`. Before deploying, check
  [Paseo's relay `wrangler.toml`](https://github.com/getpaseo/paseo/blob/main/packages/relay/wrangler.toml)
  for new bindings or migrations. Paseo's own hosted relay now forwards to their Elixir relay, so
  this Cloudflare adapter may lag behind protocol changes. After updating either side, pair once
  to confirm everything still works.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `check` can't reach `/health` | The network blocks the host. Use a custom domain, or `--proxy`. |
| `check` warns about the certificate issuer | Your network inspects TLS. Re-run with `--ca-cert /path/to/corp-ca.pem`. |
| WebSocket upgrade fails but HTTPS works | A proxy is blocking WebSockets. Ask IT to allow your relay host. |
| The app's confirmation screen shows `relay.paseo.sh` | The daemon didn't pick up the config. Check `setup.sh status`, restart the service, and pair again. |
| `--dangerously-skip-permissions cannot be used with root/sudo` | The daemon is running as root. Use [path B](#b-root-is-the-only-user-on-the-server). |
| **Claude**/**Codex** is missing in the app | Run `setup.sh status`. The agent's folder must be on the service's PATH: re-run `install`, then restart the service. |
| An agent fails to sign in | Run `claude` or `codex login` as the Paseo user, then start a *new* session in the app. |
| The service won't start | `journalctl -u paseo-<user> -e` |
| The host shows as offline in the app | On the server: `setup.sh status`. On your laptop: `cd worker && npm run tail` while the phone connects. |

## Security notes

- **The relay can't read your traffic.** Each daemon–app pair runs a Noise handshake with
  ChaCha20-Poly1305, keyed from the QR code. The relay sees IP addresses, timing, message sizes,
  and session IDs.
- **Agents run as an unprivileged user.** The service sets `NoNewPrivileges=true`, so agents
  can't gain root through `sudo` or setuid programs. Don't give the Paseo user sudo.
- **Root never runs files the agents can edit.** `install-service` builds the unit from fixed
  values. The only user-controlled input is the env file, which affects only the unprivileged
  service. Run root commands from the root-owned `/opt/paseo-relay` copy; the script warns if
  its own file is writable by anyone but root.
- **No inbound ports.** The daemon still listens only on `127.0.0.1:6767`.

## Cloudflare free tier

The relay uses SQLite-backed Durable Objects with WebSocket hibernation. On the free plan you
get 100,000 Durable Object requests a day. Incoming WebSocket messages count as 1/20 of a
request, and outgoing messages and protocol pings are free, so that's roughly 2 million relayed
messages a day. That's plenty for one person.

## License

[Apache-2.0](LICENSE). The relay itself is
[`@getpaseo/relay`](https://github.com/getpaseo/paseo/tree/main/packages/relay), © Mohamed
Boudra, Apache-2.0. "Paseo" is the name of that project; this repo isn't affiliated with it.
