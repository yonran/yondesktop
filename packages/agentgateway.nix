# agentgateway: MCP gateway that puts several MCP servers behind one endpoint.
# Not in our nixpkgs pin, so this is the official release binary (Apple Silicon only).
# To update: change version, then take the sha256 digest from the GitHub release.
# https://github.com/agentgateway/agentgateway
{ lib, stdenvNoCC, fetchurl }:

stdenvNoCC.mkDerivation rec {
  pname = "agentgateway";
  version = "1.8.1";
  src = fetchurl {
    url = "https://github.com/agentgateway/agentgateway/releases/download/v${version}/agentgateway-darwin-arm64";
    hash = "sha256-kDUZWeHZ6/j3juyRXqFRAO8dkOrCy65bt2TlWrpc6UU=";
  };
  dontUnpack = true;
  # Leave the binary as released; stripping would break its code signature.
  dontFixup = true;
  installPhase = ''
    install -Dm755 $src $out/bin/agentgateway
  '';
  meta = {
    description = "Gateway for MCP servers and AI agents";
    homepage = "https://agentgateway.dev";
    license = lib.licenses.asl20;
    platforms = [ "aarch64-darwin" ];
    mainProgram = "agentgateway";
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
  };
}
