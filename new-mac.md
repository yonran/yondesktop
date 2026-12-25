# Setting up a new Mac

Nix installs the programs and their config. These are the steps it can't do: keys, logins and data.
Apple Silicon only; the pinned nixpkgs no longer supports Intel Macs. The guide was written from the
config and hasn't been tried from start to finish.

## 1. Install

1. **On the old Mac first,** if this one replaces it: turn off the MCP gateway
   ([why](home-manager-config/mcp-gateway.md)) and let `nas-backup` run a last time.
2. Install Nix with flakes enabled, then clone this repo to `~/repos/yondesktop`.
3. Activate the config:

   ```sh
   cd ~/repos/yondesktop/home-manager-config
   nix run home-manager/master -- switch --flake .#aarch64     # work laptop: .#work
   ```

   For a username other than `yonran`, add `--impure`, every time you activate. The NAS login in
   `nas-backup` stays `yonran`.
4. Create two log folders that Nix doesn't, or those services may not start:

   ```sh
   mkdir -p ~/.local/share/nas-backup ~/.local/share/grafana/logs
   ```
5. System settings are separate: follow the commands at the top of
   `nix-darwin-config/darwin-configuration.nix`.
6. Log out and back in for the keyboard settings.

The `work` config has none of the background services, so for it, do only the GitHub login below.

## 2. Restore data before turning on the backup

**`nas-backup` runs at 02:30 with `--delete`.** It makes the NAS copy match this Mac, so on a
half-restored Mac it removes files from the backup. (ZFS snapshots still have them.) It can't run until
this Mac has an SSH key that the server accepts, so restore first and add the key last.

1. Copy `repos`, `Documents`, `.claude`, `.codex`, `.gemini` and `twitter-archive` back from
   `/firstpool/family/yonran/macbook/` on the server. Logins aren't in the backup.
2. Copy `~/twitter-archive/tweethoarder.db` to `~/.local/share/tweethoarder/tweethoarder.db`.
3. OpenMessage's history is in `~/.local/share/openmessage`, which **`nas-backup` doesn't copy**. Copy it from
   the old Mac, with OpenMessage stopped on both.

To keep both Macs, give the new one its own folder in the `nas-backup` script in `home.nix`; otherwise
they overwrite each other's backup.

## 3. Log in

| For | Do this |
|---|---|
| GitHub | `gh auth login` |
| Claude Code, Codex, `agy` | Sign in to each. The MCP gateway also uses Claude Code's login |
| OpenMessage | See below |
| `tweethoarder-sync` | Sign in to X in Chrome, run `tweethoarder save-cookies --from chrome`, and click Allow. `~/.config/tweethoarder/config.toml` needs `cookie_sources = ["keychain"]`; Nix doesn't manage that file |
| MCP gateway for Gemini | Follow [mcp-gateway.md](home-manager-config/mcp-gateway.md): tunnel key and checks |
| `nas-backup`, last | Make a key with `ssh-keygen -t ed25519`, add the public half for `yonran` on the server, and run `ssh home.yonathan.org` once to accept its host key |

**OpenMessage**

1. In Chrome, make a separate profile, sign it in to the Google account used by Google Messages, and
   don't use it for anything else. Sharing your everyday profile causes repeated re-pairing.
2. Open `chrome://version` in that profile. If **Profile Path** doesn't end in `Profile 2`, change
   `OPENMESSAGE_CHROME_PROFILE` in `home.nix` and activate again.
3. Run `openmessage pair`. If macOS asks for access to "Chrome Safe Storage", allow it.

## 4. Check

```sh
launchctl list | grep org.nix-community.home     # second column: 0 is good
```

Each service's logs are in `~/.local/share/NAME/`.

Not managed by Nix: `~/.gemini/config/mcp_config.json` (MCP servers for `agy`), `~/.gitconfig`, and
Claude Code's own MCP servers and settings.
