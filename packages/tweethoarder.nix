# TweetHoarder (Twitter/X likes/bookmarks/... → SQLite via the internal GraphQL
# API with session cookies) plus the archive helper scripts in yonran's fork
# (fetch_conversations / fetch_articles / download_media / build_archive), each
# exposed as bin/tweethoarder-<name>. See ARCHIVE_TOOLS.md in the source.
# Fork: https://github.com/yonran/tweethoarder (upstream tfriedel/tweethoarder).
{ lib, python313Packages, makeWrapper, runCommand, src, version }:

let
  ps = python313Packages;
  tweethoarder = ps.buildPythonPackage {
    pname = "tweethoarder";
    # PEP 440 (not the Nix-style "0-unstable-<date>"): nixpkgs'
    # uv-dynamic-versioning hook feeds this to the build instead of git tags.
    version = "0.0.0";
    inherit src;
    pyproject = true;
    build-system = [ ps.hatchling ps.uv-dynamic-versioning ];
    dependencies = with ps; [
      cryptography
      httpx
      socksio # httpx[socks]
      loguru
      pydantic
      rich
      secretstorage
      typer
    ];
    pythonImportsCheck = [ "tweethoarder" ];
    doCheck = false;
  };
  python = ps.python.withPackages (_: [ tweethoarder ]);
  scripts = [ "fetch_conversations" "fetch_articles" "download_media" "build_archive" ];
in
# Helper scripts import tweethoarder + their sibling media_utils.py, so run
# them from a copy of the source with a python that has the package.
runCommand "tweethoarder-${version}" {
  nativeBuildInputs = [ makeWrapper ];
  meta.mainProgram = "tweethoarder";
} ''
  mkdir -p $out/bin $out/share/tweethoarder
  ln -s ${tweethoarder}/bin/tweethoarder $out/bin/tweethoarder
  cp ${src}/*.py $out/share/tweethoarder/
  ${lib.concatMapStrings (s: ''
    makeWrapper ${python}/bin/python $out/bin/tweethoarder-${lib.replaceStrings [ "_" ] [ "-" ] s} \
      --add-flags $out/share/tweethoarder/${s}.py
  '') scripts}
''
