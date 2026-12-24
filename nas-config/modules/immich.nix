# immich.nix — Option A (no pod), preserving your exact images, names, envs, health, ports
{ config, lib, pkgs, ... }:

let
  # Define variables from environment file
  UPLOAD_LOCATION = "/firstpool/family/immich/photos";
  # Curated photo tree (source of truth), mounted read-only into immich-server
  # as /external for use as an external library.
  EXTERNAL_PHOTOS = "/firstpool/family/photos";
  DB_DATA_LOCATION = "/firstpool/family/immich/postgres";
  IMMICH_VERSION = "v3.0.3";
  DB_PASSWORD = "postgres";
  DB_USERNAME = "postgres";
  DB_DATABASE_NAME = "immich";
  REDIS_HOSTNAME = "immich-redis";
  DB_HOSTNAME = "immich-database";
  # Loopback port the immich-server container actually publishes. Clients never
  # use it; immich-proxy owns the public 2283/3001 listeners and forwards here.
  INTERNAL_PORT = 12283;
  # How long immich-proxy waits with zero connections before tearing the stack
  # down. Also the length of the wake-up window the cron poke below relies on.
  IDLE_SECONDS = 600;
in

{
  # Deploy environment file for Immich
  environment.etc = {
    "immich/.env".text = ''
      UPLOAD_LOCATION=${UPLOAD_LOCATION}
      DB_DATA_LOCATION=${DB_DATA_LOCATION}
      IMMICH_VERSION=${IMMICH_VERSION}
      DB_PASSWORD=${DB_PASSWORD}
      IMMICH_HOST=0.0.0.0
      # `log`, not `debug`: debug added ~2700 lines/day (a healthcheck ping
      # every 31s plus per-request LoggingInterceptor lines) with nothing
      # reading them. Everything worth keeping -- the nightly LibraryService
      # and DatabaseBackupService runs, which are the only evidence the cron
      # poke worked -- logs at `log`.
      IMMICH_LOG_LEVEL=log
      IMMICH_HELMET_FILE=true
      DB_USERNAME=${DB_USERNAME}
      DB_DATABASE_NAME=${DB_DATABASE_NAME}
      DB_STORAGE_TYPE=HDD

      REDIS_HOSTNAME=${REDIS_HOSTNAME}
      DB_HOSTNAME=${DB_HOSTNAME}
    '';
  };
  virtualisation.podman = {
    enable = true;
    # Name-based container DNS so immich_server can reach immich_postgres / immich_redis
    defaultNetwork.settings.dns_enabled = true;
    # (left pruning/restart policies alone to match your current configs)
  };

  virtualisation.oci-containers = {
    backend = "podman";
    containers = {

      ########## Immich PostgreSQL Database ##########
      immich-database = {
        # exact image line from your .container
        image = "ghcr.io/immich-app/postgres:14-vectorchord0.4.3-pgvectors0.2.0@sha256:bcf63357191b76a916ae5eb93464d65c07511da41e3bf7a8416db519b40b1c23";

        environmentFiles = [ "/etc/immich/.env" ];

        # keep the same volume mapping token
        volumes = [
          "${DB_DATA_LOCATION}:/var/lib/postgresql/data"
          # postgres 14 needs to use a different pg_stats_tmp or else it will write to disk every 15s or so
          "/run/immich_pg_stat_tmp:/var/lib/postgresql/data/pg_stat_tmp"
        ];

        # shm-size in Quadlet -> Podman arg here
        extraOptions = [
          "--network=podman"
          "--shm-size=128m"
        ];

        # expose the db
        ports = [ "5432:5432/tcp" ];

        # systemd dependencies handled separately below
        dependsOn = [];
      };

      ########## Immich Redis (Valkey) ##########
      immich-redis = {
        image = "docker.io/valkey/valkey:9@sha256:3eeb09785cd61ec8e3be35f8804c8892080f3ca21934d628abc24ee4ed1698f6";

        # Immich queues its background jobs (metadata, thumbnails, …) in
        # valkey via BullMQ. Without persistence, any restart of this
        # container (deploy, reboot, health-kill) silently discards queued
        # jobs, leaving freshly uploaded assets without thumbnails forever.
        volumes = [ "immich-redis-data:/data" ];
        # Snapshot at most 60s of queue changes; also fsync an append-only
        # log every second so a crash loses at most ~1s of queued jobs.
        cmd = [ "valkey-server" "--save" "60" "1" "--appendonly" "yes" ];

        extraOptions = [
          "--network=podman"
          # healthcheck from your Quadlet:
          "--health-cmd=redis-cli ping || exit 1"
          "--health-interval=10s"
          "--health-timeout=5s"
          "--health-retries=3"
        ];

        # systemd dependencies handled separately below
        dependsOn = [];
      };

      ########## Immich Machine Learning ##########
      immich-machine-learning = {
        image = "ghcr.io/immich-app/immich-machine-learning:${IMMICH_VERSION}";
        # The EnvironmentFile in Service is used for variable substitution in the unit file and is passed to podman
        environmentFiles = [ "/etc/immich/.env" ];
        # The EnvironmentFile in Container is passed to the container
        environment = {
          IMMICH_HOST = "0.0.0.0";
          IMMICH_LOG_LEVEL = "log";
        };

        volumes = [
          # preserve your named volume -> container path
          "immich-model-cache:/cache"
        ];

        extraOptions = [
          "--network=podman"
          # HEALTHCHECK copied from https://github.com/immich-app/immich/blob/v1.137.3/machine-learning/Dockerfile
          # apparently (as of podman 5.2.3) you must provide HealthCmd even if HEALTHCHECK exists
          "--health-cmd=python3 healthcheck.py"
          "--health-interval=30s"
          "--health-timeout=20s"
          "--health-retries=5"
          # Startup healthcheck that waits for readiness, not --health-start-period
          # or a plain retried check. `podman healthcheck run` exits non-zero for
          # every failed run, whether regular or startup, and even inside the start
          # period. Each failure leaves a failed transient systemd unit (3+ per
          # wake) and makes any nixos-rebuild that sees one report failure. Looping
          # inside one run means it only exits non-zero on a real timeout. Observed
          # 2026-11-07 on podman 5.8.9: a plain startup check still failed 4-5 times
          # per start.
          "--health-startup-cmd=until python3 healthcheck.py; do sleep 3; done"
          "--health-startup-interval=10s"
          "--health-startup-timeout=300s"
          "--health-startup-retries=1"
          "--health-startup-success=1"
          # Kill the container if the healthcheck fails (e.g. the gunicorn worker
          # wedges during fork at a busy boot) so systemd's Restart=on-failure
          # brings it back, instead of leaving it unhealthy forever. Mirrors immich-server.
          "--health-on-failure=kill"
        ];

        # systemd dependencies handled separately below
        dependsOn = [];
      };

      ########## Immich Server ##########
      immich-server = {
        image = "ghcr.io/immich-app/immich-server:${IMMICH_VERSION}";
        # The EnvironmentFile in Service is used for variable substitution in the unit file and is passed to podman
        environmentFiles = [ "/etc/immich/.env" ];
        # The EnvironmentFile in Container is passed to the container

        volumes = [
          # preserved verbatim
          "${UPLOAD_LOCATION}:/data"
          "/etc/localtime:/etc/localtime:ro"
          # Curated photo tree as a read-only external library: Immich indexes
          # it in place but physically cannot modify or delete originals.
          # Register /external as an external-library import path in the admin UI.
          "${EXTERNAL_PHOTOS}:/external:ro"
        ];

        # Loopback-only, on a private port. The public 2283/3001 listeners now
        # belong to immich-proxy.socket (below), which starts this container on
        # the first connection and stops it once idle. Publishing 2283 here too
        # would collide with that socket.
        ports = [ "127.0.0.1:${toString INTERNAL_PORT}:2283/tcp" ];

        extraOptions = [
          "--network=podman"
          # the Dockerfile has HealthCmd but podman isn't using it
          # https://github.com/containers/podman/issues/18904
          "--health-cmd=immich-healthcheck"
          # add an action to kill the container instead of just doing nothing
          "--health-interval=30s"
          "--health-timeout=20s"
          "--health-retries=5"
          # See the machine-learning container for why the startup healthcheck
          # loops until ready.
          "--health-startup-cmd=until immich-healthcheck; do sleep 3; done"
          "--health-startup-interval=5s"
          "--health-startup-timeout=300s"
          "--health-startup-retries=1"
          "--health-startup-success=1"
          "--health-on-failure=kill"
        ];

        # In your Quadlet, you added explicit {Requires,After} on redis/db.
        # We mirror that ordering at the systemd layer here.
        dependsOn = [ "immich-database" "immich-redis" ];
      };
    };
  };

  # Optional: create the named volume used by ML (Podman will auto-create if missing;
  # NixOS doesn't need an explicit declaration for it).
  # If you prefer host paths instead, replace "immich-model-cache:/cache" with
  # "/var/lib/immich/model-cache:/cache" and add a tmpfiles rule.

  # Curated photo tree for the external library (owned by yonran, group-writable;
  # the container only ever sees it read-only via the :ro mount above).
  systemd.tmpfiles.rules = [
    "d ${EXTERNAL_PHOTOS} 0775 yonran users -"
  ];

  # immich-externalize: convert managed (uploaded) assets into external-library
  # assets by moving the file and updating the asset row in one transaction,
  # preserving albums/faces/descriptions/tags. Verifies SHA-1 against the DB
  # checksum before and after each move; snapshots + pg_dumps first.
  # Usage: sudo immich-externalize --library-id <uuid> plan.tsv [--execute --stop-server]
  environment.systemPackages = [
    (pkgs.writeScriptBin "immich-externalize" ''
      #!${pkgs.python3}/bin/python3
      ${builtins.readFile ../scripts/immich-externalize.py}
    '')
    # immich-merge-accounts: merge one account into another (assets, albums,
    # people, memories, tags), folding checksum-duplicate assets into the
    # destination's copies. Dry-run by default; see --help.
    (pkgs.writeScriptBin "immich-merge-accounts" ''
      #!${pkgs.python3}/bin/python3
      ${builtins.readFile ../scripts/immich-merge-accounts.py}
    '')
    # immich-detect-moves: reconcile in-place file moves/renames inside an
    # external library. External asset identity is the PATH (Immich stores a
    # synthetic checksum and never content-hashes external files), so the nightly
    # scan orphans the old path and re-imports the new one as a bare asset,
    # losing albums/faces/favorites. This maintains its OWN sha256 index, matches
    # a now-missing path to a freshly-appeared one, and repaths the existing
    # asset row (deleting any scan-created duplicate first), preserving curation.
    # Dry-run by default; on --execute it snapshots + pg_dumps before writing and
    # advances the index. Baseline established 2026-07-26 (index at
    # /firstpool/family/immich/detect-moves-index.sqlite).
    # Usage: sudo immich-detect-moves --library-id <uuid> [--execute --stop-server]
    (pkgs.writeScriptBin "immich-detect-moves" ''
      #!${pkgs.python3}/bin/python3
      ${builtins.readFile ../scripts/immich-detect-moves.py}
    '')
  ];

  # Nightly, shortly BEFORE the external-library scan (Immich default
  # library.scan cron = EVERY_DAY_AT_MIDNIGHT). Running first means we usually
  # win the race and hit the clean "no duplicate yet" repath path; even if a scan
  # already made a duplicate, --execute still repairs it as long as it runs
  # within the trash-retention window (default 30 days) before the offlined
  # original is permanently purged.
  #
  # STARTS IN DRY-RUN: this logs detected moves to the journal but makes NO DB
  # changes and does NOT advance the index (so it re-logs accumulated moves each
  # night until armed). Watch `journalctl -u immich-detect-moves` for a while,
  # then arm it by appending "--execute --stop-server" to ExecStart below.
  # Execute mode hashes while Immich is online, stops the server only for the
  # final recheck + guarded transaction, then restarts it. A destination
  # duplicate with explicit user curation is refused and logged again later;
  # generated ML faces and the auto-managed Family/Lakewood memberships do not
  # count as curation. While in dry-run, real rearrangements are NOT repaired,
  # so a move left unfixed for >30 days still loses its curation to scan+purge.
  systemd.services.immich-detect-moves = {
    description = "Reconcile in-place moves in the Immich external library";
    after = [ "firstpool-family.mount" "podman-immich-database.service" ];
    requires = [ "firstpool-family.mount" ];
    unitConfig.RequiresMountsFor = "/firstpool/family";
    serviceConfig = {
      Type = "oneshot";
      # Add "--execute --stop-server" to the end of this line to arm (apply
      # guarded repaths + advance resolved index entries). The external
      # "Google Photos" library id is pinned here.
      # Absolute path: systemd resolves a bare ExecStart name with its own fixed
      # search path, ignoring the unit's PATH below (status=203/EXEC otherwise).
      ExecStart =
        "/run/current-system/sw/bin/immich-detect-moves --library-id 99c590c3-7cce-439a-92a8-8eda92a53dc4";
      # For the tools the script itself runs (zfs, podman, ...).
      Environment = "PATH=/run/current-system/sw/bin";
    };
  };
  systemd.timers.immich-detect-moves = {
    description = "Nightly pre-scan reconcile of Immich external-library moves";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 23:30:00";
      Persistent = true;
    };
  };

  # Convenience stack target (start/stop all together)
  systemd.targets."immich-stack" = {
    description = "Immich stack (server + db + redis + ml)";
    wantedBy = [ "multi-user.target" ];
  };

  # Configure systemd services with mount dependencies
  systemd.services.podman-immich-database = {
    requires = [ "firstpool-family.mount" "network-online.target" ];
    after = [ "firstpool-family.mount" "network-online.target" ];
    # when immich-stack is stopped or when firstpool/family is unmounted,
    # then stop immich-database
    partOf = [ "immich-stack.target" "firstpool-family.mount" ];
    # when immich-stack is started or when firstpool/family is mounted,
    # then start immich-database
    wantedBy = [ "immich-stack.target" "firstpool-family.mount" ];
    unitConfig.RequiresMountsFor = "/firstpool/family";
    # https://github.com/NixOS/nixpkgs/blob/nixos-25.05/nixos/modules/virtualisation/oci-containers.nix#L565
    
    serviceConfig.RuntimeDirectory = lib.mkForce "immich-database immich_pg_stat_tmp";
    preStart = ''
      # mkdir -p /run/immich_pg_stat_tmp
      set -eux
      chown 999:999 /run/immich_pg_stat_tmp
      # chmod 0700 /run/immich_pg_stat_tmp
    '';
  };
  
  ############################################################################
  # Socket activation with idle shutdown for immich-server + machine-learning.
  #
  # These two containers are the whole memory cost of Immich: measured resident
  # anonymous memory is ~470 MB (server) + ~162 MB (machine-learning) against
  # ~1.4 MB (postgres) + ~4.4 MB (valkey). Immich sits idle most of the day, so
  # the server and the ML worker are started on the first connection and torn
  # down once nothing has been connected for IDLE_SECONDS, returning ~630 MB.
  #
  # Postgres and valkey deliberately stay resident: they cost almost nothing,
  # valkey holds the BullMQ job queue (a job interrupted by a teardown is
  # retried from there), and immich-detect-moves talks to postgres directly
  # while the server is down.
  #
  # Shape (same pattern as forgejo.nix / home-monitoring.nix):
  #   immich-proxy.socket  owns 0.0.0.0:2283, 0.0.0.0:3001 and the unix socket
  #                        Caddy uses; armed at boot, costs nothing
  #   immich-proxy.service systemd-socket-proxyd, Requires= the server, so a
  #                        connection pulls the server up; exits when idle
  #   podman-immich-server BindsTo= the proxy, so the proxy exiting stops it
  #   ...-machine-learning BindsTo= the server, started alongside it rather
  #                        than lazily -- the server calls it from background
  #                        jobs, not over a socket we could listen on
  ############################################################################

  systemd.services.podman-immich-server = {
    requires = [ "firstpool-family.mount" "network-online.target" ];
    after = [ "firstpool-family.mount" "network-online.target" ];
    partOf = [ "immich-stack.target" "firstpool-family.mount" ];
    # Not started at boot or when the pool mounts any more -- immich-proxy pulls
    # it in on the first connection, and BindsTo makes the proxy's idle exit
    # stop it again. Deliberately no `after` pointing back at immich-proxy:
    # the proxy is already After= this unit, so that would be a start-order
    # cycle.
    wantedBy = lib.mkForce [ ];
    bindsTo = [ "immich-proxy.service" ];
    unitConfig.RequiresMountsFor = "/firstpool/family";
    # oci-containers runs podman with --sdnotify=conmon, so systemd calls this
    # unit active as soon as the container process exists -- roughly ten seconds
    # before Node finishes booting and listens on 2283. Without this gate
    # immich-proxy would start forwarding into a closed port and the request
    # that woke Immich would fail. (Exactly the bug that made Grafana 502 on
    # its first request after idle; see home-monitoring.nix.) Holding the unit
    # in `activating` until the port answers restores the meaning of After=.
    # TimeoutStartSec is 0 (infinite) in the generated unit, so the loop's own
    # 240s bound is the real limit.
    # `podman run` relays the container's SIGTERM death as exit 143, which
    # systemd otherwise records as a failure. That was invisible when the only
    # stop was a deploy (the unit restarted immediately), but an idle teardown
    # happens many times a day and would leave both containers sitting in
    # `failed` -- tripping `systemctl --failed` and the node_exporter systemd
    # collector every time Immich went to sleep.
    serviceConfig.SuccessExitStatus = "143";
    serviceConfig.ExecStartPost = [
      (pkgs.writeShellScript "immich-server-wait-ready" ''
        for _ in $(seq 1 2400); do
          if ${pkgs.curl}/bin/curl -fsS -o /dev/null --max-time 5 \
              http://127.0.0.1:${toString INTERNAL_PORT}/api/server/ping; then
            exit 0
          fi
          sleep 0.1
        done
        echo "immich-server did not answer /api/server/ping on ${toString INTERNAL_PORT} within 240s" >&2
        exit 1
      '')
    ];
  };

  systemd.services.podman-immich-machine-learning = {
    requires = [ "network-online.target" ];
    after = [ "network-online.target" "podman-immich-server.service" ];
    partOf = [ "immich-stack.target" ];
    # Tied to the server's lifecycle rather than socket-activated on its own:
    # nothing outside the stack talks to it, and the server reaches it by
    # container DNS during background jobs, not through a socket systemd could
    # hold. Starting it with the server means it is already warm when the first
    # smart-search or face-detection job runs.
    wantedBy = lib.mkForce [ "podman-immich-server.service" ];
    bindsTo = [ "podman-immich-server.service" ];
    # See the note on immich-server: exit 143 is a clean SIGTERM stop.
    serviceConfig.SuccessExitStatus = "143";
  };

  systemd.sockets.immich-proxy = {
    description = "Immich proxy socket (wakes Immich on connection)";
    # Tied to the encrypted dataset's mount rather than sockets.target. When it
    # listened from boot, a connection arriving before the pool was unlocked
    # failed the socket for good ("Unit firstpool-family.mount not found"), and
    # photos stayed 502 even after unlocking (2026-12-24).
    # wantedBy is needed as well as bindsTo: the mount unit does not exist until
    # ZFS mounts the dataset, so the mount has to pull the socket in.
    wantedBy = [ "firstpool-family.mount" ];
    bindsTo = [ "firstpool-family.mount" ];
    after = [ "firstpool-family.mount" ];
    # 2283 is the port the container used to publish, kept so LAN clients and
    # the mobile app work unchanged; the unix socket is for Caddy (see the
    # @photos block in configuration.nix). The container also published 3001
    # as a second alias for the same port -- dropped 2026-08-04, nothing but
    # 127.0.0.1 was ever seen connecting to it.
    listenStreams = [
      "/run/immich-proxy.sock"
      "0.0.0.0:2283"
    ];
    socketConfig = {
      SocketMode = "0660";
      SocketGroup = "caddy";
    };
  };

  systemd.services.immich-proxy = {
    description = "Immich socket proxy with idle shutdown";
    requires = [ "podman-immich-server.service" ];
    after = [ "podman-immich-server.service" ];
    serviceConfig.ExecStart =
      "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd"
      + " --exit-idle-time=${toString IDLE_SECONDS}"
      # Default is 256; Immich's web client alone opens a websocket plus a
      # burst of thumbnail requests per tab, and hitting the cap would stall
      # connections rather than fail them.
      + " --connections-max=4294967295"
      + " 127.0.0.1:${toString INTERNAL_PORT}";
  };

  # Immich schedules work with in-process cron, so a sleeping server silently
  # skips it. Everything it runs nightly is clustered at two ticks, both in UTC
  # (Node inside the container ignores the mounted /etc/localtime):
  #   00:00 UTC  external library scan + memory generation   (~15s, measured)
  #   02:00 UTC  database backup + backup cleanup            (~40s, measured)
  # NestJS schedules these on process start, so a tick that passes while the
  # server is booting is lost for the day -- the poke has to land *before* the
  # tick, not on it. Firing five minutes early and letting the idle window
  # (IDLE_SECONDS) carry the server through gives a comfortable margin at both
  # ends; AccuracySec keeps systemd from drifting the poke later.
  #
  # Poking the socket rather than `systemctl start podman-immich-server` is
  # deliberate: the connection resets the proxy's idle clock, so the teardown
  # is timed from the poke instead of from whenever traffic last happened.
  #
  # Cost: two 10-minute wakes per day.
  systemd.services.immich-cron-poke = {
    description = "Wake Immich so its scheduled jobs fire";
    serviceConfig = {
      Type = "oneshot";
      ExecStart =
        "${pkgs.curl}/bin/curl -fsS --max-time 120 --unix-socket /run/immich-proxy.sock"
        + " http://localhost/api/server/ping";
    };
  };
  systemd.timers.immich-cron-poke = {
    description = "Wake Immich shortly before each of its cron ticks";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = [ "*-*-* 23:55:00 UTC" "*-*-* 01:55:00 UTC" ];
      AccuracySec = "1s";
      # A missed tick is gone; waking Immich after the fact would burn the
      # window for nothing.
      Persistent = false;
    };
  };

  systemd.services.podman-immich-redis = {
    requires = [ "network-online.target" ];
    after = [ "network-online.target" ];
    wantedBy = [ "immich-stack.target" ];
    partOf = [ "immich-stack.target" ];
  };

}
