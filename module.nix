{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.services.holyarrs;
  yaml = pkgs.formats.yaml { };

  # Secret files live outside the store, so their contents never land in it.
  secretPath = lib.types.pathWith {
    inStore = false;
    absolute = true;
  };

  configFile =
    if cfg.configFile != null then
      cfg.configFile
    else if cfg.settings != { } then
      yaml.generate "holyarrs.yaml" ({ version = 1; } // cfg.settings)
    else
      null;

  # A config file in the store is public anyway. One outside it may hold
  # secrets inline (a sops-nix template), so it goes in as a credential and
  # may stay owned by root. Nix path literals are refused by an assertion,
  # since using one copies the file into the world-readable store.
  configIsSecret =
    configFile != null
    && !(lib.isDerivation configFile)
    && !(lib.hasPrefix builtins.storeDir (toString configFile));
  configPath = toString configFile;

  # Secret files are handed over with LoadCredential, so they can stay owned
  # by root (sops-nix, agenix) and HolyArrs reads its own copy. LoadCredential
  # fails the start when a file is missing, which is right for these. The
  # owner password is not among them: see ExecStartPre.
  credentials =
    lib.optional (cfg.apiKeyFile != null) "api_key:${cfg.apiKeyFile}"
    ++ lib.optional configIsSecret "config.yaml:${configPath}"
    ++ lib.mapAttrsToList (name: path: "${name}:${path}") cfg.credentials;

  runDir = "/run/holyarrs";

  # Where the service's credentials are. from_file in the config file names
  # this folder; the admin command mounts its own credentials there too.
  credDir = "/run/credentials/holyarrs.service";

  # The variables of a run. For the service, % starts a systemd specifier,
  # so every value is escaped there and given as it is to the admin command;
  # both then see the same text. Updates are off even for a package built
  # with the updater in: Nix owns the version.
  pct = lib.replaceStrings [ "%" ] [ "%%" ];
  envFor =
    escape:
    lib.mapAttrs (_: v: if escape then pct v else v) (
      cfg.environment
      // lib.optionalAttrs (cfg.ownerName != null) {
        HOLYARRS_OWNER_NAME = cfg.ownerName;
        HOLYARRS_OWNER_PASSWORD_FILE = "${runDir}/owner_password";
      }
      // lib.optionalAttrs (cfg.apiKeyFile != null) { HOLYARRS_API_KEY_FILE = "${credDir}/api_key"; }
      // lib.optionalAttrs (cfg.apiKeyScopes != null) { HOLYARRS_API_KEY_SCOPES = cfg.apiKeyScopes; }
      // lib.optionalAttrs (configFile != null) {
        HOLYARRS_CONFIG_FILE = if configIsSecret then "${credDir}/config.yaml" else configPath;
      }
      // {
        HOLYARRS_UPDATES = "off";
      }
    );

  # Plugins may read /etc/ssl/certs through Landlock, which checks the path a
  # link points to. On NixOS the files there link into /nix/store, which
  # plugins may not read, so the service sees real files at that path instead.
  certs = pkgs.runCommand "holyarrs-ca-certificates" { } ''
    mkdir -p $out
    cp ${config.security.pki.caBundle} $out/ca-certificates.crt
    cp ${config.security.pki.caBundle} $out/ca-bundle.crt
  '';

  # -addr wants brackets around an IPv6 address.
  bare = lib.removePrefix "[" (lib.removeSuffix "]" cfg.listenAddress);
  addr =
    if lib.hasInfix ":" bare then "[${bare}]:${toString cfg.port}" else "${bare}:${toString cfg.port}";

  # The app's own commands (reset-owner, doctor, restore and the rest) need
  # the service's user, group, umask, config folder, variables and secrets,
  # and refuse root outside a container. A one-off systemd unit gives them
  # all of that, with its credentials mounted where the service has its own,
  # so from_file paths work whether the service runs or not.
  cliProps = [
    "User=${cfg.user}"
    "Group=${cfg.group}"
    "UMask=0002"
    "PrivateTmp=yes"
  ]
  ++ map (f: "EnvironmentFile=${f}") cfg.environmentFiles
  ++ map (c: "LoadCredential=${c}") credentials;
  cliEnv = lib.mapAttrsToList (n: v: "--setenv=${n}=${v}") (
    removeAttrs (envFor false) [
      "HOLYARRS_OWNER_NAME"
      "HOLYARRS_OWNER_PASSWORD_FILE"
    ]
  );
  cli = pkgs.writeShellScriptBin "holyarrs-cli" ''
    set -eu
    PATH=${
      lib.makeBinPath [
        pkgs.coreutils
        pkgs.systemd
      ]
    }
    cmd=''${1:-}
    [ $# -gt 0 ] && shift
    case "$cmd" in
      reset-owner | doctor | import-secrets) set -- -config ${lib.escapeShellArg cfg.dataDir} "$@" ;;
      restore)
        # Also while a restart is pending: that start would race the restore.
        state=$(systemctl show -p ActiveState --value holyarrs.service)
        if [ "$state" != inactive ] && [ "$state" != failed ]; then
          echo "holyarrs-cli: stop HolyArrs first: systemctl stop holyarrs" >&2
          exit 1
        fi
        set -- -config ${lib.escapeShellArg cfg.dataDir} "$@" ;;
      check-config) ;;
      *)
        echo "use: holyarrs-cli reset-owner|doctor|restore|import-secrets|check-config [flags]" >&2
        exit 2 ;;
    esac

    unit=holyarrs-cli-$$
    extra=()
    args=()
    file=
    delete=
    readable=
    for a in "$@"; do
      case "$a" in
        -delete | --delete) delete=1 ;;
        -allow-readable-file | --allow-readable-file) readable=1 ;;
      esac
    done
    # A file named with -file is read here, as root, from this folder, so it
    # may be root-only and relative.
    while [ $# -gt 0 ]; do
      case "$1" in
        -file | --file)
          [ $# -ge 2 ] || { echo "holyarrs-cli: $1 needs a path" >&2; exit 2; }
          f=$1 v=$2
          shift 2 ;;
        -file=* | --file=*) f=''${1%%=*} v=''${1#*=}; shift ;;
        *) args+=("$1"); shift; continue ;;
      esac
      file=$(realpath -e -- "$v") || { echo "holyarrs-cli: no such file: $v" >&2; exit 1; }
      if [ "$cmd" = import-secrets ]; then
        # The secrets file is checked here, where its real mode is, and
        # handed over as a private copy the command may delete; the original
        # goes once the run succeeds with -delete.
        if [ -z "$readable" ] && [ $(( 8#$(stat -L -c %a "$file") & 8#077 )) -ne 0 ]; then
          echo "holyarrs-cli: other users may read $file; run chmod 600 on it" >&2
          exit 2
        fi
        work=$(mktemp -d /run/holyarrs-cli.XXXXXX)
        trap 'rm -rf "$work"' EXIT
        install -m 0600 -o ${cfg.user} -g ${cfg.group} "$file" "$work/secrets.yaml"
        chown ${cfg.user}:${cfg.group} "$work"
        args+=("$f" "$work/secrets.yaml")
      else
        extra+=("--property=LoadCredential=cli-file:$file")
        args+=("$f" "${credDir}/cli-file")
      fi
    done

    if [ -t 0 ] && [ -t 1 ]; then io=--pty; else io=--pipe; fi
    status=0
    systemd-run --quiet --wait --collect "$io" \
      --unit="$unit" --service-type=exec \
      --property=BindReadOnlyPaths="/run/credentials/$unit.service:${credDir}" \
      ${
        lib.escapeShellArgs (map (p: "--property=${p}") cliProps ++ cliEnv)
      } ''${extra[@]+"''${extra[@]}"} \
      -- ${lib.getExe cfg.package} "$cmd" ''${args[@]+"''${args[@]}"} || status=$?
    if [ "$cmd" = import-secrets ] && [ -n "$delete" ] && [ -n "$file" ] && [ "$status" -eq 0 ]; then
      shred -u -- "$file" 2>/dev/null || rm -f -- "$file"
      echo "holyarrs-cli: deleted $file" >&2
    fi
    exit "$status"
  '';
in
{
  options.services.holyarrs = {
    enable = lib.mkEnableOption "HolyArrs, one app for shows, movies and music";

    package = lib.mkOption {
      type = lib.types.package;
      # Always this flake's build: it leaves the in-app updater out, which a
      # holyarrs from elsewhere may not.
      default = pkgs.callPackage ./package.nix { };
      defaultText = lib.literalMD "the package from this flake";
      description = "The HolyArrs package to run.";
    };

    user = lib.mkOption {
      type = lib.types.str;
      default = "holyarrs";
      description = "User HolyArrs runs as. Created when left at the default.";
    };

    group = lib.mkOption {
      type = lib.types.str;
      default = "holyarrs";
      description = ''
        Group HolyArrs runs as. Created when left at the default. Set it to the
        group that owns your downloads and Library folders, such as `media`.
      '';
    };

    dataDir = lib.mkOption {
      type = lib.types.pathWith {
        inStore = false;
        absolute = true;
      };
      default = "/var/lib/holyarrs";
      description = ''
        Config folder: databases, settings, the master key, backups and logs.
        Must be on a local disk.
      '';
    };

    listenAddress = lib.mkOption {
      type = lib.types.str;
      default = "";
      example = "127.0.0.1";
      description = ''
        Address to listen on. Empty means every address. Plugins call the
        app at `127.0.0.1`, so any other single address leaves plugins that
        use the app's API unable to reach it.
      '';
    };

    port = lib.mkOption {
      type = lib.types.port;
      default = 6262;
      description = "Port for the web app and the API.";
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = "Open {option}`services.holyarrs.port` in the firewall.";
    };

    ownerName = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "admin";
      description = ''
        Make this owner on the first start, so no browser is needed and nobody
        can claim a fresh install. An owner who exists is never changed.
        Needs {option}`services.holyarrs.ownerPasswordFile`.
      '';
    };

    ownerPasswordFile = lib.mkOption {
      type = lib.types.nullOr secretPath;
      default = null;
      example = "/run/secrets/holyarrs-owner";
      description = ''
        File holding the owner's password, at least 8 characters. Read only
        while there is no owner, so it may be removed after the first start.
        It may be owned by root.
      '';
    };

    apiKeyFile = lib.mkOption {
      type = lib.types.nullOr secretPath;
      default = null;
      example = "/run/secrets/holyarrs-api-key";
      description = ''
        File holding an API key the owner keeps, so scripts can call the API on
        a fresh install. Make one with
        `echo "hak_$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')"`.
        A new value in the file replaces the old key on the next start.
        It may be owned by root, and must exist at every start.

        Changing the owner's password in the app removes this key, and a
        removed key never comes back: HolyArrs then shows an error page in
        place of the app until the file has a new key and the service is
        restarted.
      '';
    };

    apiKeyScopes = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      example = "read";
      description = "Scopes of the key from {option}`services.holyarrs.apiKeyFile`. HolyArrs uses `all` when unset.";
    };

    settings = lib.mkOption {
      inherit (yaml) type;
      default = { };
      example = lib.literalExpression ''
        {
          version = 1;
          library_folders = [
            { path = "/srv/media/movies"; kind = "movie"; label = "Movies"; }
          ];
          downloaders = [{
            name = "qBittorrent";
            kind = "qbittorrent";
            url = "http://127.0.0.1:8080";
            username = "admin";
            secret.from_file = "/run/credentials/holyarrs.service/qbittorrent";
            allow_local_network = true;
          }];
        }
      '';
      description = ''
        The HolyArrs config file as Nix, applied at every start. It ends up
        in the Nix store, so keep secrets out of it: write
        `{ from_file = "/run/credentials/holyarrs.service/<name>"; }` with
        {option}`services.holyarrs.credentials`, or `{ from_env = "NAME"; }`
        with {option}`services.holyarrs.environmentFiles`. Needs an owner. See
        <https://github.com/HolyArrs/holyarrs/blob/main/docs/run/config-file.md>.
      '';
    };

    configFile = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.either lib.types.package (lib.types.pathWith { absolute = true; })
      );
      default = null;
      example = "/run/secrets/rendered/holyarrs.yaml";
      description = ''
        A YAML config file to use instead of
        {option}`services.holyarrs.settings`. A path outside the Nix store,
        such as a sops-nix template with secrets inline, goes in as a
        credential and may be owned by root. Give it as a string: a Nix path
        literal (`./holyarrs.yaml`) would copy it into the store, so it is
        refused; use `pkgs.writeText` for a public file.
      '';
    };

    environment = lib.mkOption {
      type = lib.types.attrsOf lib.types.str;
      default = { };
      example = {
        TZ = "Europe/Amsterdam";
        HOLYARRS_TRUSTED_PROXIES = "127.0.0.1";
      };
      description = ''
        Other HolyArrs environment variables. Use
        {option}`services.holyarrs.port` and
        {option}`services.holyarrs.listenAddress` rather than `HOLYARRS_PORT`
        or `HOLYARRS_ADDR`, which the service's `-addr` overrides.
      '';
    };

    ownerExists = lib.mkOption {
      type = lib.types.bool;
      default = false;
      description = ''
        Set once an owner exists that was made in the browser or with
        `reset-owner`, to drop the warnings about an API key or config file
        without {option}`services.holyarrs.ownerName`.
      '';
    };

    credentials = lib.mkOption {
      type = lib.types.attrsOf secretPath;
      default = { };
      example = {
        qbittorrent = "/run/secrets/qbittorrent";
      };
      description = ''
        Root-owned secret files to hand to HolyArrs, for `from_file` in
        {option}`services.holyarrs.settings`. Each one shows up as
        `/run/credentials/holyarrs.service/<name>`. A missing file stops the
        start.
      '';
    };

    environmentFiles = lib.mkOption {
      type = lib.types.listOf secretPath;
      default = [ ];
      description = ''
        Files of `NAME=value` lines, for values the config file reads with
        `from_env`. systemd reads them as root before the start.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = (cfg.ownerName == null) == (cfg.ownerPasswordFile == null);
        message = "services.holyarrs: set ownerName and ownerPasswordFile together.";
      }
      {
        assertion = !(cfg.environment ? HOLYARRS_ADDR || cfg.environment ? HOLYARRS_PORT);
        message = "services.holyarrs: use port and listenAddress, not HOLYARRS_ADDR or HOLYARRS_PORT in environment.";
      }
      {
        assertion = cfg.apiKeyScopes == null || cfg.apiKeyFile != null;
        message = "services.holyarrs: apiKeyScopes needs apiKeyFile.";
      }
      {
        assertion = !(builtins.isPath cfg.configFile);
        message = "services.holyarrs: give configFile as a string, not a Nix path: a path copies the file, secrets and all, into the world-readable store.";
      }
      {
        assertion = lib.all (n: builtins.match "[A-Za-z0-9_.-]+" n != null && n != "." && n != "..") (
          lib.attrNames cfg.credentials
        );
        message = "services.holyarrs: credentials names may use only letters, digits, '.', '_' and '-'.";
      }
      {
        assertion =
          !(cfg.credentials ? api_key || cfg.credentials ? "config.yaml" || cfg.credentials ? cli-file);
        message = "services.holyarrs: the credentials names api_key, config.yaml and cli-file are taken by the module.";
      }
      {
        assertion = !(cfg.configFile != null && cfg.settings != { });
        message = "services.holyarrs: set settings or configFile, not both.";
      }
    ];

    # An owner made in the browser is fine for these, so they only warn: on a
    # fresh install without ownerName, the key or config file stops the start
    # until someone signs in once.
    warnings =
      lib.optional (cfg.apiKeyFile != null && cfg.ownerName == null && !cfg.ownerExists) ''
        services.holyarrs: apiKeyFile is set without ownerName. On a fresh install HolyArrs then shows an error page in place of the setup wizard, so no owner can be made in the browser. Set ownerName and ownerPasswordFile, or start once without apiKeyFile and settings, make the owner, and set ownerExists.
      ''
      ++ lib.optional (configFile != null && cfg.ownerName == null && !cfg.ownerExists) ''
        services.holyarrs: settings or configFile is set without ownerName. On a fresh install HolyArrs then shows an error page in place of the setup wizard, so no owner can be made in the browser. Set ownerName and ownerPasswordFile, or start once without apiKeyFile and settings, make the owner, and set ownerExists.
      ''
      ++
        lib.optional
          (
            !lib.elem bare [
              ""
              "0.0.0.0"
              "::"
              "127.0.0.1"
              "localhost"
            ]
          )
          ''
            services.holyarrs: listenAddress is ${cfg.listenAddress}. Plugins call the app at 127.0.0.1, so plugins that use its API cannot reach it.
          '';

    environment.systemPackages = [ cli ];

    users.users = lib.mkIf (cfg.user == "holyarrs") {
      holyarrs = {
        isSystemUser = true;
        inherit (cfg) group;
        home = cfg.dataDir;
      };
    };
    users.groups = lib.mkIf (cfg.group == "holyarrs") { holyarrs = { }; };

    systemd.tmpfiles.settings."10-holyarrs".${cfg.dataDir}.d = {
      inherit (cfg) user group;
      mode = "0700";
    };

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall [ cfg.port ];

    systemd.services.holyarrs = {
      description = "HolyArrs";
      # Library folders may be network mounts.
      after = [
        "network-online.target"
        "remote-fs.target"
      ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      restartTriggers = lib.optional (configFile != null && !configIsSecret) configPath;

      environment = envFor true;

      serviceConfig = {
        User = cfg.user;
        Group = cfg.group;
        # The owner password may be removed after the first start, which
        # LoadCredential would refuse, so a root step copies it only when it
        # is there. Without it and without an owner, HolyArrs says why.
        ExecStartPre = lib.optional (cfg.ownerPasswordFile != null) (
          "+"
          + pkgs.writeShellScript "holyarrs-owner-password" ''
            ${pkgs.coreutils}/bin/rm -f ${runDir}/owner_password
            if [ -e ${lib.escapeShellArg cfg.ownerPasswordFile} ]; then
              ${pkgs.coreutils}/bin/install -m 0400 -o ${cfg.user} -g ${cfg.group} \
                ${lib.escapeShellArg cfg.ownerPasswordFile} ${runDir}/owner_password
            fi
          ''
        );
        ExecStart = lib.escapeShellArgs (
          map pct [
            (lib.getExe cfg.package)
            "-config"
            cfg.dataDir
            "-addr"
            addr
          ]
        );
        RuntimeDirectory = "holyarrs";
        RuntimeDirectoryMode = "0700";
        LoadCredential = credentials;
        EnvironmentFile = cfg.environmentFiles;
        BindReadOnlyPaths = [ "${certs}:/etc/ssl/certs" ];

        # A restart from the app and a backup restore exit with 75 and expect
        # to be started again; Shut down in the app exits with 0 and stays
        # down. A start that keeps failing is retried ever more slowly, up to
        # once a minute; a start limit would also refuse an admin's restarts.
        Restart = "on-failure";
        RestartSec = 3;
        RestartSteps = 5;
        RestartMaxDelaySec = 60;
        LimitNOFILE = 65536;

        # Plugins get memory, CPU and process caps from child cgroups of this
        # service, so the service's cgroup is handed to it. That is also why
        # ProtectControlGroups stays off: it makes /sys/fs/cgroup read-only.
        Delegate = "pids memory cpu";

        # Media and download folders live anywhere, so the file system stays
        # writable outside the system folders. /tmp is private: a downloader
        # that saves under /tmp is not seen.
        NoNewPrivileges = true;
        ProtectSystem = "full";
        PrivateTmp = true;
        PrivateDevices = true;
        ProtectKernelTunables = true;
        ProtectKernelModules = true;
        ProtectClock = true;
        ProtectHostname = true;
        LockPersonality = true;
        RestrictRealtime = true;
        RestrictSUIDSGID = true;
        RestrictAddressFamilies = [
          "AF_UNIX"
          "AF_INET"
          "AF_INET6"
          "AF_NETLINK"
        ];
        UMask = "0002";
      };
    };
  };
}
