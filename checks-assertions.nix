# Each bad combination of options must stop evaluation with its own message,
# and a good one must evaluate. Cheap: no VM, no build.
{ pkgs, module }:
let
  inherit (pkgs) lib;
  eval =
    holyarrs:
    (pkgs.nixos {
      imports = [ module ];
      boot.loader.grub.enable = false;
      fileSystems."/" = {
        device = "none";
        fsType = "tmpfs";
      };
      system.stateVersion = "26.05";
      services.holyarrs = {
        enable = true;
      }
      // holyarrs;
    }).config;
  failed = cfg: map (a: a.message) (lib.filter (a: !a.assertion) cfg.assertions);
  expect =
    name: holyarrs: want:
    let
      got = lib.filter (m: lib.hasPrefix "services.holyarrs" m) (failed (eval holyarrs));
    in
    if got == want then
      null
    else
      throw "assertion case '${name}': wanted ${builtins.toJSON want}, got ${builtins.toJSON got}";
  warned = holyarrs: lib.filter (m: lib.hasInfix "services.holyarrs" m) (eval holyarrs).warnings;
  expectWarn =
    name: holyarrs: want:
    let
      got = map (w: lib.head (lib.splitString ". " w)) (warned holyarrs);
    in
    if got == want then
      null
    else
      throw "warning case '${name}': wanted ${builtins.toJSON want}, got ${builtins.toJSON got}";
  cases = [
    (expect "plain" { } [ ])
    (expect "owner and key" {
      ownerName = "admin";
      ownerPasswordFile = "/run/pw";
      apiKeyFile = "/run/key";
      apiKeyScopes = "read";
    } [ ])
    (expect "name without password" { ownerName = "admin"; } [
      "services.holyarrs: set ownerName and ownerPasswordFile together."
    ])
    (expect "key without owner is allowed" { apiKeyFile = "/run/key"; } [ ])
    (expect "scopes without key" { apiKeyScopes = "read"; } [
      "services.holyarrs: apiKeyScopes needs apiKeyFile."
    ])
    (expect "settings and configFile" {
      settings.version = 1;
      configFile = "/etc/holyarrs.yaml";
    } [ "services.holyarrs: set settings or configFile, not both." ])
    (expect "config file as a Nix path" { configFile = ./flake.nix; } [
      "services.holyarrs: give configFile as a string, not a Nix path: a path copies the file, secrets and all, into the world-readable store."
    ])
    (expect "credential name with a slash" { credentials."a/b" = "/run/x"; } [
      "services.holyarrs: credentials names may use only letters, digits, '.', '_' and '-'."
    ])
    (expect "credential name dot-dot" { credentials.".." = "/run/x"; } [
      "services.holyarrs: credentials names may use only letters, digits, '.', '_' and '-'."
    ])
    (expect "credential name taken" { credentials.api_key = "/run/x"; } [
      "services.holyarrs: the credentials names api_key and config.yaml are taken by the module."
    ])
    (expect "undeclared credential" {
      settings.downloaders = [ { secret.from_credential = "missing"; } ];
    } [
      ''services.holyarrs.settings.downloaders[0].secret: from_credential names "missing", which is not declared in services.holyarrs.credentials.''
    ])
    (expect "empty credential reference" {
      settings.sources = [ { api_key.from_credential = ""; } ];
    } [ "services.holyarrs.settings.sources[0].api_key: from_credential must be a non-empty credential name." ])
    (expect "non-string credential reference" {
      settings.settings.proxy.password.from_credential = 42;
    } [ "services.holyarrs.settings.settings.proxy.password: from_credential must be a non-empty credential name." ])
    (expect "credential mixed with other sources" {
      credentials.qbit = "/run/qbit";
      settings.downloaders = [
        {
          secret = {
            from_credential = "qbit";
            from_file = "/run/other";
          };
        }
        {
          secret = {
            from_credential = "qbit";
            from_env = "PASSWORD";
          };
        }
      ];
    } [
      "services.holyarrs.settings.downloaders[0].secret: from_credential must be the only key."
      "services.holyarrs.settings.downloaders[1].secret: from_credential must be the only key."
    ])
    (expect "updates in environment" { environment.HOLYARRS_UPDATES = "auto"; } [
      "services.holyarrs: HOLYARRS_UPDATES is always off here, since Nix owns the version; remove it from environment."
    ])
    (expect "% in a folder" { dataDir = "/srv/100%"; } [
      "services.holyarrs: dataDir and secret file paths may not contain %."
    ])
    (expect "% in a credential" { credentials.q = "/run/secrets/q%b"; } [
      "services.holyarrs: dataDir and secret file paths may not contain %."
    ])
    (expect "port in environment" { environment.HOLYARRS_PORT = "8080"; } [
      "services.holyarrs: use port and listenAddress, not HOLYARRS_ADDR or HOLYARRS_PORT in environment."
    ])
    (expectWarn "plain" { } [ ])
    (expectWarn "key without owner" { apiKeyFile = "/run/key"; } [
      "services.holyarrs: apiKeyFile is set without ownerName"
    ])
    (expectWarn "settings without owner" { settings.version = 1; } [
      "services.holyarrs: settings or configFile is set without ownerName"
    ])
    (expectWarn "owner made in the browser" {
      ownerExists = true;
      apiKeyFile = "/run/key";
      settings.version = 1;
    } [ ])
    (expectWarn "listen on ::1" { listenAddress = "::1"; } [
      "services.holyarrs: listenAddress is ::1"
    ])
    (expectWarn "listen on loopback" { listenAddress = "127.0.0.1"; } [ ])
    (expectWarn "settings with owner" {
      ownerName = "admin";
      ownerPasswordFile = "/run/pw";
      settings.version = 1;
    } [ ])
  ];
  svc =
    (eval {
      ownerName = "admin";
      ownerPasswordFile = "/run/pw";
      apiKeyFile = "/run/key";
      credentials.qbit = "/run/qbit";
      settings.version = 1;
    }).systemd.services.holyarrs;
  env = svc.environment;
  svcOf = holyarrs: (eval holyarrs).systemd.services.holyarrs;
  execOf = holyarrs: (eval holyarrs).systemd.services.holyarrs.serviceConfig.ExecStart;
