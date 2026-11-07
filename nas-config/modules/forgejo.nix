# forgejo.nix — self-hosted git forge at https://git.yonathan.org
#
# Purpose: source of truth for family repos (first user: noel-site, the
# noelsirivansanti.com website), with Forgejo Actions CI deploying to
# Cloudflare Workers on push. Sveltia CMS (served on the website at /admin)
# talks to Forgejo's API from the browser as its git backend, which is why
# CORS is enabled for the site origin below.
#
# Data lives on the root SSD (/var/lib/forgejo), NOT on ZFS. It was on
# /firstpool/family/forgejo until 2026-08-02, moved because it was the *sole*
# writer to firstpool and was keeping the HDD mirror from ever spinning down:
# Forgejo's SQLite WAL is touched every few seconds while the service is up,
# which dirties a ZFS txg every 5s forever. Measured 2026-08-02 -- a 90s
# snapshot diff of firstpool/family had exactly two entries, data/forgejo.db-wal
# and data/forgejo.db-shm, and with forgejo stopped the pool went to literally
# zero write ops and ndirty=0 on every txg.
#
# The cost of moving is that zfs-backup-module no longer covers this data as a
# side effect of snapshotting firstpool/family. The forgejo-dump timer below
# replaces that: a daily `forgejo dump` written *into* /firstpool/family, which
# is snapshotted and replicated to backuppool as before. That is one brief
# spin-up per day rather than a permanent one.
#
# Note /var/lib/forgejo is on the small root SSD (nvme0n1p2, ~46G, and already
# fairly full) -- same constraint the runner-cache-prune timer at the bottom of
# this file exists for. 67MB as of the move; watch it if repos grow.
#
# ---------------------------------------------------------------------------
# MANUAL (non-declarative) setup — everything done by hand on 2026-07-05/06.
# Redo these if the state dir or /etc/secrets is ever lost. The forgejo CLI
# needs the env vars shown or it reads the wrong config:
#   BIN=$(systemctl cat forgejo | grep ExecStart= | sed 's/ExecStart=//; s/ .*//')
#   FJ() { sudo -u forgejo env GITEA_WORK_DIR=/var/lib/forgejo \
#          GITEA_CUSTOM=/var/lib/forgejo/custom "$BIN" "$@"; }
#
# 1. State dir (before first start; the module's bootstrap fails without it):
#      sudo mkdir -p /var/lib/forgejo/custom/conf
#      sudo chown -R forgejo:forgejo /var/lib/forgejo
#      sudo chmod 750 /var/lib/forgejo
# 2. Admin user (registration is disabled, so users are created here):
#      FJ admin user create --admin --username yonran --email yonathan@gmail.com --random-password
#    (initial random password was changed after first login)
# 3. Actions runner registration token (the gitea-runner-nas service reads it):
#      FJ actions generate-runner-token
#      echo "TOKEN=<token>" | sudo tee /etc/secrets/forgejo-runner-token
#      sudo chmod 600 /etc/secrets/forgejo-runner-token
#      sudo systemctl restart gitea-runner-nas
# 4. Public DNS record git.yonathan.org CNAME home.yonathan.org: created
#    imperatively in the yonathan.org Cloudflare zone (grey-cloud) with the
#    caddy DNS-01 token from /etc/secrets/cloudflare_token.cred. The NAS
#    itself doesn't need it (networking.hosts below), but browsers/runner do.
#
# Per-repo setup (Sveltia OAuth app, Actions secrets, repo creation) is
# documented in each repo — see noel-site's Readme.md.
# ---------------------------------------------------------------------------
{ config, lib, pkgs, ... }:

