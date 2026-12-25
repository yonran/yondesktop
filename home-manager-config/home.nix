# This is a home-manager config.
# home.nix is typically located at ~/.config/nixpkgs/home.nix
# https://nix-community.github.io/home-manager/index.html#ch-usage
# but with flakes we do
#   nix build --no-link .#homeConfigurations.x86_64.activationPackage
#   "$(nix path-info .#homeConfigurations.x86_64.activationPackage)"/activate
# or simply:
#   home-manager switch --flake '.#x86_64'
{ config, pkgs, lib, isWork ? false, ... }:

let
  # Flakes can't see who is running them, and getEnv is "" there, so this is
  # yonran unless you activate with --impure, which uses the current user.
  username = let user = builtins.getEnv "USER"; in if user == "" then "yonran" else user;

  # OpenMessage: local-first Google Messages (SMS/RCS) bridge + MCP server, so
  # Claude can search/read/send texts. Runs as a per-user LaunchAgent (below) so
  # it has login-keychain access — `serve`'s reconnect watchdog renews the Google
  # account cookies natively from the local Chrome profile when they expire. That
  # renewal reads Chrome's "Chrome Safe Storage" key from the login keychain
  # in-process (internal/googlecookies/secret_darwin.go, via the Security
  # framework — NOT by shelling out to /usr/bin/security), so the keychain ACL
  # grant is scoped to this binary rather than the general-purpose `security`
  # tool. That keychain access is why this is a LaunchAgent, not a LaunchDaemon.
  #
  # Built from a personal fork: yonran/openmessage branch
  # rebase/google-receive-2026-12 (upstream MaxGhenis 3ee8c02 + the patches
  # below), against yonran/gmessages rebase/receive-reliability-2026-12
  # (MaxGhenis/gmessages v0.2611-openmessage e9eecc3 = mautrix v26.11, which
  # includes mautrix#166's nested-ID fallback for the empty conversation/message
  # IDs Google started sending ~2026-11-23, + the patches below). Upstream now does its
  # own 401 self-heal, cookie persistence and in-process keychain read; the
  # fork adds (4)-(6). Upstream alone stalled receive on 2026-10-12 (12 days
  # until a restart) and on 2026-10-28 delivered only on reconnects (2-13 min
  # late) until a send re-asserted the session. History: (1) route 401s
  # through the auth-expired path; (2) the in-process keychain read above;
  # (3) persist the session on cookie rotation (CookiesUpdated) so the daemon
  # can own a dedicated Chrome profile's cookie chain (see
  # OPENMESSAGE_CHROME_PROFILE below) instead of fighting the live profile over
  # rotations; (4) an idle read-deadline on the ReceiveMessages long-poll: the
  # stream can go silently deaf (no data, no heartbeat, no error — half-open
  # connection) and libgm's foreground read loop had NO deadline, so reader.Read
  # blocked forever. Healthy heartbeat is ~10s (measured); no frame within 30s →
  # close+reconnect. Tune via OPENMESSAGE_RECEIVE_IDLE_SECS. (5) re-assert the
  # active session (GET_UPDATES on the EXISTING session id — silent, unlike
  # SetActiveSession's ResetSessionID which fires the phone's "Device pairing"
  # notification) after every long-poll reopen: Google stops fanning inbound out
  # to a session whose stream reconnected without a fresh activity assertion —
  # the reopened poll stays healthy (HTTP 200, heartbeats) but delivers nothing.
  # The real web client re-asserts on every tab hidden→visible transition
  # (labnotebook runs J–Q, 2026-07-15). (6) SkipDittoPings
  # (OPENMESSAGE_NO_PINGS below): send NO periodic NOTIFY_DITTO_ACTIVITY at
  # all — its isActive flag has no good value for a headless bridge (true
  # re-suppresses the phone's ring/vibration every minute — measured, run S
  # era user report; false revokes stream fan-out — run K); a real
  # backgrounded tab sends neither and gets BOTH stream delivery and a ringing
  # phone (runs J+L). Liveness falls to the idle read-deadline. Retired
  # accordingly: OPENMESSAGE_INACTIVE (code path remains, env-disabled) and
  # OPENMESSAGE_RECONCILE_SECS (dropped in the rebase: upstream now reconciles
  # on every listen recovery). Root-caused/validated in openmessage
  # docs/receive-reliability-labnotebook.md; web-client protocol in gmessages
  # docs/CAPTURED_FINDINGS.md. Dead ends left in the fork but OFF:
  # OPENMESSAGE_PASSIVE (skip presence) and UseModernReceive (PullMessages is a
  # keep-alive heartbeat stream, not a receive path).
  # Upstream: https://github.com/maxghenis/openmessage
  openmessage = pkgs.buildGoModule {
    pname = "openmessage";
    version = "0-unstable-2026-12-07";
    src = pkgs.fetchFromGitHub {
      owner = "yonran";
      repo = "openmessage";
      rev = "9e57910dbe76db7b1b0602ebc377d03033f0919d";
      hash = "sha256-M1xd1+r2N7z6mZZq/6GduJ8xF02C8jPnNCvJ2Jw36gM=";
    };
    vendorHash = "sha256-lc47XEajNg0ADDEYuKF62YKMU6SkXU3wIdU6JTd6gGg=";
    # main.go at repo root. CGO is on (default) for the Security-framework
    # keychain read in secret_darwin.go; the Apple SDK in stdenv resolves
    # -framework Security with no extra buildInputs. sqlite stays pure-Go (modernc).
    subPackages = [ "." ];
    doCheck = false;
    meta.mainProgram = "openmessage";
  };

  # TweetHoarder + archive helper scripts, pinned to yonran's fork.
  tweethoarder = pkgs.callPackage ../packages/tweethoarder.nix {
    version = "0-unstable-2026-10-14";
    src = pkgs.fetchFromGitHub {
      owner = "yonran";
      repo = "tweethoarder";
      rev = "476377c3a8fca251d9432a68d9d95b1e77f3a446";
      hash = "sha256-e7PNzYvCOBT6x1ZPIDH2D7rRc6SmdtVbXpGC1Ktgaaw=";
    };
  };
