# HolyArrs for Nix

A package and a NixOS module for [HolyArrs](https://github.com/HolyArrs/holyarrs), built from the release source: the web app with npm, the program with Go, no Docker image.

The module sets up the owner, an API key and the whole config file from your NixOS config, so a fresh machine comes up ready for scripts with no browser and no window where someone else can claim it. The owner and key from files are [HolyArrs#659](https://github.com/HolyArrs/holyarrs/issues/659) (PR #660, HolyArrs 1.3.2); the config file came in 1.4.0.

The in-app updater is built out (`noupdater`), and the module sets `HOLYARRS_UPDATES=off` in case you swap the package, so the program that runs is always the one Nix built. See [Going back a version](#going-back-a-version) before you roll back: a newer release may have changed the database.

Packaged version: **1.4.12**.

## Use it

```nix
{
  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    holyarrs.url = "github:bobberb/holyarrs-flake";
    holyarrs.inputs.nixpkgs.follows = "nixpkgs";
  };

  outputs = { nixpkgs, holyarrs, ... }: {
    nixosConfigurations.media = nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      modules = [
        holyarrs.nixosModules.default
        ./media.nix
      ];
    };
  };
}
```

`media.nix`:

```nix
{
  services.holyarrs = {
    enable = true;
    openFirewall = true;
    group = "media"; # the group that owns your downloads and Library folders;
                     # declare it (users.groups.media = { };) unless another module does

    ownerName = "admin";
    ownerPasswordFile = "/run/secrets/holyarrs-owner";
    apiKeyFile = "/run/secrets/holyarrs-api-key";

    settings = {             # version = 1 is added for you
      library_folders = [
        { path = "/srv/media/movies"; kind = "movie"; label = "Movies"; }
        { path = "/srv/media/tv"; kind = "show"; label = "TV"; }
      ];
      downloaders = [{
        name = "qBittorrent";
        kind = "qbittorrent";
        url = "http://127.0.0.1:8080";
        username = "admin";
        secret.from_credential = "qbittorrent";
        allow_local_network = true;
      }];
    };
    credentials.qbittorrent = "/run/secrets/qbittorrent"; # may be root-owned
  };
}
```

Then open `http://your-server:6262` and sign in as `admin`, or call the API with the key:

```sh
curl -H "X-Api-Key: $(cat /run/secrets/holyarrs-api-key)" http://your-server:6262/api/v1/auth/me
```

Check the `kind` values and every other key of `settings` against [Set up from a config file](https://github.com/HolyArrs/holyarrs/blob/1.4.12/docs/run/config-file.md); HolyArrs logs each line it adds, changes or refuses with `config file:` in front (`journalctl -u holyarrs`).

## Secrets

Every secret file may be owned by root with mode `0400`, as sops-nix and agenix leave them:

- `apiKeyFile` and each entry of `credentials` go in through systemd's `LoadCredential`. HolyArrs reads its own copy, and a missing file stops the start.
- `ownerPasswordFile` is copied in by a root step at each start, only when it is there, because HolyArrs needs it only until the owner exists. You may remove it after the first start.
- `environmentFiles` are read by systemd as root.

Make the key in the shape HolyArrs accepts (`hak_` and 32 random bytes in URL-safe base64); a placeholder is refused at start:

```sh
echo "hak_$(openssl rand -base64 32 | tr '+/' '-_' | tr -d '=')"
```

Keep other secrets out of `settings`, since it ends up in the Nix store. Point at them instead:

- `{ from_credential = "qbittorrent"; }` with `credentials.qbittorrent = "/run/secrets/qbittorrent";` for a file that may be owned by root;
- `{ from_file = "/run/secrets/x"; }` for a file the service user can read; or
- `{ from_env = "NAME"; }` with `environmentFiles = [ "/run/secrets/holyarrs.env" ];`.

Use `from_credential` only in Nix `settings`, anywhere HolyArrs accepts `from_file`, such as a Downloader's `secret` or a Source's `api_key`. It must be the only key in that value. The name refers to an entry in `credentials` and need not match the Downloader or Source name.

In the example above, the module writes `from_file: /run/credentials/holyarrs.service/qbittorrent` in the generated YAML. It leaves direct `from_file` paths and external YAML supplied through `configFile` unchanged.

What each start does:

- The owner is made only while there is none. Changing `ownerName` or the password file later changes nothing; use **My account**, or `sudo holyarrs-cli reset-owner`.
- Changing the owner's password in **My account** removes the file's key from HolyArrs too (the file stays as it is), and a removed key never comes back: HolyArrs shows an error page in place of the app until you put a new key in the file and run `systemctl restart holyarrs`. `reset-owner` removes every key; the next start makes the file's key again.
- A new value in the key file replaces the old key on the next start (`systemctl restart holyarrs`).
- Changing `settings` restarts the service on `nixos-rebuild switch`, and the new file is applied.
- On a fresh install, `settings` or `apiKeyFile` without `ownerName` shows an error page in place of the setup wizard, so no owner can be made in the browser. `nixos-rebuild` warns about it.
- A new value in a secret `configFile` or a `credentials` file is read at the next start; nothing restarts the service for it. Run `systemctl restart holyarrs`, or have your secrets tool restart it (sops-nix `restartUnits`).

## Options

| Option | Default | What it does |
|---|---|---|
| `enable` | `false` | Run HolyArrs. |
| `package` | this flake's | The package to run. |
| `user`, `group` | `holyarrs` | Who it runs as. Created when left at the default. |
| `dataDir` | `/var/lib/holyarrs` | Databases, settings, master key, backups, logs. Local disk only. |
| `listenAddress` | every address | Such as `127.0.0.1` behind a reverse proxy. Plugins call the app at `127.0.0.1`, so another single address breaks plugins that use its API (`nixos-rebuild` warns). |
| `port` | `6262` | Web app and API. |
| `openFirewall` | `false` | Open `port`. |
| `ownerName`, `ownerPasswordFile` | none | Make the owner on the first start. Set both or neither. |
| `apiKeyFile` | none | The owner's API key. Needs an owner: `ownerName`, or one made in the browser (then set `ownerExists`). |
| `apiKeyScopes` | unset (HolyArrs uses `all`) | Scopes of that key. Needs `apiKeyFile`. |
| `settings` | `{ }` | The config file, as Nix. |
| `configFile` | none | A YAML config file instead of `settings`. Outside the store (a sops-nix template with secrets inline) it goes in as a credential and may be owned by root. |
| `ownerExists` | `false` | Set once an owner exists that was made in the browser, to drop the warnings about a key or config file without `ownerName`. On a fresh install a key or config file without an owner replaces the setup wizard with an error page, so make the owner before adding them. |
| `environment` | `{ }` | Other variables, such as `TZ` or `HOLYARRS_TRUSTED_PROXIES`. Not `HOLYARRS_PORT` or `HOLYARRS_ADDR`: use `port` and `listenAddress`. Not `HOLYARRS_UPDATES`: it is always `off`. |
| `environmentFiles` | `[ ]` | `NAME=value` files, for `from_env`. Read by systemd as root. |
| `credentials` | `{ }` | Files for `from_credential`, available at `/run/credentials/holyarrs.service/<name>`. |

Wrong combinations stop `nixos-rebuild` with a message that names the options; risky ones warn.

## The app's own commands

`holyarrs-cli` runs them in a one-off systemd unit with the service's user, group, umask, `dataDir`, variables, environment files and credentials, so `check-config` finds the config file by itself, and `from_file` and `from_env` values resolve whether the service runs or not. Arguments go to HolyArrs untouched, in the folder you stand in, and HolyArrs opens any `-file` as the service user: that user must be able to read the file and enter its folder. It refuses to start from a folder the user cannot enter, such as `/root`; `cd /tmp` first. A `$NAME` in an argument stays as typed, and stopping the command (Ctrl-C, `kill`) stops the run. Run it as root:

```sh
sudo holyarrs-cli doctor
sudo holyarrs-cli reset-owner
sudo holyarrs-cli check-config                 # the service's own config file
sudo holyarrs-cli check-config -file new.yaml  # another one, readable by holyarrs
```

It takes `reset-owner`, `doctor`, `restore`, `import-secrets` and `check-config`, and refuses anything else, so it never starts a second server. `restore` refuses while the service runs; stop it first. For `import-secrets`, give the file to the service user and keep others out (`chown holyarrs`, `chmod 600`). HolyArrs then applies its own checks: it refuses links and files others may read, and `-delete` removes the file only after a real import that went fully well.

## Going back a version

Go back by pinning this flake's input to the earlier version, not with `nixos-rebuild switch --rollback`: that reverts every other change since, and the next switch with the same `flake.lock` brings the newer HolyArrs back, which changes the data again.

```sh
# in your system flake: point holyarrs.url at the earlier commit or tag, then
nix flake update holyarrs
sudo nixos-rebuild switch
```

Most releases leave the data alone, and the older version just starts. If the newer one changed the database, the older program refuses the data and shows a page in place of the app that offers to put back the copy HolyArrs made before that update. The page asks for a one-time code from the log: `journalctl -u holyarrs | grep 'one-time code'`. Or from the command line:

```sh
sudo systemctl stop holyarrs
sudo holyarrs-cli restore -pre-update   # the newest pre-update copy this older program can read
sudo systemctl start holyarrs
```

Anything changed since that update is not in the copy; the newer data moves to `backups/before-restore-<time>/`, so nothing is lost. See [Updates](https://github.com/HolyArrs/holyarrs/blob/1.4.12/docs/run/updates.md) and [Backups](https://github.com/HolyArrs/holyarrs/blob/1.4.12/docs/run/backups.md).

## The service

- Runs as its own user, never root, with `Restart=on-failure`. **Restart** in the app and a backup restore exit with 75, and systemd starts HolyArrs again. **Shut down** exits with 0 and stays down, unlike Docker's `unless-stopped`; `systemctl start holyarrs` brings it back. A start that keeps failing is retried ever more slowly, up to once a minute.
- The file system stays writable outside the system folders, so media and downloads can live anywhere the user can write. `/tmp` is private to the service, so a downloader that saves under `/tmp` is not seen.
- The service's cgroup is delegated (`pids memory cpu`), so HolyArrs can cap each plugin's memory, CPU and process count.
- Plugins run under Landlock, which may read `/etc/ssl/certs`. On NixOS the files there link into `/nix/store`, which a plugin may not read, so the service gets a copy of the CA bundle at that path. Without it, every plugin's HTTPS call fails.
- Keep a copy of `<dataDir>/holyarrs.key` (`/var/lib/holyarrs/holyarrs.key` by default). Backups do not hold it.

## Check it

```sh
nix flake check -L
```

This runs:

- `checks.<system>.package`: the build, with the upstream tests for the owner and key from files (`internal/accounts`, `TestEnv*`) and for the config file and `check-config` (`cmd/holyarrs`, `TestConfigFile*`, `TestCheckConfig*`), about a minute.
- `checks.<system>.assertions`: every wrong option combination fails or warns with its message, and the service gets the right credentials, variables, restart policy and listen address (IPv6 too). No VM.
- `checks.<system>.nixos`: two VMs. One boots from a root-only `configFile` outside the store. The other boots with root-owned secrets and checks that:
  - the owner is made with no browser, the key works and a wrong one gets 401;
  - the `settings` Library folders, a Downloader whose password comes through `credentials` and `from_credential`, and a Source whose key comes through `environmentFiles` and `from_env` all exist;
  - the service runs as `holyarrs` and holds its cgroup, and the app reports plugins can run with the file lock, the network lock and the caps;
  - a plugin's Landlock sandbox can read the CA bundle, and cannot without this module's copy;
  - the in-app updater reports off and locked (the `noupdater` build; that the module also sets `HOLYARRS_UPDATES=off` is an eval check);
  - `holyarrs-cli` runs `doctor` with the service's user, group and umask, refuses other commands, finds the config file, reads a `-file` given relative, runs twice at once, works with the service stopped, runs `reset-owner --code`, refuses `restore` while the service runs, keeps a `$NAME` argument as typed (an environment file's secret is not filled in), names a folder the service user cannot enter, and stops its run when killed;
  - `import-secrets` through `holyarrs-cli` keeps HolyArrs's own checks: a file others may read and a link are refused and kept, a dry run with `-delete` keeps the file, a real run sets the value (a second run says `unchanged`) and deletes the file;
  - the password file may be removed after the first start;
  - **Restart** in the app comes back, **Shut down** stays down;
  - a restart changes nothing, and a new key in the file replaces the old one.

## Move to a new release

```sh
./update.sh          # the newest release tag
./update.sh 1.4.2    # or a given one
nix flake check -L
```

It sets the version, fills in the source, npm and Go module hashes, and stops if the release needs a newer Go than the build has. On any failure it puts `package.nix` back as it was. `package.nix` carries a Go 1.27.5 override because nixpkgs has 1.27.4; it drops out by itself once nixpkgs catches up.

## Not covered

- Only `x86_64-linux` is tested. `aarch64-linux` is listed and should build, but no one has run it.
- The package build runs only the upstream tests this flake leans on; the full suite takes over 25 minutes and starts browsers.
- No plugin is installed in the VM test. The sandbox's Landlock read is checked with `landrun` under the same rule, not with a real plugin.
- Language packs other than English install from inside the app, as with every HolyArrs build.