{
  services.forgejo = {
    enable = true;
    # sqlite is plenty for a couple of users; avoids running postgres for this
    database.type = "sqlite3";
    # Root SSD, deliberately not ZFS -- see the header. Backed up by the
    # forgejo-dump timer below rather than by living inside firstpool/family.
    stateDir = "/var/lib/forgejo";
    lfs.enable = true;
    settings = {
      server = {
        DOMAIN = "git.yonathan.org";
        ROOT_URL = "https://git.yonathan.org/";
        # Only listens on a unix socket in its RuntimeDirectory (/run/forgejo,
        # already created 0755 by the upstream unit) -- fronted by
        # forgejo-proxy (systemd-socket-proxyd, below), which lazily starts
        # this service on first connection and stops it after --exit-idle-time
        # of no open connections. No TCP port at all, so there's nothing to
        # collide with (cf. the grafana/immich 3001 collision).
        # UNIX_SOCKET_PERMISSION defaults to 666 so caddy can connect; that is
        # no more exposed than the previous 127.0.0.1:3030, which was likewise
        # reachable by any local user.
        PROTOCOL = "http+unix";
        HTTP_ADDR = "/run/forgejo/forgejo.sock";
        # No git-over-ssh: the box's sshd is for admin only; git goes over HTTPS
        DISABLE_SSH = true;
        LANDING_PAGE = "explore";
      };
      service = {
        DISABLE_REGISTRATION = true; # accounts are created by the admin only
      };
      # SSO via the self-hosted Pocket ID OIDC IdP. The auth *source* itself
      # (client id/secret, discovery URL) is stored in Forgejo's DB and added
      # in the admin UI (Site Administration -> Identity & access ->
      # Authentication sources, name "pocket-id" so the callback is
      # /user/oauth2/pocket-id/callback). Only the login *behaviour* is
      # declarative here: link a first OIDC login to the existing local
      # account with the same (verified) email instead of prompting for a
      # password. New-account creation stays admin-only (registration
      # disabled above; auto-registration left at its default of off).
      oauth2_client = {
        ACCOUNT_LINKING = "auto";
        USERNAME = "preferred_username";
      };
      actions = {
        ENABLED = true;
        # where uses: actions/checkout@v4 etc. resolve from
        DEFAULT_ACTIONS_URL = "https://code.forgejo.org";
      };
      # Scheduled workflows (`on: schedule:`) are evaluated by this cron task.
      # Its due times are *persisted* in action_schedule_spec.next, and the
      # query is `next <= now` (models/actions/schedule_spec_list.go), so a
      # Forgejo that was asleep past a due time doesn't miss it -- the overdue
      # spec is picked up on the next wake and coalesced into a single run
      # (rather than replayed once per missed occurrence). Upstream defaults
      # RUN_AT_START to false, which would mean waiting up to a minute after
      # each wake; run it immediately instead so the wake-up poke below
      # (or any git push) services pending schedules right away.
      "cron.start_schedule_tasks".RUN_AT_START = true;
      session.COOKIE_SECURE = true;
      # Sveltia CMS runs in the browser on the website origin and calls the
      # Forgejo API cross-origin; without CORS headers those calls are blocked.
      cors = {
        ENABLED = true;
        ALLOW_DOMAIN = "https://www.noelsirivansanti.com,https://noel-site.yonran.workers.dev";
        METHODS = "GET,HEAD,POST,PUT,PATCH,DELETE,OPTIONS";
        HEADERS = "Content-Type,User-Agent,Authorization";
      };
      # Sane defaults for a private family forge
      repository.DEFAULT_PRIVATE = "private";
      other.SHOW_FOOTER_VERSION = false;
    };
  };

  # The box resolves its own forge hostname locally (via Caddy on 443 with the
  # wildcard cert), so the Actions runner and local git work even though the
  # public DNS record lives in Cloudflare (managed by cloudflare-tofu).
  networking.hosts."127.0.0.1" = [ "git.yonathan.org" ];

  # No firstpool-family.mount coupling any more: as of the 2026-08-02 move the
  # state dir is on the root SSD, so Forgejo is independent of the HDD pool and
  # can serve while the disks stay spun down. (Immich still has that coupling;
  # its library really is on firstpool.) Only forgejo-dump below touches ZFS.
  systemd.services.forgejo = {
    # Don't autostart at boot -- forgejo-proxy pulls this in on the first
    # connection. BindsTo (rather than PartOf/Requires) is what makes the
    # proxy exiting on idle also stop Forgejo. Deliberately no `after` here
    # pointing back at forgejo-proxy -- that would be a start-order cycle.
    wantedBy = lib.mkForce [ ];
    bindsTo = [ "forgejo-proxy.service" ];
  };

  # Public-facing socket for Forgejo. A unix socket, not a TCP port -- Caddy is
  # the only client, so SocketGroup=caddy lets it connect without making this
  # world-writable. systemd owns this socket independently of the service, so
  # connections that arrive while Forgejo is down are queued in the kernel and
  # served once it has started, rather than refused.
  systemd.sockets.forgejo-proxy = {
    description = "Forgejo proxy socket (wakes Forgejo on connection)";
    wantedBy = [ "sockets.target" ];
    listenStreams = [ "/run/forgejo-proxy.sock" ];
    socketConfig = {
      SocketMode = "0660";
      SocketGroup = "caddy";
    };
  };

  # The proxy: forwards to Forgejo's real unix socket, starting Forgejo first
  # if it isn't already running, and cleanly exiting itself after 10 minutes
  # with zero open connections (which stops Forgejo via the BindsTo above).
  # connections-max is the type's max rather than the default 256, so the cap
  # is never an artificial limit.
  # NOTE: the 10 minutes is also the budget for a CI job to finish -- a push
  # resets the idle clock, but the runner's own traffic deliberately does not
  # (see the caddy split in configuration.nix). Jobs here run ~30s, so there's
  # ample headroom; revisit if CI ever gets long.
  systemd.services.forgejo-proxy = {
    description = "Forgejo socket proxy with idle shutdown";
    requires = [ "forgejo.service" ];
    after = [ "forgejo.service" ];
    serviceConfig = {
      ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --exit-idle-time=600 --connections-max=4294967295 ${config.services.forgejo.settings.server.HTTP_ADDR}";
    };
  };

  # Forgejo Actions runner: executes CI workflows (e.g. noel-site build +
  # `wrangler deploy` to Cloudflare Workers). Runs jobs directly on the host
  # (label native:host) instead of docker — jobs then use the hostPackages
  # below. The runner registers itself using the token in
  # /etc/secrets/forgejo-runner-token (see setup steps in the header);
  # until that file exists the runner service simply fails and retries,
  # without affecting Forgejo itself.
  services.gitea-actions-runner = {
    package = pkgs.forgejo-runner;
    instances.nas = {
      enable = true;
      name = "nas-host";
      url = "https://git.yonathan.org";
      tokenFile = "/etc/secrets/forgejo-runner-token";
      labels = [ "native:host" ];
      hostPackages = with pkgs; [
        bash
        coreutils
        curl
        gawk
        git
        gnused
        gnutar
        gzip
        nodejs_24 # astro build + npx wrangler deploy
        wget
      ];
    };
  };
  # The runner's lifecycle is tied to Forgejo's: it exists only while Forgejo
  # is up, and is torn down with it. This is load-bearing, not tidiness. The
  # runner holds a *permanently open* connection to Forgejo (it long-polls
  # FetchTask), so if it ran independently it would keep forgejo-proxy's
  # connection count above zero forever and --exit-idle-time would never fire
  # -- Forgejo could never sleep. Binding it here means the only thing that can
  # wake Forgejo is real traffic (a push, the web UI, or the poke timer below).
  # Forgejo is Type=notify, so `after` here means the runner starts only once
  # Forgejo is actually accepting connections.
  systemd.services.gitea-runner-nas = {
    bindsTo = [ "forgejo.service" ];
    after = [ "forgejo.service" ];
    wantedBy = lib.mkForce [ "forgejo.service" ];
    # The module defaults to DynamicUser, whose state lives under
    # /var/lib/private (0700 root). npm/node resolve that realpath and then
    # fail with EACCES executing downloaded tool binaries (e.g. esbuild)
    # from the job workspace. Use a real system user instead.
    serviceConfig = {
      DynamicUser = lib.mkForce false;
      User = lib.mkForce "forgejo-runner";
      Group = lib.mkForce "forgejo-runner";
    };
  };
  users.users.forgejo-runner = {
    isSystemUser = true;
    group = "forgejo-runner";
    home = "/var/lib/gitea-runner";
  };
  users.groups.forgejo-runner = { };

  # Wake Forgejo periodically so scheduled workflows (`on: schedule:`) get
  # serviced even with no organic traffic. Overdue schedules are never lost
  # (their due time is persisted; see the cron.start_schedule_tasks comment
  # above), so this timer's period is simply the worst-case *lateness* of a
  # scheduled run, not a correctness requirement.
  #
  # Poking the proxy socket -- rather than `systemctl start forgejo` -- is
  # deliberate: it goes through the same path as real traffic, so it also
  # resets the idle clock, giving any run it triggers a full window to finish.
  #
  # Cost: each poke keeps Forgejo resident for --exit-idle-time (10min). Daily
  # rather than hourly because there are currently *zero* scheduled workflows
  # configured, so hourly was spending a ~1/6 duty cycle on nothing. If a
  # workflow with `on: schedule:` is ever added, shorten this: the period is
  # the worst-case lateness that workflow will see.
  systemd.services.forgejo-schedule-poke = {
    description = "Wake Forgejo so due scheduled workflows are dispatched";
    serviceConfig = {
      Type = "oneshot";
      # -f so an unhealthy Forgejo fails the unit visibly rather than silently
      # "succeeding" on an error page.
      ExecStart = "${pkgs.curl}/bin/curl -fsS --max-time 60 --unix-socket /run/forgejo-proxy.sock -H 'Host: git.yonathan.org' http://localhost/api/healthz";
    };
  };
  systemd.timers.forgejo-schedule-poke = {
    description = "Daily wake-up so Forgejo dispatches due scheduled workflows";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "5m";
    };
  };

  # Backup. Since the 2026-08-02 move to /var/lib/forgejo (see header), this
  # data is no longer swept up by zfs-backup-module's firstpool/family
  # snapshots, so it needs an explicit path back onto ZFS. `forgejo dump` is
  # the supported mechanism and produces one zip containing the database,
  # repositories, custom/ and data/ -- restoring from it does not depend on
  # this Nix config being intact.
  #
  # It writes into /firstpool/family, so the dump *is* covered by the existing
  # snapshot + replication to backuppool with no changes there. That is the
  # only thing in this module that touches the HDD pool now: one ~70MB write a
  # day, i.e. a single brief spin-up, instead of a WAL churning every 5s.
  #
  # Deliberately does NOT require forgejo.service. `forgejo dump` reads the
  # database and repos directly, so it works with the service asleep -- making
  # it depend on a running Forgejo would wake it nightly for no reason and
  # reset the proxy's idle clock.
  systemd.services.forgejo-dump = {
    description = "Daily forgejo dump onto ZFS (replaces the old stateDir-on-ZFS backup)";
    # The dump target is on firstpool; don't run at all if the pool is absent
    # (a failed unit here would otherwise just be noise during a pool outage).
    unitConfig.RequiresMountsFor = "/firstpool/family";
    serviceConfig = {
      Type = "oneshot";
      User = "forgejo";
      Group = "forgejo";
      # /firstpool/family is owned by yonran, so the forgejo user can't create its
      # own directory there; "+" runs this step as root. Not a tmpfiles rule: at boot
      # the encrypted dataset is still locked, so that would create the directory
      # under the bare mountpoint. The mountpoint check also keeps a dump from
      # landing there if RequiresMountsFor has no mount unit to wait on.
      ExecStartPre = "+${pkgs.writeShellScript "forgejo-dump-prepare" ''
        set -eu
        ${pkgs.util-linux}/bin/mountpoint -q /firstpool/family
        ${pkgs.coreutils}/bin/install -d -o forgejo -g forgejo -m 0750 /firstpool/family/forgejo-backup
      ''}";
      # forgejo dump unpacks into a temp dir first; keep that off the nearly
      # full root SSD and out of /tmp's tmpfs (the zip is ~70MB but grows
      # with the repos).
      PrivateTmp = false;
    };
    environment = {
      GITEA_WORK_DIR = config.services.forgejo.stateDir;
      GITEA_CUSTOM = "${config.services.forgejo.stateDir}/custom";
    };
    script = ''
      set -euo pipefail
      dest=/firstpool/family/forgejo-backup
      mkdir -p "$dest/tmp"
      ${config.services.forgejo.package}/bin/forgejo dump \
        --type zip \
        --tempdir "$dest/tmp" \
        --file "$dest/forgejo-dump-$(date +%Y%m%d).zip"
      # Keep a fortnight. Dumps are self-contained, and ZFS snapshots on
      # firstpool/family already provide the longer history behind these.
      ${pkgs.findutils}/bin/find "$dest" -maxdepth 1 -name 'forgejo-dump-*.zip' \
        -mtime +14 -delete
      rm -rf "$dest/tmp"
    '';
  };
  systemd.timers.forgejo-dump = {
    description = "Daily Forgejo dump to ZFS";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "daily";
      Persistent = true;
      RandomizedDelaySec = "30m";
    };
  };

  # Keep the runner's disk use bounded — it lives on the small root SSD
  # (nvme0n1p2, ~46G). Two things accumulate:
  #   - per-run `act` checkout dirs under .cache/act/<hash> (the runner never
  #     cleans these), and
  #   - saved actions/cache entries under .cache/actcache (immutable; a new one
  #     is kept whenever the workflow's cache key changes).
  # The workflow keys (npm on lockfile, astro on image content) already avoid
  # a new entry per push; this timer evicts the stale tail so it can't fill /.
  systemd.services.forgejo-runner-cache-prune = {
    description = "Prune Forgejo runner working dirs and actions cache to bound SSD use";
    serviceConfig = {
      Type = "oneshot";
      User = "forgejo-runner";
      Group = "forgejo-runner";
    };
    script = ''
      set -u
      base=/var/lib/gitea-runner/nas/.cache
      # Remove per-run act working dirs older than 2 days (regenerated per run).
      if [ -d "$base/act" ]; then
        ${pkgs.findutils}/bin/find "$base/act" -mindepth 1 -maxdepth 1 -type d \
          -mtime +2 -exec rm -rf {} + || true
      fi
      # Hard cap the actions/cache store at ~800MB; if over, clear it (the next
      # build just re-populates it). Cheap insurance against the immutable tail.
      if [ -d "$base/actcache" ]; then
        sz=$(${pkgs.coreutils}/bin/du -sm "$base/actcache" | ${pkgs.coreutils}/bin/cut -f1)
        if [ "''${sz:-0}" -gt 800 ]; then rm -rf "$base/actcache"/*; fi
      fi
    '';
  };
  # Run hourly. Not because the checkout dirs need it (they grow slowly and
  # self-limit to the 2-day window), but because the 800MB size cap is only a
  # real bound if it's checked often — the runner's cache server has no built-in
  # eviction, so a weekly check could let the store sit oversized for days on a
  # nearly-full SSD. The check is a trivial `du`, so hourly costs nothing.
  systemd.timers.forgejo-runner-cache-prune = {
    description = "Hourly size-cap check + prune of Forgejo runner cache/working dirs";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "hourly";
      Persistent = true;
      RandomizedDelaySec = "5m";
    };
  };
}