in {
  imports = [ ./mcp-gateway.nix ];

  # Lets Gemini web use Claude Docs and OpenMessage (including sending) over MCP. These are identifiers,
  # not secrets; the tunnel key stays in ~/.cloudflared.
  local.mcpGateway = lib.mkIf (!isWork) {
    enable = true;
    hostname = "mcp.yonathan.org";
    accessTeam = "cold-smoke-1b97";
    accessAudience = "4bad6081baca694be37bce6284e01e0af5002410649599ef1df5e821e677175c";
    email = "yonathan@gmail.com";
    tunnelId = "5d8c3c7d-2c28-4a5c-8256-e1ad4cadd804";
    exposeMessages = true;
  };

  # Home Manager needs a bit of information about you and the
  # paths it should manage.
  home.username = username;
  home.homeDirectory = "/Users/${username}";

  # This value determines the Home Manager release that your
  # configuration is compatible with. This helps avoid breakage
  # when a new Home Manager release introduces backwards
  # incompatible changes.
  #
  # You can update Home Manager without changing this value. See
  # the Home Manager release notes for a list of state version
  # changes in each release.
  home.stateVersion = "22.05";

  # Let Home Manager install and manage itself.
  # programs.home-manager.enable = true;

  programs.atuin = {
    enable = true;
    enableZshIntegration = true;
    settings = {
      enter_accept = true;
      search.filters = [ "session" "directory" "global" ];
    };
  };

  home.packages = [
    pkgs.python3
    pkgs.uv
    pkgs.git
    pkgs.ripgrep
    # pkgs.ripgrep-all
    pkgs.fd
    pkgs.tmux
    pkgs.jq
    pkgs.gh
    pkgs.nodejs_24
    pkgs.go
    pkgs.nixfmt
    pkgs.podman
    pkgs.podman-compose
    pkgs.uv
    (pkgs.rust-bin.stable.latest.default.override {
      extensions = [ "rust-src" ];
      targets = [ "x86_64-unknown-linux-gnu" "wasm32-unknown-unknown" ];
    })
    pkgs.wasm-pack
    pkgs.xcbuild
    pkgs.apple-sdk_14
    pkgs.clang
    # for getting the sha256 of fetchFromGitHub
    pkgs.nix-prefetch-github
    pkgs.llama-cpp
  ] ++ lib.optionals (!isWork) [
    # `openmessage` CLI (pair / read / thread / send) alongside the LaunchAgent.
    openmessage
    # `tweethoarder` + `tweethoarder-*` archive scripts alongside the LaunchAgent.
    tweethoarder
  ];

  nixpkgs.config.allowUnfreePredicate = pkg: builtins.elem (lib.getName pkg) [
    "ssm-session-manager-plugin"
  ];

  programs.vim = {
    enable = true;
    plugins = with pkgs.vimPlugins; [ ];
    #settings = { ignorecase = true; };
    extraConfig = ''
      " set mouse=a
      " https://stackoverflow.com/a/57918829/471341
      " set clipboard=unnamed
    '';
  };


  # TEMPORARY: allow awscli which does not work otherwise
  # nixpkgs.config.allowBroken = true;
  nixpkgs.config.packageOverrides = {
    # https://nixos.org/guides/nix-pills/nixpkgs-overriding-packages.html#idm140737319621760
    # However, the value pkgs.emacs in nixpkgs.config.packageOverrides
    # refers to the original rather than overridden instance,
    # to prevent an infinite recursion
    # https://nixos.org/manual/nixos/stable/index.html#sec-customising-packages
  };

  home.sessionVariables = {
    # expose rust-src to fix vscode rust-analyzer error
    # rust-analyzer failed to load workspace: Failed to find sysroot for Cargo.toml file /Users/yonran/arena/mysql-proxy/Cargo.toml. Is rust-src installed?: can't load standard library from sysroot /nix/store/ml6i1rd72qdc66vnvpadqn3yxrz7isbl-rustc-1.64.0 (discovered via `rustc --print sysroot`) try installing the Rust source the same way you installed rustc
    # https://discourse.nixos.org/t/rust-src-not-found-and-other-misadventures-of-developing-rust-on-nixos/11570/6
    # RUST_SRC_PATH="${pkgs.rust-src}/lib/rustlib/src/rust/library/";
  };

  programs.direnv = {
    enable = true;

    # Add eval "$(direnv hook zsh)" to bash and zsh configs
    enableBashIntegration = true;
    enableZshIntegration = true;

    # install nix-direnv integrated into direnv to make use_nix faster and to add to gc roots
    # https://github.com/nix-community/nix-direnv
    nix-direnv.enable = true;
  };

  programs.git.enable = true;
  # configure ~/.config/git/config
  # (does not touch ~/.gitconfig, which is read later and can override these values)
  programs.git.ignores = [
    # direnv layout dir used for isolated GOPATH, python venv, nix flake
    # https://github.com/direnv/direnv/blob/v2.32.2/stdlib.sh#L113-L122
    ".direnv/"
    ".vscode/"
    ".terrafirma/"
    ".terraform/"
    "terraform.tfstate.*.backup"
    "terraform.tfstate"
    "terraform.tfstate.d/"
    ".pytype/"
    ".metals/" # scala IDE files
    ".DS_Store"

    # most of the time I don't want to check in nix files
    ".envrc"
    "shell.nix"

    # Ignore claude code local settings .claude/*.local.* (but gitignore does not support multiple *)
    # https://code.claude.com/docs/en/settings
    "**/.claude/*.local.json"
    "**/.claude/*.local.md"
    # Boris Cherny suggestion: put worktrees in .claude https://x.com/bcherny/status/2017742743125299476
    "**/.claude/worktrees/"
    # my own random notes
    "*.local.md"
  ];
  programs.git.settings = {
    user.email = "yonathan@gmail.com";
    user.name = "Yonathan Randolph";
    rebase.autosquash = true;
    # Reject malformed/suspicious objects from remotes (catches a real but
    # rare class of supply-chain attack, and surfaces repo corruption early).
    #
    # When it fires, the error names the specific check, e.g.:
    #   error: object 5a3f...: zeroPaddedFilemode: contains zero-padded file modes
    #   fatal: fsck error in pack <hash>
    #
    # Common false positives are legacy data, not attacks:
    #   zeroPaddedFilemode   - old git wrote modes like "40000" instead of "040000"
    #                          (Linux kernel mirrors, old AOSP, pre-2010 repos)
    #   missingSpaceBeforeDate / badTimezone / missingEmail
    #                        - malformed commit metadata from old git versions
    #   nullSha1             - submodule pointer to 0000...0000
    #   missingTaggerEntry   - old tags without tagger field
    #
    # To handle a finding, downgrade the *specific* named check — never
    # disable fsckObjects wholesale. Three scopes, narrowest first:
    #   git -c fetch.fsck.zeroPaddedFilemode=warn clone <url>   # one-time
    #   git config fetch.fsck.zeroPaddedFilemode warn           # this repo
    #   # or in ~/.gitconfig:                                   # global
    #   #   [fetch "fsck"]
    #   #       zeroPaddedFilemode = warn
    # Values: error (default here), warn, ignore. Prefer `warn` over `ignore`.
    #
    # If receive.fsckObjects fires on push, *you* authored a malformed object
    # locally (usually via filter-branch / history rewrite). Investigate
    # before downgrading receive.fsck.<check>.
    transfer.fsckObjects = true;
    fetch.fsckObjects = true;
    receive.fsckObjects = true;
    # rewrite git urls to always use https;
    # save the GitHub credentials once in
    # git-credential-osxkeychain instead of having
    # another set of credentials in ~/.ssh
    url."https://github.com/".insteadOf = [
      "ssh://git@github.com/"
      # SCP-style form (e.g. `git@github.com:owner/repo.git`) is a separate
      # URL syntax from `ssh://git@github.com/...`, so it needs its own rule.
      "git@github.com:"
    ];
    # The nixpkgs darwin build of git ships a system gitconfig with
    # `credential.helper = osxkeychain`. credential.helper is multi-valued
    # and accumulates across system/global/local scopes, so without resetting
    # it osxkeychain still runs (and prompts the keychain) before gh is
    # consulted. An empty value clears any previously-collected helpers; the
    # per-host gh entries below then become the only helpers for github.com.
    #
    # To verify only gh is invoked (and not osxkeychain), feed a credential
    # query on stdin and watch the helper processes git spawns:
    #   printf 'protocol=https\nhost=github.com\n\n' | GIT_TRACE=1 git credential fill
    # Look for a `start_command` line naming `gh auth git-credential get`
    # and no `git-credential-osxkeychain` process. `git config --get-all
    # credential.helper` is NOT a valid check — it lists raw values from
    # every scope and does not simulate the empty-value reset.
    credential.helper = "";
    # set up credential helper to use gh; equivalent to gh auth setup-git:
    credential."https://github.com".helper = "!${pkgs.gh}/bin/gh auth git-credential";
    credential."https://gist.github.com".helper = "!${pkgs.gh}/bin/gh auth git-credential";
  
    # forgejo key generated at https://git.yonathan.org/user/settings/applications/tokens/new
    credential."https://git.yonathan.org".helper = "osxkeychain";
  };

  programs.bash.enable = true;
  # ~/.bashrc
  programs.bash.bashrcExtra = ''
  '';
  programs.bash.shellAliases = {
    docker = "podman";
    "docker-compose" = "podman-compose";
  };
  programs.zsh.enable = true;
  # ~/.zshrc
  programs.zsh.initContent = ''
    # make meta-backspace and meta-arrow move only to hyphen or slash like bash
    # https://unix.stackexchange.com/a/258661/9342
    autoload -U select-word-style
    select-word-style bash

    # xcbuild's xcrun doesn't follow symlinks in DEVELOPER_DIR,
    # so we must pass the realpath of ~/.nix-profile which contains
    # Platforms/ and Toolchains/ from pkgs.apple-sdk_14
    export DEVELOPER_DIR=$(realpath ~/.nix-profile)
  '';
  programs.zsh.shellAliases = {
    docker = "podman";
    "docker-compose" = "podman-compose";
  };
  programs.zsh.oh-my-zsh.enable = true;
  programs.zsh.oh-my-zsh.extraConfig = ''
  '';

  launchd.enable = true;


  # Create Grafana configuration directory and file
  # Skipped on the work laptop (isWork=true via the `work` flake output).
  xdg.configFile."grafana/grafana.ini" = lib.mkIf (!isWork) {
    text = ''
      [server]
      http_port = 3000
      http_addr = ::1

      # [security]
      # admin_user = admin
      # admin_password = $ADMIN_PASSWORD

      [paths]
      data = ${config.xdg.dataHome}/grafana/data
      logs = ${config.xdg.dataHome}/grafana/logs
      plugins = ${config.xdg.dataHome}/grafana/plugins
    '';
  };

  # LaunchAgent for macOS startup
  launchd.agents.grafana = lib.mkIf (!isWork) {
    enable = true;
    config = {
      ProgramArguments = [
        "${pkgs.grafana}/bin/grafana"
        "server"
        "-homepath" "${pkgs.grafana}/share/grafana"
        "-config" "${config.xdg.configHome}/grafana/grafana.ini"
      ];
      EnvironmentVariables = {
      };
      KeepAlive = true;
      RunAtLoad = true;
      # avoid warning
      # “Background Items Added” “"grafana" is an item that can run in the background. You can manage this in Login Items Settings.”
      ProcessType = "Background";

      StandardOutPath = "${config.xdg.dataHome}/grafana/logs/stdout.log";
      StandardErrorPath = "${config.xdg.dataHome}/grafana/logs/stderr.log";
    };
  };

  # Ensure the OpenMessage log dir exists before launchd opens the log files
  # (launchd won't create intermediate dirs for StandardOutPath). The SQLite DB
  # + session.json live in the same ~/.local/share/openmessage dir, created by
  # `serve` itself; home-manager only manages this .keep, not those.
  xdg.dataFile."openmessage/logs/.keep" = lib.mkIf (!isWork) { text = ""; };

  # OpenMessage bridge + MCP server. Bound to loopback — Claude runs on this same
  # laptop and connects at http://127.0.0.1:7007/mcp, so no network exposure at
  # all. `serve` keeps a long-poll to the phone and writes messages to SQLite; it
  # natively refreshes Google cookies from Chrome when they expire (see note by
  # the package definition above). One-time pairing is already done (session.json).
  launchd.agents.openmessage = lib.mkIf (!isWork) {
    enable = true;
    config = {
      ProgramArguments = [ "${openmessage}/bin/openmessage" "serve" ];
      EnvironmentVariables = {
        OPENMESSAGES_HOST = "127.0.0.1";
        OPENMESSAGES_PORT = "7007";
        OPENMESSAGES_DATA_DIR = "${config.xdg.dataHome}/openmessage";
        # Debug level so the next receive stall is diagnosable. At the default
        # InfoLevel the two things that matter are both invisible: clean
        # long-poll reopens + "Re-asserted active session" (libgm logs both at
        # Debug, so an INFO log shows only reopens that ended in a TCP error —
        # this produced a false "no reopen in 17h" reading on 2026-08-02), and
        # "Ignoring duplicate update", the path by which an already-acked
        # inbound event is silently discarded. Revert to unset once the next
        # stall has been captured; stderr.log grows much faster at this level.
        OPENMESSAGES_LOG_LEVEL = "debug";
        # Investigated dead end (does NOT restore phone notifications; see the
        # package-definition comment and docs/notification-suppression-
        # investigation.md). Left OFF. Setting "1" makes the session passive
        # (no active-presence assertion) but weakens liveness for no benefit.
        OPENMESSAGE_PASSIVE = "0";
        # Backgrounded-tab replica (labnotebook runs J–R, 2026-07-15/16):
        # NO periodic ditto pings — isActive=true pings re-suppress the
        # phone's ring/vibration every minute, isActive=false pings revoke
        # stream fan-out; a real backgrounded tab sends neither and gets BOTH
        # stream delivery and a ringing phone. SetActiveSession-on-connect and
        # reassert-on-reopen still run; liveness = the 30s idle read-deadline.
        # Fallback if this regresses: NO_PINGS=0 + INACTIVE=1 +
        # RECONCILE_SECS=120 (phone rings; receive via 120s reconcile pull).
        OPENMESSAGE_NO_PINGS = "1";
        OPENMESSAGE_INACTIVE = "0";
        OPENMESSAGE_RECONCILE_SECS = "0";
        # Read Google cookies from a dedicated Chrome profile ("openmessage",
        # signed into yonathan@gmail.com, otherwise never opened) instead of the
        # live Default profile. Google session cookies are a rotation CHAIN:
        # every logged-in google.com request re-issues SIDCC-family values and
        # invalidates superseded ones. Sharing Default's chain meant Chrome
        # always held the newest link and the daemon's copy died ~18 min later
        # (401 SESSION_COOKIE_INVALID -> reconnect -> new session -> "Device
        # pairing" notification on the phone, every 20 min). With an idle
        # profile the daemon is the chain's sole owner: libgm applies Set-Cookie
        # rotations and persists them to session.json on CookiesUpdated, so the
        # session survives indefinitely and restarts resume the live chain.
        # Chrome numbers profiles in creation order: check this on a new Mac.
        OPENMESSAGE_CHROME_PROFILE = "${config.home.homeDirectory}/Library/Application Support/Google/Chrome/Profile 2";
      };
      KeepAlive = true;
      RunAtLoad = true;
      # Avoids the "openmessage is an item that can run in the background" login-items warning.
      ProcessType = "Background";
      StandardOutPath = "${config.xdg.dataHome}/openmessage/logs/stdout.log";
      StandardErrorPath = "${config.xdg.dataHome}/openmessage/logs/stderr.log";
    };
  };

  # Nightly one-way backup of working files to the NAS (yonnas).
  # --delete is safe because the NAS dataset has daily ZFS snapshots
  # (plus nightly replication to backuppool), which provide the history.
  # Uses /usr/bin/ssh (not pkgs.openssh) for macOS keychain integration.
  # If the Mac is asleep at 02:30, launchd runs the job on next wake.
  launchd.agents.nas-backup = lib.mkIf (!isWork) {
    enable = true;
    config = {
      ProgramArguments = [
        "${pkgs.writeShellScript "nas-backup" ''
          set -euo pipefail
          echo "nas-backup starting $(date)"
          # Working files + AI-CLI configs and session history (.claude/.codex/.gemini).
          # Credentials are excluded so auth tokens don't leave this machine;
          # caches and transient state are excluded as rebuildable.
          ${pkgs.rsync}/bin/rsync -a --delete \
            -e "/usr/bin/ssh -o BatchMode=yes" \
            --exclude node_modules/ \
            --exclude target/ \
            --exclude .venv/ \
            --exclude venv/ \
            --exclude __pycache__/ \
            --exclude DerivedData/ \
            --exclude '.claude/.credentials.json' \
            --exclude '.claude/cache/' \
            --exclude '.claude/paste-cache/' \
            --exclude '.claude/session-env/' \
            --exclude '.claude/shell-snapshots/' \
            --exclude '.claude/telemetry/' \
            --exclude '.claude/debug/' \
            --exclude '.claude/daemon/' \
            --exclude '.claude/.cc-writes/' \
            --exclude '.claude/chrome/' \
            --exclude '.codex/auth.json' \
            --exclude '.codex/cache/' \
            --exclude '.codex/tmp/' \
            --exclude '.codex/log/' \
            --exclude '*.sqlite-shm' \
            --exclude '*.sqlite-wal' \
            --exclude '.gemini/oauth_creds.json' \
            "$HOME/repos" "$HOME/Documents" \
            "$HOME/.claude" "$HOME/.codex" "$HOME/.gemini" \
            "$HOME/twitter-archive" \
            yonran@home.yonathan.org:/firstpool/family/yonran/macbook/
          echo "nas-backup completed $(date)"
        ''}"
      ];
      StartCalendarInterval = [ { Hour = 2; Minute = 30; } ];
      ProcessType = "Background";
      StandardOutPath = "${config.xdg.dataHome}/nas-backup/stdout.log";
      StandardErrorPath = "${config.xdg.dataHome}/nas-backup/stderr.log";
    };
  };

  # Nightly incremental Twitter/X archive sync: likes/bookmarks/tweets → thread
  # context → X Article bodies → media → offline viewer (~/twitter-archive).
  # Auth: the X session cookies in their own Keychain items (service
  # "tweethoarder"; config.toml has cookie_sources = ["keychain"]), read
  # without a prompt. When the sync fails with 401/403, run
  # `tweethoarder save-cookies --from chrome` at the computer (click Allow).
  # DB: ~/.local/share/tweethoarder/tweethoarder.db. Ends by snapshotting the DB
  # into ~/twitter-archive, which nas-backup (02:30) copies to the NAS.
  # Steps keep going on failure (e.g. a TweetDetail rate-limit stall shouldn't
  # block the media download / viewer rebuild); any failure exits 1 and posts
  # a macOS notification naming the failed steps and the run's log file.
  xdg.dataFile."tweethoarder/.keep" = lib.mkIf (!isWork) { text = ""; };
  launchd.agents.tweethoarder-sync = lib.mkIf (!isWork) {
    enable = true;
    config = {
      ProgramArguments = [
        "${pkgs.writeShellScript "tweethoarder-sync" ''
          set -uo pipefail
          # One log per run (kept 90 days) besides launchd's sync-*.log; /today
          # reviews these weekly.
          logdir="${config.xdg.dataHome}/tweethoarder/runs"
          mkdir -p "$logdir"
          log="$logdir/$(date +%Y-%m-%dT%H%M%S).log"
          exec > >(tee -a "$log") 2>&1
          find "$logdir" -name '*.log' -mtime +90 -delete
          failed=""
          step() {
            name=$1; shift
            echo "== $name: $* ($(date))"
            "$@" || { echo "!! failed ($?): $name"; failed="$failed $name"; }
          }
          bin=${tweethoarder}/bin
          step sync $bin/tweethoarder sync --likes --bookmarks --tweets --reposts --replies
          step conversations $bin/tweethoarder-fetch-conversations has_parent tweet reply bookmark
          step articles $bin/tweethoarder-fetch-articles like bookmark
          step media $bin/tweethoarder-download-media
          step viewer $bin/tweethoarder-build-archive
          # Consistent DB snapshot (tmp + mv = atomic) so nas-backup never
          # copies a half-written live DB.
          db="${config.xdg.dataHome}/tweethoarder/tweethoarder.db"
          snap="$HOME/twitter-archive/tweethoarder.db"
          step snapshot ${pkgs.sqlite}/bin/sqlite3 "$db" ".backup '$snap.tmp'"
          step snapshot-mv mv -f "$snap.tmp" "$snap"
          if [ -n "$failed" ]; then
            echo "== done FAILED:$failed ($(date))"
            /usr/bin/osascript \
              -e 'on run argv' \
              -e 'display notification (item 1 of argv) with title "tweethoarder-sync failed"' \
              -e 'end run' \
              "Failed:$failed. Log: $log"
            exit 1
          fi
          echo "== done ok ($(date))"
        ''}"
      ];
      StartCalendarInterval = [ { Hour = 2; Minute = 0; } ];
      ProcessType = "Background";
      StandardOutPath = "${config.xdg.dataHome}/tweethoarder/sync-stdout.log";
      StandardErrorPath = "${config.xdg.dataHome}/tweethoarder/sync-stderr.log";
    };
  };


  # MacOS Preferences
  # defaults read -globalDomain InitialKeyRepeat
  # Control Panel minimum InitialKeyRepeat is 15 (about 250ms; each unit is about 1/60 s).
  # I prefer shorter, but below about 200ms WebKit (Safari, WKWebView apps) stops scrolling
  # when you hold Space/PageDown/PageUp: the first press's 200ms scroll animation is still
  # running when the first key repeat arrives and cancels the continuous scroll.
  # https://bugs.webkit.org/show_bug.cgi?id=325797
  # 13 is about 217ms, the smallest value above that threshold (10 = 167ms and 12 = 200ms
  # stall or are borderline). Not yet tested on this machine. Applies only after logging out
  # and back in. Revisit if that bug is fixed: 10 was the previous value.
  targets.darwin.defaults.NSGlobalDomain.InitialKeyRepeat = 13;
  # Control Panel minimum KeyRepeat is 2
  targets.darwin.defaults.NSGlobalDomain.KeyRepeat = 2;
  targets.darwin.defaults.NSGlobalDomain.AppleShowScrollBars = "Always";
  # IMPORTANT: home-manager's `targets.darwin.defaults.<key>` writes to the
  # `defaults` domain literally named <key>. There are NO shortcuts — keys
  # like `trackpad`, `dock`, `finder`, `screencapture` create bogus domains
  # (e.g. `defaults read trackpad`) and do NOT touch the real `com.apple.*`
  # prefs. Always use the full domain name as a quoted attribute key.
  # Verify with: defaults read com.apple.<domain> <key>
  #
  # Built-in trackpad (defaults read com.apple.AppleMultitouchTrackpad)
  targets.darwin.defaults."com.apple.AppleMultitouchTrackpad" = {
    Clicking = true;
    TrackpadThreeFingerDrag = true;
    # macOS auto-disables conflicting three-finger gestures when three-finger
    # drag is on; pin them so they don't drift if drag is ever toggled off/on.
    TrackpadThreeFingerTapGesture = 0;
    TrackpadThreeFingerHorizSwipeGesture = 0;
    TrackpadThreeFingerVertSwipeGesture = 0;
  };
  # Magic Trackpad (Bluetooth) — separate domain from the built-in trackpad.
  targets.darwin.defaults."com.apple.driver.AppleBluetoothMultitouch.trackpad" = {
    Clicking = true;
    TrackpadThreeFingerDrag = true;
    TrackpadThreeFingerTapGesture = 0;
    TrackpadThreeFingerHorizSwipeGesture = 0;
    TrackpadThreeFingerVertSwipeGesture = 0;
  };
  # defaults read com.apple.screencapture disable-shadow
  targets.darwin.defaults."com.apple.screencapture".disable-shadow = true;

  # to refresh finder settings, killall Finder https://macos-defaults.com/finder/appleshowallextensions.html
  # defaults read com.apple.finder AppleShowAllFiles
  targets.darwin.defaults."com.apple.finder".AppleShowAllFiles = true;
  targets.darwin.defaults."com.apple.finder".ShowStatusBar = true;
  targets.darwin.defaults."com.apple.finder".AppleShowAllExtensions = true;

  # to refresh clock, killall SystemUIServer https://macos-defaults.com/menubar/flashdateseparators.html
  targets.darwin.defaults."com.apple.menuextra.clock".ShowSeconds = true;
  # to refresh, killall Dock https://macos-defaults.com/dock/orientation.html
  targets.darwin.defaults."com.apple.dock".orientation = "right";
  targets.darwin.currentHostDefaults."com.apple.controlcenter".BatteryShowPercentage = true;

  # Workaround for SSH StrictModes rejecting symlinks owned by root
  # https://github.com/nix-community/home-manager/issues/3090#issuecomment-3341948190
  # by GaspardCulis
  home.file.".ssh/authorized_keys_source" = {
    text = ''
      ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDDqxHb38PL4CRl7bbYqeQ1ekXRX45iNo9/Ocsel5ar5AH31Va0fD2iBBtV22I/tHcIv4PrGX2vbTiumeG/oTLjThcQFZkqXthFnbDYeJ8+3fdeM9LcRcbt2G1vZmn+9hOSHNWAvfufpEgahHiZjJKOTIkKvhcNOGwsGh4CX+CZ7Vp3xq+tAaHTggczpJOzEPzfH/sBgXWA9+4v7eA+Kgw0Qu+Tkm2jZZjhyRD+PKie2UbodqZpI11rmCGFbS41ftA+kpcdy1QkS/Fa76uLSsW/3ejaKCcmVQKIZlOSJFWS48GEqr+SbWP1RA9FWiR9BpfOpE6S8oRylYzrZBOlEnKn pixel 6 phone
      # 2026 work Macbook Pro
      ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIC2ADlEL1SlpFiZsfrhm76K8h3wnVFgXX9D+pAeDfq38 yonran@Yonathans-MacBook-Pro.lan
    '';
    onChange = ''
      cat ~/.ssh/authorized_keys_source > ~/.ssh/authorized_keys
      rm ~/.ssh/authorized_keys_source
      chmod 600 ~/.ssh/authorized_keys
    '';
    force = true;
  };

  # npm configuration
  home.file.".npmrc".text = ''
    ignore-scripts=true
    # npm i -g should go to here instead of into /nix
    prefix=${config.home.homeDirectory}/.npm-global
  '';

  # yarn berry configuration
  home.file.".yarnrc.yml".text = ''
    enableScripts: false
  '';

  # pip configuration: refuse to install outside a virtualenv
  # (uv handles global tool installs; system pip should never touch site-packages)
  #
  # only-binary = :all: refuses source distributions, so a malicious package's
  # setup.py / pyproject.toml build hook cannot execute on `pip install`.
  # Wheels are pre-built and just unpacked, so no arbitrary code runs at install.
  #
  # Override when a package has no wheel (rare; common for git installs,
  # editable installs, niche packages):
  #   pip install --only-binary=:none: somepkg          # disable for one command
  #   pip install --no-binary=somepkg somepkg           # allow source for one package
  #   PIP_ONLY_BINARY=:none: pip install ...            # disable for a shell
  # Note: --no-binary alone does NOT override only-binary=:all:; you must use
  # --only-binary=:none: to actually empty the "binary-only" set.
  xdg.configFile."pip/pip.conf".text = ''
    [global]
    require-virtualenv = true
    only-binary = :all:
  '';

  home.sessionPath = [
    "${config.home.homeDirectory}/.npm-global/bin"
    "${config.home.homeDirectory}/.npm/bin"
    # claude code installs bin files here
    "${config.home.homeDirectory}/.local/bin"
  ];
}
