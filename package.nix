{
  lib,
  buildGoModule,
  buildNpmPackage,
  fetchFromGitHub,
  fetchNpmDeps,
  fetchurl,
  go_1_27,
  nodejs_24,
}:

let
  version = "1.4.12";

  src = fetchFromGitHub {
    owner = "HolyArrs";
    repo = "holyarrs";
    tag = version;
    hash = "sha256-m1wbyn+JL+HHzJfcAnXJyzGHkvcNB4vX6V++5o+1cU4=";
  };

  # go.mod asks for 1.27.5. Go would otherwise try to download that toolchain,
  # which the build sandbox forbids. Drop this override once nixpkgs has 1.27.5.
  go =
    if lib.versionAtLeast go_1_27.version "1.27.5" then
      go_1_27
    else
      go_1_27.overrideAttrs (_: rec {
        version = "1.27.5";
        src = fetchurl {
          url = "https://go.dev/dl/go${version}.src.tar.gz";
          sha256 = "0ya7ndcjmnws8zf4rz9s30bg6dl9pyx061vgf1r1lsv6d73bmf3j";
        };
      });

  # The web app the program embeds. Built the way deploy/Dockerfile does it:
  # npm ci without install scripts, then npm run build.
  web = buildNpmPackage {
    pname = "holyarrs-web";
    inherit version src;
    nodejs = nodejs_24;
    sourceRoot = "${src.name}/app/frontend";
    npmDeps = fetchNpmDeps {
      name = "holyarrs-web-${version}-npm-deps";
      src = "${src}/app/frontend";
      hash = "sha256-yUaFA4Bfc8Udk9x8nn8e9tbJI6umxwP1uIgKIiwYejI=";
    };
    # No dependency's install scripts run, as with the Dockerfile's
    # `npm ci --ignore-scripts`; npm ci here already skips them, and this
    # keeps the rebuild after it from running them. The build's own
    # postbuild step still runs.
    npmRebuildFlags = [ "--ignore-scripts" ];
    # The build's name for itself (/_app/version.json, and the hashed file
    # names) is the build time when unset and there is no git, so the same
    # source would build different pages.
    env.HOLYARRS_BUILD_ID = version;
    # The build checks app words against the Go sources one level up, which
    # sourceRoot keeps in place; the VERSION file there names the language packs.
    installPhase = ''
      runHook preInstall
      cp -r dist $out
      runHook postInstall
    '';
  };
in
(buildGoModule.override { inherit go; }) {
  pname = "holyarrs";
  inherit version src;

  vendorHash = "sha256-VN+q26F1dmnSBbqvkHFIwehcT7tw7MUXdgUUP2Mju6M=";

  subPackages = [ "app/backend/cmd/holyarrs" ];
  # Nix owns updates: without this tag the app can download a newer program
  # into its config folder and run that instead of the one from the store.
  tags = [ "noupdater" ];
  env.CGO_ENABLED = 0;
  ldflags = [
    "-s"
    "-w"
    "-X main.version=${version}"
  ];

  preBuild = ''
    rm -rf app/frontend/dist
    cp -r ${web} app/frontend/dist
    chmod -R u+w app/frontend/dist
  '';

  # The full suite takes over 25 minutes and starts browsers. These are the
  # tests this flake leans on: the owner and API key from files, and the
  # config file with its check-config command. The NixOS test starts the
  # real program.
  checkPhase = ''
    runHook preCheck
    go test -tags noupdater -count=1 -run '^Test(ConfigFile|CheckConfig)' ./app/backend/cmd/holyarrs
    go test -tags noupdater -count=1 -run '^TestEnv' ./app/backend/internal/accounts
    runHook postCheck
  '';

  passthru = { inherit web go; };

  meta = {
    description = "One self-hosted app for shows, movies and music";
    homepage = "https://github.com/HolyArrs/holyarrs";
    changelog = "https://github.com/HolyArrs/holyarrs/blob/${version}/CHANGELOG.md";
    license = lib.licenses.agpl3Only;
    mainProgram = "holyarrs";
    platforms = lib.platforms.linux;
  };
}
