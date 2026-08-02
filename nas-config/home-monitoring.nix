{ config, lib, pkgs, ... }:

let
  # Use custom smartctl_exporter fork with smartctl_device_power_mode metric support
  # https://github.com/prometheus-community/smartctl_exporter/pull/327
  smartctl_exporter_custom = pkgs.prometheus-smartctl-exporter.overrideAttrs (oldAttrs: {
    src = pkgs.fetchFromGitHub {
      owner = "yonran";
      repo = "smartctl_exporter";
      rev = "0c1f17adc47b9b73c017def8461adf12b5d54125";
      sha256 = "kpaWbtZNZ8Dr0JJ/G7o5OHrXz6zwxkk0DkKco9NeMHE="; # lib.fakeHash;
    };
    vendorHash = "sha256-BvOvZNwhij/hYOfbi3dUNKwS77Mumkk8e/aD0bOmeis=";
  });
in
{
  imports = [
    ./sb-exporter-service.nix
  ];
  options = {
    services.home-monitoring = {
      enable = lib.mkEnableOption "grafana and prometheus for cable modem monitoring";
      alertEmail = {
        toAddress = lib.mkOption {
          type = lib.types.str;
          default = "yonathan@gmail.com";
          description = "Alert e-mail recipient.";
        };
        fromAddress = lib.mkOption {
          type = lib.types.str;
          default = "yonathan@gmail.com";
          description = "Alert e-mail sender address.";
        };
        smtpSmarthost = lib.mkOption {
          type = lib.types.str;
          default = "127.0.0.1:25";
          description = "SMTP smarthost Alertmanager connects to (usually local Postfix).";
        };
      };
      diskFreeBytesThreshold = lib.mkOption {
        type = lib.types.int;
        default = 1073741824; # 1 GiB
        description = "Disk free threshold in bytes to trigger alert.";
      };
    };
  };

  config = lib.mkIf config.services.home-monitoring.enable {
    environment.systemPackages = with pkgs; [ zfs ];

    # Enable Prometheus
    services.prometheus = {
      enable = true;
      port = 9090;
      exporters = {
        node = {
          enable = true;
          enabledCollectors = [ "systemd" ];
          port = 9100;
        };
        smartctl = {
          enable = true;
          # Poll every 5 minutes. This MUST stay greater than the drives'
          # hdparm standby timer (-S 24 = 2min, see hdparmSetScript in
          # configuration.nix) -- each poll of an awake drive resets its
          # standby countdown, so a poll interval shorter than the timer
          # means no drive can ever spin down. Raising this is safe for
          # spindown but delays SMART alerting; lowering it below 2min
          # silently breaks spindown again.
          maxInterval = "5m";
          # Leave devices empty to autodiscover; set specific /dev/disk/by-id/* to restrict
          devices = [ ];
        };
      };
      scrapeConfigs = [
        {
          job_name = "node";
          static_configs = [{
            targets = [ "localhost:${toString config.services.prometheus.exporters.node.port}" ];
          }];
        }
        {
          job_name = "smartctl";
          static_configs = [{
            targets = [ "localhost:${toString config.services.prometheus.exporters.smartctl.port}" ];
          }];
        }
        {
          job_name = "blackbox";
          metrics_path = "/probe";
          params = {
            module = [ "icmp" ];
          };
          static_configs = [{
            targets = [
              "google.com"
              "192.168.1.1"  # Assumes this is your router's IP. Adjust if different.
              "192.168.100.1"  # cable modem
              # see Netgear R6400v2 -> Advanced tab -> ADVANCED Home -> Internet Port
              "75.75.75.75"  # Comcast DNS
              "75.75.76.76"  # Comcast DNS
            ];
          }];
          relabel_configs = [{
            source_labels = [ "__address__" ];
            target_label = "__param_target";
          }
          {
            source_labels = [ "__param_target" ];
            target_label = "instance";
          }
          {
            target_label = "__address__";
            replacement = "localhost:9115";  # Blackbox exporter.
          }];
        }
        {
          job_name = "sb-exporter";
          metrics_path = "/";
          static_configs = [{
            targets = [ "localhost:${toString config.services.sb-exporter.metricsPort}" ];
          }];
        }
      ];
      # Point Prometheus at Alertmanager
      alertmanagers = [
        { static_configs = [ { targets = [ "127.0.0.1:9093" ]; } ]; }
      ];
      # Storage alert: any non-ephemeral FS below threshold
      ruleFiles = [
        (pkgs.writeText "nas-storage-alerts.yml" ''
          groups:
          - name: storage
            rules:
            - alert: DiskFreeBelowThreshold
              expr: min by (instance, mountpoint, device) (
                      node_filesystem_avail_bytes{
                        fstype!~"tmpfs|devtmpfs|overlay|squashfs|ramfs|autofs|proc|sysfs|cgroup.*|bpf|nsfs|tracefs",
                        mountpoint!~"/nix/store|/run($|/.*)|/boot"
                      }
                    ) < ${toString config.services.home-monitoring.diskFreeBytesThreshold}
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "Low disk space on {{ $labels.instance }} {{ $labels.mountpoint }}"
                description: "Available space is below ${toString config.services.home-monitoring.diskFreeBytesThreshold} bytes on {{ $labels.device }} mounted at {{ $labels.mountpoint }} ({{ $value | humanize1024 }} left)."
            - alert: SmartStatusFailed
              expr: (smartctl_device_smart_status == 0)
              for: 2m
              labels:
                severity: critical
              annotations:
                summary: "SMART failure on {{ $labels.device }}"
                description: "SMART reports device failing: {{ $labels.device }}. Investigate and replace the disk."
            - alert: SmartctlExporterError
              expr: smartctl_device_smartctl_exit_status > 0
              for: 10m
              labels:
                severity: warning
              annotations:
                summary: "smartctl exporter error on {{ $labels.device }}"
                description: "smartctl exit status non-zero. Device may be sleeping or inaccessible."
            - alert: SmartTempHighWarn
              expr: smartctl_device_temperature{temperature_type="current"} >= 55
              for: 5m
              labels:
                severity: warning
              annotations:
                summary: "High temperature (>=55C) on {{ $labels.device }}"
                description: "Device temperature is {{ $value }}C on {{ $labels.device }}. Check cooling and workload."
            - alert: SmartTempHighCrit
              expr: smartctl_device_temperature{temperature_type="current"} >= 60
              for: 5m
              labels:
                severity: critical
              annotations:
                summary: "Critical temperature (>=60C) on {{ $labels.device }}"
                description: "Device temperature is {{ $value }}C on {{ $labels.device }}. Immediate action recommended."
            - alert: SmartReallocatedSectorsWarn
              expr: smartctl_device_attribute{attribute_name="Reallocated_Sector_Ct",attribute_value_type="raw"} > 0
              for: 10m
              labels:
                severity: warning
              annotations:
                summary: "Reallocated sectors > 0 on {{ $labels.device }}"
                description: "Drive has reallocated sectors. Monitor closely; consider replacement if count grows."
            - alert: SmartReallocatedSectorsCrit
              expr: smartctl_device_attribute{attribute_name="Reallocated_Sector_Ct",attribute_value_type="raw"} >= 10
              for: 10m
              labels:
                severity: critical
              annotations:
                summary: "Reallocated sectors >= 10 on {{ $labels.device }}"
                description: "High reallocated sectors; replace the disk soon."
            - alert: SmartPendingSectors
              expr: smartctl_device_attribute{attribute_name="Current_Pending_Sector",attribute_value_type="raw"} > 0
              for: 2m
              labels:
                severity: critical
              annotations:
                summary: "Pending sectors on {{ $labels.device }}"
                description: "Current pending sectors detected; data at risk. Backup and replace the disk."
            - alert: SmartOfflineUncorrectable
              expr: smartctl_device_attribute{attribute_name="Offline_Uncorrectable",attribute_value_type="raw"} > 0
              for: 2m
              labels:
                severity: critical
              annotations:
                summary: "Offline uncorrectable errors on {{ $labels.device }}"
                description: "Uncorrectable sectors detected. Replace the disk."
            - alert: SmartReportedUncorrect
              expr: smartctl_device_attribute{attribute_name="Reported_Uncorrect",attribute_value_type="raw"} > 0
              for: 2m
              labels:
                severity: critical
              annotations:
                summary: "Reported uncorrectable errors on {{ $labels.device }}"
                description: "Drive reported uncorrectable errors. Replace the disk."
            - alert: SmartSpinRetry
              expr: smartctl_device_attribute{attribute_name="Spin_Retry_Count",attribute_value_type="raw"} > 0
              for: 2m
              labels:
                severity: critical
              annotations:
                summary: "Spin retry events on {{ $labels.device }}"
                description: "Disk had spin retry events; failure likely. Replace the disk."
            - alert: SmartUDMACrcWarn
              expr: smartctl_device_attribute{attribute_name="UDMA_CRC_Error_Count",attribute_value_type="raw"} >= 50
              for: 10m
              labels:
                severity: warning
              annotations:
                summary: "High UDMA CRC errors on {{ $labels.device }}"
                description: "Many CRC errors indicate cabling or port issues. Check SATA cable/port and power."
          # Battery health/heat early warning for the MacBookPro14,1 pack held at 100% 24/7.
          # node_exporter's powersupplyclass collector exports these for BAT0. See battery.md.
          # Expressions return empty (no alert) if the battery is later disconnected.
          - name: battery
            rules:
            # Thresholds target longevity, not just safety: Li-ion calendar aging roughly
            # doubles per +10C, and >35C already causes accelerated/permanent capacity loss
            # (ideal 20-25C). The pack idles ~28-30C, so 35C warn is above normal but not noisy.
            - alert: BatteryWarm
              expr: node_power_supply_temp_celsius{power_supply="BAT0"} >= 35
              for: 30m
              labels:
                severity: warning
              annotations:
                summary: "Battery warm ({{ $value }}C, >=35)"
                description: "BAT0 has been at/above 35C, the accelerated-aging zone for Li-ion (ideal 20-25C). Check cooling/workload/ambient (see battery.md)."
            - alert: BatteryHot
              expr: node_power_supply_temp_celsius{power_supply="BAT0"} >= 40
              for: 10m
              labels:
                severity: critical
              annotations:
                summary: "Battery hot ({{ $value }}C, >=40)"
                description: "BAT0 at/above 40C -- roughly double the aging rate of 25C and approaching swelling risk. Reduce load / improve cooling now (see battery.md)."
            - alert: BatteryHealthLow
              expr: (node_power_supply_charge_full{power_supply="BAT0"} / node_power_supply_charge_full_design{power_supply="BAT0"}) < 0.8
              for: 1h
              labels:
                severity: warning
              annotations:
                summary: "Battery health below 80%"
                description: "BAT0 full-charge capacity is {{ $value | humanizePercentage }} of design. Degrading pack -- inspect for swelling and consider replacement/disconnect (see battery.md)."
            # Low-battery / mains-outage alerts. Scoped to AC offline (ADP1 online == 0) so
            # they fire only on a real power outage -- normally the pack sits at the ~80% cap.
            - alert: BatteryDischargingLow
              expr: node_power_supply_capacity{power_supply="BAT0"} <= 40 and on() node_power_supply_online{power_supply="ADP1"} == 0
              for: 2m
              labels:
                severity: warning
              annotations:
                summary: "NAS on battery, charge {{ $value }}% (mains outage)"
                description: "AC adapter is offline and BAT0 has fallen to {{ $value }}%. The NAS is running on battery and will shut down when the pack is exhausted."
            - alert: BatteryCriticallyLow
              expr: node_power_supply_capacity{power_supply="BAT0"} <= 15 and on() node_power_supply_online{power_supply="ADP1"} == 0
              for: 1m
              labels:
                severity: critical
              annotations:
                summary: "Battery critically low ({{ $value }}%) on battery power"
                description: "AC offline and BAT0 at {{ $value }}%. Imminent unclean shutdown if mains power is not restored."
        '')
      ];
    };

    # Enable and configure Blackbox exporter
    services.prometheus.exporters.blackbox = {
      enable = true;
      configFile = pkgs.writeText "blackbox.yml" ''
        modules:
          icmp:
            prober: icmp
            timeout: 5s
            icmp:
              preferred_ip_protocol: ip4
      '';
    };
    services.sb-exporter.enable = true;
    services.sb-exporter.secretFile = "/etc/sb-exporter.env";

    # Enable Grafana
    # Only listens on a Unix socket in its RuntimeDirectory -- fronted by
    # grafana-proxy (systemd-socket-proxyd, below), which lazily starts this
    # service on first connection and stops it after --exit-idle-time of no
    # open connections. This is a single-user home dashboard, so the
    # steady-state RAM is worth trading for a ~2s cold-start on first hit
    # after being idle. Caveat: Grafana Live opens a WebSocket
    # (/api/live/ws) for as long as a dashboard tab stays open in a
    # browser, which counts as an open connection -- idle-out only begins
    # once that tab is closed, not just when you stop looking at it.
    #
    # Unix sockets rather than localhost TCP ports deliberately, on both
    # hops (Grafana<->proxy here, and Caddy<->proxy in configuration.nix's
    # @grafana block): a TCP port picked here can silently collide with
    # something else already bound to it host-wide (this happened -- 3001
    # turned out to already be a published port of the immich-server
    # container, see modules/immich.nix -- and produced a confusing
    # "address already in use" that had nothing to do with either service).
    # A socket path is namespaced to this unit (Grafana's is cleaned up by
    # systemd on every stop), so there's no shared numbering space left to
    # collide on, and no port needs opening in the firewall at all.
    services.grafana = {
      enable = true;
      settings = {
        server = {
          protocol = "socket";
          socket = "/run/grafana/grafana.sock";
          # Public URL behind Caddy; required so the OAuth redirect_uri is
          # https://grafana.yonathan.org/login/generic_oauth (the callback
          # registered on the Pocket ID client) instead of localhost:3000.
          root_url = "https://grafana.yonathan.org";
        };
        # nixpkgs 26.05 removed the built-in default for secret_key. Set the previous
        # default explicitly so any secrets already encrypted in Grafana's DB keep
        # decrypting unchanged (this is the same key Grafana was already using).
        # To rotate later, generate a new key and supply it via a file-provider.
        security.secret_key = "SW2YcwTIb9zpOOhoPsMm";
        # SSO via the self-hosted Pocket ID OIDC IdP (see modules/pocket-id.nix,
        # client "Grafana" in its admin UI). Who may log in at all is decided
        # by the IdP; anyone it admits gets a Grafana account on first login
        # (allow_sign_up), with the org role derived from email below.
        "auth.generic_oauth" = {
          enabled = true;
          name = "Pocket ID";
          # Both the client id and secret are issued by Pocket ID at client
          # creation (random UUID + secret, stored in its DB), so neither is a
          # reproducible/declarative value — hard-coding the id in Nix would
          # only be correct against *this* machine's Pocket ID DB. So both are
          # kept out of Nix and referenced by path via $__file. They differ in
          # confidentiality, and are loaded accordingly below: the secret is
          # encrypted (LoadCredentialEncrypted), the id is a plaintext
          # credential (LoadCredential) — it is not secret, so encrypting it
          # would only make it an opaque blob you can't cat to check the id.
          client_id = "$__file{/run/credentials/grafana.service/grafana_oauth_client_id}";
          client_secret = "$__file{/run/credentials/grafana.service/grafana_oauth_client_secret}";
          scopes = "openid email profile groups";
          auth_url = "https://id.yonathan.org/authorize";
          token_url = "https://id.yonathan.org/api/oidc/token";
          api_url = "https://id.yonathan.org/api/oidc/userinfo";
          use_pkce = true;
          allow_sign_up = true;
          role_attribute_path = "email=='yonathan@gmail.com' && 'Admin' || 'Viewer'";
        };
      };
      # Declaratively provision dashboards from ./grafana-dashboards/*.json. These show
      # up read-only in a "nas" folder. The dashboards bind to whatever Prometheus
      # datasource is the default (via a datasource template variable), so this does not
      # touch the manually-configured datasource.
      provision = {
        enable = true;
        dashboards.settings.providers = [
          {
            name = "nas";
            type = "file";
            options.path = "${./grafana-dashboards}";
          }
        ];
      };
    };

    # Pass the Pocket ID OAuth client id + secret into Grafana's $__file
    # provider (both created by hand after the Pocket ID client exists — see
    # Readme "Configure Pocket ID"). The id is not secret → plaintext
    # LoadCredential; the secret → LoadCredentialEncrypted (systemd-creds).
    # Both land in /run/credentials/grafana.service/ regardless.
    systemd.services.grafana.serviceConfig.LoadCredential = [
      "grafana_oauth_client_id:/etc/secrets/grafana_oauth_client_id"
    ];
    systemd.services.grafana.serviceConfig.LoadCredentialEncrypted = [
      "grafana_oauth_client_secret:/etc/secrets/grafana_oauth_client_secret.cred"
    ];

    # Don't autostart Grafana at boot -- it only starts when grafana-proxy's
    # socket gets a connection (below) and requires it. BindsTo (rather than
    # just PartOf/Requires) is what makes grafana-proxy exiting on idle also
    # stop this: BindsTo means "if the unit I'm bound to becomes inactive,
    # for any reason, I become inactive too". Deliberately no `after` here
    # pointing back at grafana-proxy -- grafana-proxy already has
    # `Requires=` + `After=grafana.service` to start Grafana first, and
    # adding the reverse ordering here would create a start-order cycle.
    systemd.services.grafana.wantedBy = lib.mkForce [ ];
    systemd.services.grafana.bindsTo = [ "grafana-proxy.service" ];

    # Gate "started" on Grafana actually answering, so the first request after
    # an idle teardown doesn't 502.
    #
    # Grafana's unit is Type=exec, which only means "the binary was exec'd" --
    # systemd marks the unit active before Grafana has bound its unix socket.
    # grafana-proxy is ordered After=grafana.service, but with Type=exec that
    # ordering guarantees nothing useful: the proxy would connect to a socket
    # that doesn't exist yet and hand Caddy a 502. (Grafana takes long enough
    # to bind that a reload 502'd too, not just the very first hit.)
    # ExecStartPost keeps the unit in "activating" until it returns, which is
    # what makes the After= ordering meaningful again. Forgejo needs none of
    # this -- it's Type=notify, which is why it never showed this symptom.
    systemd.services.grafana.serviceConfig.ExecStartPost =
      let
        socket = config.services.grafana.settings.server.socket;
      in
      [
        (pkgs.writeShellScript "grafana-wait-ready" ''
          # /api/health is unauthenticated; any HTTP response means Grafana is
          # listening, so curl's exit status is the readiness signal (no -f --
          # we don't care *what* it answers, only that it answers).
          for _ in $(seq 1 600); do
            if ${pkgs.curl}/bin/curl -s -o /dev/null --unix-socket ${socket} http://localhost/api/health; then
              exit 0
            fi
            sleep 0.1
          done
          echo "grafana did not accept connections on ${socket} within 60s" >&2
          exit 1
        '')
      ];

    # Public-facing socket for Grafana: systemd owns this listening socket
    # directly (independent of grafana-proxy.service's own lifecycle), so it
    # keeps accepting connections even while everything behind it is asleep.
    # A Unix socket, not a TCP port -- Caddy is the only client (see the
    # @grafana block in configuration.nix), so there's no need to expose
    # this host-wide or open a firewall port for it. SocketGroup=caddy lets
    # Caddy connect without running this socket world-writable.
    systemd.sockets.grafana-proxy = {
      description = "Grafana proxy socket (wakes Grafana on connection)";
      wantedBy = [ "sockets.target" ];
      listenStreams = [ "/run/grafana-proxy.sock" ];
      socketConfig = {
        SocketMode = "0660";
        SocketGroup = "caddy";
      };
    };

    # The proxy: forwards to Grafana's real Unix socket, starting
    # Grafana first if it isn't already running, and cleanly exits itself
    # after 10 minutes with zero open connections -- which in turn stops
    # Grafana via the BindsTo= above. connections-max is set to the type's
    # max instead of the systemd-socket-proxyd default of 256, since a
    # concurrency cap serves no purpose for a single-user dashboard and 256
    # is an arbitrary number to hit an inexplicable ceiling on.
    systemd.services.grafana-proxy = {
      description = "Grafana socket proxy with idle shutdown";
      requires = [ "grafana.service" ];
      after = [ "grafana.service" ];
      serviceConfig = {
        ExecStart = "${pkgs.systemd}/lib/systemd/systemd-socket-proxyd --exit-idle-time=600 --connections-max=4294967295 ${config.services.grafana.settings.server.socket}";
      };
    };

    # Alertmanager for e-mailing Prometheus alerts
    services.prometheus.alertmanager = {
      enable = true;
      listenAddress = ""; # Empty string will listen on all interfaces
      port = 9093;
      configuration = {
        global = {
          smtp_from = config.services.home-monitoring.alertEmail.fromAddress;
          smtp_smarthost = config.services.home-monitoring.alertEmail.smtpSmarthost;
        };
        route = {
          group_by = [ "alertname" "instance" ];
          receiver = "email";
        };
        receivers = [
          {
            name = "email";
            email_configs = [
              {
                to = config.services.home-monitoring.alertEmail.toAddress;
                send_resolved = true;
              }
            ];
          }
        ];
      };
    };

    # ZFS Event Daemon e-mail notifications (25.05): settings only
    services.zfs.zed.settings = {
      ZED_EMAIL_ADDR = config.services.home-monitoring.alertEmail.toAddress;
      ZED_EMAIL_PROG = "/run/wrappers/bin/sendmail";
    };

    # Open necessary ports in the firewall
    networking.firewall.allowedTCPPorts = [
      config.services.prometheus.port
      config.services.prometheus.exporters.node.port
      config.services.prometheus.exporters.smartctl.port
      config.services.prometheus.alertmanager.port
      9115  # Blackbox exporter
      config.services.sb-exporter.metricsPort
    ];

    # Override smartctl exporter to use custom fork with power_mode metric
    systemd.services.prometheus-smartctl-exporter = {
      serviceConfig = {
        ExecStart = lib.mkForce "${smartctl_exporter_custom}/bin/smartctl_exporter --web.listen-address=0.0.0.0:${toString config.services.prometheus.exporters.smartctl.port} --smartctl.interval=${config.services.prometheus.exporters.smartctl.maxInterval}";
      };
    };

  };
}
