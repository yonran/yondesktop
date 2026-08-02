{ config, lib, pkgs, ... }:

let
  cfg = config.services.alertingEmail;
in {
  options.services.alertingEmail = {
    enable = lib.mkEnableOption "Local Postfix MTA relaying to external SMTP (e.g., Gmail).";
    hostname = lib.mkOption {
      type = lib.types.str;
      default = "home.yonathan.org";
      description = "Local MTA hostname for Postfix (used in headers).";
    };
    relay = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = false;
        description = "Enable SMTP relay/smarthost for outbound delivery.";
      };
      host = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Relay SMTP hostname (e.g., smtp.gmail.com).";
      };
      port = lib.mkOption {
        type = lib.types.int;
        default = 587;
        description = "Relay SMTP port (typically 587).";
      };
      username = lib.mkOption {
        type = lib.types.str;
        default = "";
        description = "Relay SMTP username (e.g., your Gmail address).";
      };
      envelopeFrom = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Optional envelope sender and From: rewrite (e.g., your Gmail address).";
      };
      passwordCredFile = lib.mkOption {
        type = lib.types.path;
        default = "/etc/secrets/postfix-sasl_passwd.cred";
        description = ''
          systemd-creds encrypted file holding the one-line Postfix sasl_passwd
          map, e.g. "[smtp.gmail.com]:587 user@gmail.com:APP_PASSWORD".
          Decrypted at postfix start into /run (tmpfs), never stored in the
          Nix store. See the header of this module for how to create it.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    services.postfix = {
      enable = true;
      hostname = cfg.hostname;
      config =
        let
          base = {
            inet_interfaces = "loopback-only"; # local-only SMTP submission
            mydestination = [ ];              # no domain-based local delivery (listOf str in 26.05)
            local_header_rewrite_clients = "permit_mynetworks";
          };
          relay = if cfg.relay.enable then {
            # relayhost became a listOf str in nixpkgs 26.05
            relayhost = [ "[${cfg.relay.host}]:${toString cfg.relay.port}" ];
            smtp_sasl_auth_enable = "yes";
            smtp_sasl_security_options = "noanonymous";
            # NOT /etc/postfix/sasl_passwd. /etc/postfix is a symlink to
            # /var/lib/postfix/conf, and NixOS's postfix-setup unit begins with
            # `rm -rf /var/lib/postfix/conf` on EVERY activation -- so a
            # hand-written file there survives only until the next
            # nixos-rebuild. That is exactly what happened here: the Gmail app
            # password created 2025-08-25 worked until 2025-10-26, then the
            # next rebuild silently deleted it and outbound mail has been
            # deferring ever since (found 2026-08-02).
            #
            # /run/postfix-sasl is a RuntimeDirectory populated at start from
            # the encrypted credential below. tmpfs, so the plaintext never
            # touches disk and is re-derived on each boot.
            smtp_sasl_password_maps = "texthash:/run/postfix-sasl/sasl_passwd";
            smtp_tls_security_level = "encrypt"; # require STARTTLS to relay
            smtp_tls_loglevel = "1";
          } else {
            # direct delivery if desired (not typical on residential ISPs)
            smtp_tls_security_level = "may";
          };
          rewrite = if (cfg.relay.enable && cfg.relay.envelopeFrom != null) then {
            sender_canonical_classes = "envelope_sender";
            sender_canonical_maps = "texthash:/etc/postfix/sender_canonical";
            smtp_generic_maps = "texthash:/etc/postfix/generic";
          } else {};
        in base // relay // rewrite;
    };
    services.postfix.mapFiles = lib.mkIf (cfg.relay.enable && cfg.relay.envelopeFrom != null) {
      sender_canonical = pkgs.writeText "sender_canonical" ''
        @${cfg.hostname} ${cfg.relay.envelopeFrom}
        @localhost ${cfg.relay.envelopeFrom}
      '';
      generic = pkgs.writeText "generic" ''
        @${cfg.hostname} ${cfg.relay.envelopeFrom}
        @localhost ${cfg.relay.envelopeFrom}
      '';
    };

    # The relay password, held as a systemd-creds encrypted credential (same
    # pattern as the *.cred files used by grafana/caddy in /etc/secrets).
    #
    # Why the extra hop instead of pointing postfix straight at
    # $CREDENTIALS_DIRECTORY: systemd exposes credentials mode 0400 owned by
    # the unit's User=, which here is root -- but postfix's smtp(8) client
    # drops to the unprivileged "postfix" user and so could not read it. So
    # ExecStartPre re-materializes it into a RuntimeDirectory as root:postfix
    # 0640. That is on tmpfs and rebuilt from the encrypted file every start.
    #
    # Create it on the host (needs a Gmail *App Password*, not the account
    # password -- https://myaccount.google.com/apppasswords). The --name must
    # match the LoadCredentialEncrypted id below or systemd refuses it:
    #
    #   printf '[smtp.gmail.com]:587 you@gmail.com:APPPASSWORD\n' \
    #     | sudo systemd-creds encrypt --name=sasl_passwd - \
    #         /etc/secrets/postfix-sasl_passwd.cred
    #   sudo chmod 600 /etc/secrets/postfix-sasl_passwd.cred
    #   sudo systemctl restart postfix
    #
    # If the .cred is missing, postfix now fails to start LOUDLY rather than
    # coming up with no relay auth. That is deliberate. The entire reason this
    # went unnoticed from 2025-10-26 to 2026-08-02 is that the broken state was
    # silent -- mail just deferred and nobody was told. A unit that refuses to
    # start is visible in `systemctl status` and in nixos-rebuild output.
    #
    # (There is no working "optional credential" syntax here to fall back on:
    # tested on systemd 260.1, `sasl_passwd:-/path` is rejected outright --
    # 'Credential source "-/path" not valid, ignoring' -- and `-sasl_passwd:/path`
    # silently creates a credential literally named "-sasl_passwd", so the
    # expected name is simply absent. Only the plain form loads.)
    systemd.services.postfix = lib.mkIf cfg.relay.enable {
      serviceConfig = {
        LoadCredentialEncrypted = [ "sasl_passwd:${cfg.relay.passwordCredFile}" ];
        RuntimeDirectory = [ "postfix-sasl" ];
        RuntimeDirectoryMode = "0750";
        ExecStartPre = [
          (pkgs.writeShellScript "postfix-sasl-passwd-install" ''
            set -u
            src="''${CREDENTIALS_DIRECTORY:-}/sasl_passwd"
            dst=/run/postfix-sasl/sasl_passwd
            if [ -r "$src" ]; then
              ${pkgs.coreutils}/bin/install -m 0640 -o root -g postfix "$src" "$dst"
            else
              echo "postfix: ${cfg.relay.passwordCredFile} missing/undecryptable;" \
                   "outbound relay auth will fail until it is created" >&2
              # An empty map keeps postfix's texthash lookup from erroring on a
              # nonexistent file, which is noisier than an empty one.
              : > "$dst"
              ${pkgs.coreutils}/bin/chown root:postfix "$dst"
              ${pkgs.coreutils}/bin/chmod 0640 "$dst"
            fi
          '')
        ];
      };
    };
  };
}
