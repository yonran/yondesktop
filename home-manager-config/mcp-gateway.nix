# One MCP endpoint for several local MCP servers, for remote clients such as
# Gemini web: client -> Cloudflare Access (login) -> Cloudflare Tunnel ->
# agentgateway on loopback -> the servers below, run over stdio.
#
# agentgateway's defaults are open (listens on all interfaces, tokens optional),
# so bindAddress and mode = "strict" below matter.
#
# Setup that Nix can't do (keys, logins, Cloudflare, Gemini): mcp-gateway.md.
{ config, pkgs, lib, ... }:

let
  cfg = config.local.mcpGateway;
  home = config.home.homeDirectory;
  dataDir = "${config.xdg.dataHome}/mcp-gateway";
  agentgateway = pkgs.callPackage ../packages/agentgateway.nix { };
  # Python standard library only. To update: set rev to a pushed commit, then take
  # the hash from `nix flake prefetch github:yonran/claude-docs-mcp/REV`.
  claudeDocsMcp = pkgs.fetchFromGitHub {
    owner = "yonran";
    repo = "claude-docs-mcp";
    rev = "4e0b40c71405de68c5fedf96691ffcf0b8bae24d";
    hash = "sha256-Ip9rOqqYPtQBQtmWsqGm6auVfLo86yJx7rcVTNqruiw=";
  };
  issuer = "https://${cfg.accessTeam}.cloudflareaccess.com";

  servers = {
    docs = {
      # LaunchAgent, not daemon: this reads Claude Code's login from the Keychain.
      stdio = {
        cmd = "${pkgs.python3}/bin/python3";
        # The log holds document text; by default it would go beside the script.
        args = [ "${claudeDocsMcp}/claude_docs_mcp.py" "--log-dir" "${dataDir}/docs-api" ];
      };
      # Every tool except the one that writes files on this Mac.
      except = [ "sync_to_markdown" ];
    };
  } // lib.optionalAttrs cfg.exposeMessages {
    messages = {
      # Client of the running OpenMessage agent; opens no phone connection itself.
      stdio = {
        cmd = "${config.home.profileDirectory}/bin/openmessage";
        args = [ "serve" "--mcp-stdio" ];
        env.OPENMESSAGES_DATA_DIR = "${config.xdg.dataHome}/openmessage";
      };
      except = [ ];
    };
  };

  # JSON is valid YAML, which is what agentgateway reads.
  configFile = pkgs.writeText "agentgateway.json" (builtins.toJSON {
    config = {
      adminAddr = "off";
      statsAddr = "off";
      readinessAddr = "off";
    };
    gateways.mcp = {
      inherit (cfg) port;
      bindAddress = "127.0.0.1";
      listeners = [{
        name = "access";
        inherit (cfg) hostname;
        # Checked here too, so a mistake in the tunnel or Access setup, or another
        # program on this Mac, doesn't get in without a login.
        jwtAuth = {
          mode = "strict";
          location.header.name = "Cf-Access-Jwt-Assertion";
          inherit issuer;
          audiences = [ cfg.accessAudience ];
          jwks.url = "${issuer}/cdn-cgi/access/certs";
          jwtValidationOptions.requiredClaims = [ "exp" "aud" "iss" ];
        };
        authorization.rules =
          [{ require = "jwt.email == ${builtins.toJSON cfg.email}"; }];
      }];
    };
    mcp = {
      gateways = "mcp/access";
      prefixMode = "always";
      targets = lib.mapAttrsToList (name: s: { inherit name; inherit (s) stdio; }) servers;
      # Each server's tools are allowed unless listed in its `except`.
      policies.mcpAuthorization.rules = lib.mapAttrsToList (name: s: {
        allow = lib.concatStringsSep " && "
          ([ ''mcp.tool.target == "${name}"'' ]
            ++ map (tool: ''mcp.tool.name != "${tool}"'') s.except);
      }) servers;
    };
  });

  tunnelConfig = pkgs.writeText "cloudflared-mcp-gateway.json" (builtins.toJSON {
    tunnel = cfg.tunnelId;
    # Secret, so only its path is here. `cloudflared tunnel create` wrote it.
    credentials-file = "${home}/.cloudflared/${cfg.tunnelId}.json";
    ingress = [
      {
        inherit (cfg) hostname;
        service = "http://127.0.0.1:${toString cfg.port}";
        # cloudflared checks the Access token as well, before agentgateway does.
        originRequest.access = {
          required = true;
          teamName = cfg.accessTeam;
          audTag = [ cfg.accessAudience ];
        };
      }
      { service = "http_status:404"; }
    ];
  });

  agent = name: args: {
    enable = true;
    config = {
      ProgramArguments = args;
      KeepAlive = true;
      RunAtLoad = true;
      ProcessType = "Background";
      StandardOutPath = "${dataDir}/logs/${name}.stdout.log";
      StandardErrorPath = "${dataDir}/logs/${name}.stderr.log";
    };
  };
in {
  options.local.mcpGateway = {
    enable = lib.mkEnableOption "the MCP gateway and its Cloudflare Tunnel";
    port = lib.mkOption { type = lib.types.port; default = 8765; };
    # No defaults for these five: enabling without them fails the build.
    hostname = lib.mkOption {
      type = lib.types.nonEmptyStr;
      description = "Public hostname of the Cloudflare Tunnel.";
    };
    accessTeam = lib.mkOption {
      type = lib.types.nonEmptyStr;
      description = "TEAM in TEAM.cloudflareaccess.com.";
    };
    accessAudience = lib.mkOption {
      type = lib.types.nonEmptyStr;
      description = "AUD tag of the Access application.";
    };
    email = lib.mkOption {
      type = lib.types.nonEmptyStr;
      description = "The only Access login allowed in.";
    };
    tunnelId = lib.mkOption {
      type = lib.types.nonEmptyStr;
      description = "ID printed by `cloudflared tunnel create` (not secret).";
    };
    exposeMessages = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Also expose every OpenMessage tool, including sending texts. Texts
        include login codes, which are not filtered, and text written by anyone
        who has the phone number.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ agentgateway pkgs.cloudflared ];
    # launchd won't create the log directory.
    xdg.dataFile."mcp-gateway/logs/.keep".text = "";
    launchd.agents.mcp-gateway = agent "agentgateway"
      [ "${agentgateway}/bin/agentgateway" "-f" "${configFile}" ];
    launchd.agents.mcp-gateway-tunnel = agent "cloudflared" [
      "${pkgs.cloudflared}/bin/cloudflared" "tunnel" "--no-autoupdate"
      "--config" "${tunnelConfig}" "run"
    ];
  };
}
