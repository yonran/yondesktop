# MCP gateway: manual setup

This covers the gateway only; for the whole computer, start with [new-mac.md](../new-mac.md).

`mcp-gateway.nix` installs the programs, their config and the LaunchAgents. The steps below are the
parts Nix can't do. `$ID` is `tunnelId` in `home.nix`.

**Run the gateway on one Mac at a time.** With the same tunnel key on two, Cloudflare can send a
request to either. It is on in the `aarch64` config and off in `work`. On any other Mac that uses
`aarch64`, set `local.mcpGateway.enable = false`. Apple Silicon only: `packages/agentgateway.nix` has
no Intel build, and the pinned nixpkgs no longer supports Intel Macs at all.

## Moving to a new Mac

Cloudflare and Gemini point at the hostname, not at a computer, so they should need no changes.

1. On the old Mac, set `enable = false` and activate, so its tunnel stops.
2. Activate home-manager on the new Mac. Until step 3, `cloudflared` fails and restarts; that is expected.
3. Put the tunnel key in `~/.cloudflared/$ID.json`. It is a secret: never commit it. Either copy the
   file from the old Mac, or fetch it:

   ```sh
   cloudflared tunnel login        # opens a browser; choose yonathan.org
   cloudflared tunnel token --cred-file ~/.cloudflared/$ID.json $ID
   chmod 600 ~/.cloudflared/$ID.json
   rm ~/.cloudflared/cert.pem      # account-wide key, not needed to run the tunnel
   ```
4. Install Claude Code and sign in with the claude.ai account that owns the Docs. The proxy reads
   that login from the Keychain and never renews it, so if Docs calls fail with a login error, use
   Claude Code once. If macOS asks about Keychain access, allow it.
5. Set up OpenMessage, only needed for `exposeMessages`: see [new-mac.md](../new-mac.md#3-log-in).
6. Restart both agents and check:

   ```sh
   for a in mcp-gateway mcp-gateway-tunnel; do
     launchctl kickstart -k gui/$(id -u)/org.nix-community.home.$a
   done
   curl -s -o /dev/null -w '%{http_code}\n' -d '{}' https://mcp.yonathan.org/mcp   # 401: up, and asks for a login
   ```
7. In Gemini, open Connectors → Claude Docs, reconnect if asked, and ask it to list your docs.

The Mac must be awake and logged in: these are LaunchAgents, because the Keychain needs a login session.
Logs are in `~/.local/share/mcp-gateway/`; `docs-api/requests.jsonl` there contains document text.

## Setting up Cloudflare and Gemini from nothing

Needed only if these were deleted, or for another hostname or account.

1. **Tunnel:** `cloudflared tunnel login`, `cloudflared tunnel create mcp-gateway`, then
   `cloudflared tunnel route dns mcp-gateway HOSTNAME`. Put the printed ID in `tunnelId`.
2. **Worker route:** `*.yonathan.org/*` belongs to the blog's Worker and catches signed-in requests. Add
   the route `https://HOSTNAME/*` with no Worker.
3. **Access:** in Zero Trust, add a self-hosted application for the whole hostname with one policy
   that allows only your email. Put its AUD tag in `accessAudience` and the team name in `accessTeam`.
4. **Managed OAuth:** turn it on for that application. Turn off localhost, loopback and device
   clients. Allow one redirect URI: the `https://oauth-redirect.googleusercontent.com/r/…` address of
   your Gemini connector.
5. **Gemini's client:** Gemini's automatic registration sends several redirect URIs, which Access
   refuses. Register one by hand: POST this to
   `https://TEAM.cloudflareaccess.com/cdn-cgi/access/oauth/registration`:

   ```json
   {"client_name": "Gemini web", "redirect_uris": ["THE ONE URI"],
    "grant_types": ["authorization_code", "refresh_token"], "response_types": ["code"],
    "token_endpoint_auth_method": "client_secret_post"}
   ```

   The reply holds the client ID and secret. The secret goes only into Gemini.
6. **Gemini:** Connectors → add a custom connector with `https://HOSTNAME/mcp`, the client ID and the
   secret. Allow / Always ask is set there for each tool, not here.

## Other clients

`agy` runs the Docs proxy directly, without the gateway. Its entry is in
`~/.gemini/config/mcp_config.json`, which Nix doesn't manage: it needs a clone of
https://github.com/yonran/claude-docs-mcp in `~/repos`.