in
assert lib.all (c: c == null) cases;
assert env.HOLYARRS_OWNER_PASSWORD_FILE == "/run/holyarrs/owner_password";
assert env.HOLYARRS_API_KEY_FILE == "/run/credentials/holyarrs.service/api_key";
assert lib.hasSuffix "holyarrs.yaml" env.HOLYARRS_CONFIG_FILE;
# The password is copied by a root step, so a missing file does not fail the start.
assert
  svc.serviceConfig.LoadCredential == [
    "api_key:/run/key"
    "qbit:/run/qbit"
  ];
assert lib.length svc.serviceConfig.ExecStartPre == 1;
assert svc.serviceConfig.Restart == "on-failure";
assert svc.serviceConfig.RestartMaxDelaySec == 60;
assert lib.hasSuffix "-addr :6262" (execOf { });
assert lib.hasSuffix "-addr '[::1]:6262'" (execOf {
  listenAddress = "::1";
});
assert lib.hasSuffix "-addr '[::1]:6262'" (execOf {
  listenAddress = "[::1]";
});
assert lib.hasSuffix "-addr 127.0.0.1:8080" (execOf {
  listenAddress = "127.0.0.1";
  port = 8080;
});
# A config file outside the store goes in as a credential; one in the store,
# or generated from settings, is used where it is.
assert
  let
    c = svcOf { configFile = "/run/secrets/holyarrs.yaml"; };
  in
  c.environment.HOLYARRS_CONFIG_FILE == "/run/credentials/holyarrs.service/config.yaml"
  && lib.elem "config.yaml:/run/secrets/holyarrs.yaml" c.serviceConfig.LoadCredential;
assert
  let
    c = svcOf { configFile = pkgs.writeText "h.yaml" "version: 1"; };
  in
  lib.hasPrefix builtins.storeDir c.environment.HOLYARRS_CONFIG_FILE
  && c.serviceConfig.LoadCredential == [ ];
# A secret given as a Nix path would be copied into the world-readable store:
# the option types refuse it, and a config file given as a path is refused.
assert
  let
    o = (pkgs.nixos { imports = [ module ]; }).options.services.holyarrs;
  in
  !(o.apiKeyFile.type.check ./flake.nix)
  && !(o.ownerPasswordFile.type.check ./flake.nix)
  && !(o.credentials.type.nestedTypes.elemType.check ./flake.nix)
  && !(o.environmentFiles.type.nestedTypes.elemType.check ./flake.nix)
  && o.apiKeyFile.type.check "/run/secrets/key";
# settings get version 1 unless they say otherwise.
assert lib.hasInfix "version: 1" (
  builtins.readFile
    (svcOf {
      ownerName = "admin";
      ownerPasswordFile = "/run/pw";
      settings.library_folders = [ ];
    }).environment.HOLYARRS_CONFIG_FILE
);
# Named references produce exactly the same YAML as explicit service paths.
assert
  let
    generated = svcOf {
      credentials = {
        qbit = "/run/secrets/password";
        indexer = "/run/secrets/key";
      };
      settings = {
        downloaders = [
          {
            name = "Torrent";
            secret.from_credential = "qbit";
          }
          { secret.from_file = "/run/direct"; }
          { secret.from_env = "OTHER_PASSWORD"; }
        ];
        sources = [ { api_key.from_credential = "indexer"; } ];
      };
    };
    expected = (pkgs.formats.yaml { }).generate "holyarrs.yaml" {
      version = 1;
      downloaders = [
        {
          name = "Torrent";
          secret.from_file = "/run/credentials/holyarrs.service/qbit";
        }
        { secret.from_file = "/run/direct"; }
        { secret.from_env = "OTHER_PASSWORD"; }
      ];
      sources = [ { api_key.from_file = "/run/credentials/holyarrs.service/indexer"; } ];
    };
  in
  builtins.readFile generated.environment.HOLYARRS_CONFIG_FILE == builtins.readFile expected;
# Updates are off, and the user may not turn them on.
assert env.HOLYARRS_UPDATES == "off";
# A % in an owner name is not a systemd specifier.
assert
  (svcOf {
    ownerName = "a%b";
    ownerPasswordFile = "/run/pw";
  }).environment.HOLYARRS_OWNER_NAME == "a%%b";
# A % in a variable reaches the program as it is: escaped for systemd.
assert (svcOf { environment.X = "50%"; }).environment.X == "50%%";
pkgs.runCommand "holyarrs-module-assertions" { } "touch $out"
