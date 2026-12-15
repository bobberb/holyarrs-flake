# Starts HolyArrs with no browser: the owner, an API key and a Library folder
# all come from the NixOS config, as described in HolyArrs/holyarrs#659.
{ module }:
let
  key1 = "hak_8IWJEdjlREiDPN2rL8TvHtc4dB51m1Ba82H_8Egg5og";
  key2 = "hak_U69V2UcC1fHNiufTNtjNT-PUSPmuGMhiBDrYiKf1DVU";
in
{
  name = "holyarrs";

  nodes.machine =
    { pkgs, ... }:
    let
      # Reads the CA bundle under Landlock the way a plugin's sandbox does: the
      # path /etc/ssl/certs may be read, and of the store only cat's own
      # closure, which holds no certificates.
      landlockCat = pkgs.writeShellScriptBin "landlock-read-certs" ''
        args=()
        while read -r p; do args+=(--rox "$p"); done < ${
          pkgs.closureInfo { rootPaths = [ pkgs.coreutils ]; }
        }/store-paths
        exec ${pkgs.landrun}/bin/landrun "''${args[@]}" --ro /etc/ssl/certs -- \
          ${pkgs.coreutils}/bin/cat /etc/ssl/certs/ca-certificates.crt
      '';
    in
    {
      imports = [ module ];
      environment.systemPackages = [
        landlockCat
        pkgs.util-linux
      ];
      virtualisation.memorySize = 2048;

      # Root-owned, as sops-nix or agenix leave them; a copy, not a store
      # link, so the test can put a new key in place.
      environment.etc."holyarrs/owner".text = "correct horse battery\n";
      environment.etc."holyarrs/owner".mode = "0400";
      environment.etc."holyarrs/api-key".text = "${key1}\n";
      environment.etc."holyarrs/api-key".mode = "0400";
      # Secrets the config file reads: one through credentials and from_file,
      # one through environmentFiles and from_env. Both root-only.
      environment.etc."holyarrs/qbit".text = "qbit-password\n";
      environment.etc."holyarrs/qbit".mode = "0400";
      environment.etc."holyarrs/env".text = "PROWLARR_KEY=0123456789abcdef0123456789abcdef\n";
      environment.etc."holyarrs/env".mode = "0400";

      systemd.tmpfiles.settings."10-media" =
        let
          dir.d = {
            user = "holyarrs";
            group = "holyarrs";
            mode = "0775";
          };
        in
        {
          "/srv/media/movies" = dir;
          "/srv/media/tv" = dir;
        };

      services.holyarrs = {
        enable = true;
        openFirewall = true;
        ownerName = "admin";
        ownerPasswordFile = "/etc/holyarrs/owner";
        apiKeyFile = "/etc/holyarrs/api-key";
        # all leaves out control, which Restart and Shut down need.
        apiKeyScopes = "all,control";
        credentials.qbit = "/etc/holyarrs/qbit";
        environmentFiles = [ "/etc/holyarrs/env" ];
        settings = {
          downloaders = [
            {
              name = "qBittorrent";
              kind = "qbittorrent";
              url = "http://127.0.0.1:8080";
              username = "admin";
              secret.from_file = "/run/credentials/holyarrs.service/qbit";
              allow_local_network = true;
            }
          ];
          sources = [
            {
              name = "Prowlarr";
              format = "torznab";
              url = "http://127.0.0.1:9696/1/api";
              api_key.from_env = "PROWLARR_KEY";
              allow_local_network = true;
            }
          ];
          library_folders = [
            {
              path = "/srv/media/movies";
              kind = "movie";
              label = "Movies";
            }
            {
              path = "/srv/media/tv";
              kind = "show";
              label = "TV";
            }
          ];
        };
      };
    };

  # A config file outside the store, root-owned 0400, as a sops-nix template
  # leaves it: it goes in as a credential.
  nodes.secretconfig =
    { ... }:
    {
      imports = [ module ];
      environment.etc."holyarrs/owner".text = "correct horse battery\n";
      environment.etc."holyarrs/owner".mode = "0400";
      environment.etc."holyarrs/config.yaml" = {
        mode = "0400";
        text = ''
          version: 1
          library_folders:
            - path: /srv/media/movies
              kind: movie
              label: Movies
        '';
      };
      systemd.tmpfiles.settings."10-media"."/srv/media/movies".d = {
        user = "holyarrs";
        group = "holyarrs";
        mode = "0775";
      };
      services.holyarrs = {
        enable = true;
        ownerName = "admin";
        ownerPasswordFile = "/etc/holyarrs/owner";
        configFile = "/etc/holyarrs/config.yaml";
      };
    };

  testScript = ''
    import json
    import re

    def api(path, key):
        return machine.succeed(
            f"curl -s -o /tmp/body -w '%{{http_code}}' -H 'X-Api-Key: {key}' http://127.0.0.1:6262{path}"
        ).strip()

    def wait_up():
        machine.wait_for_unit("holyarrs.service")
        machine.wait_for_open_port(6262)
        machine.wait_until_succeeds("curl -sf http://127.0.0.1:6262/ >/dev/null", timeout=120)

    start_all()

    with subtest("a root-only config file outside the store is applied"):
        secretconfig.wait_for_unit("holyarrs.service")
        secretconfig.wait_until_succeeds("journalctl -u holyarrs | grep -q 'config file: 1 added'", timeout=120)

    wait_up()

    with subtest("the owner is made at start, with no browser"):
        machine.wait_until_succeeds("journalctl -u holyarrs | grep -q 'first-run setup made the owner'")
        assert api("/api/v1/auth/me", "${key1}") == "200"
        me = json.loads(machine.succeed("cat /tmp/body"))
        assert me["name"] == "admin", me
        assert me["role"] == "owner", me

    with subtest("a wrong key is refused"):
        assert api("/api/v1/auth/me", "hak_wrong") == "401"

    with subtest("the config file's Library folders are there"):
        assert api("/api/v1/library-folders", "${key1}") == "200"
        body = machine.succeed("cat /tmp/body")
        assert "/srv/media/movies" in body, body
        assert "/srv/media/tv" in body, body

    with subtest("the service runs as its own user, not root"):
        machine.succeed("test \"$(stat -c %U /var/lib/holyarrs)\" = holyarrs")
        machine.succeed("ps -o user= -C holyarrs | grep -qx holyarrs")

    with subtest("plugins get cgroup caps, the file lock and the network lock"):
        cg = "/sys/fs/cgroup/system.slice/holyarrs.service"
        machine.succeed(f"test \"$(stat -c %U {cg})\" = holyarrs")
        # HolyArrs moves itself into a leaf of its own once it holds the cgroup.
        machine.succeed(f"grep -qx \"$(systemctl show -p MainPID --value holyarrs)\" {cg}/holyarrs-app/cgroup.procs")
        machine.succeed("journalctl -u holyarrs | grep -q 'listening on'")
        machine.fail("journalctl -u holyarrs | grep -q 'this system cannot'")
        assert api("/api/v1/plugins", "${key1}") == "200"
        p = json.loads(machine.succeed("cat /tmp/body"))
        assert p["can_run"] and not p["no_file_lock"] and not p["no_net_lock"] and not p["no_caps"], p

    with subtest("plugins can read the CA certificates under Landlock"):
        pid = machine.succeed("systemctl show -p MainPID --value holyarrs").strip()
        # The service's view: the certificates are real files, not store links.
        out = machine.succeed(f"nsenter -t {pid} -m landlock-read-certs | grep -c 'BEGIN CERTIFICATE'")
        assert int(out) > 50, out
        # The control: the host view, where they link into the store, is refused.
        machine.fail("landlock-read-certs")

    with subtest("the admin command runs as the service user, on its folder"):
        # The VM has no internet, so doctor's two network checks fail; every
        # other check, on the service's own folder, must pass.
        _, out = machine.execute("holyarrs-cli doctor")
        assert "OK    /var/lib/holyarrs: mode drwx------" in out, out
        assert "OK    in a container: no" in out, out
        fails = [l for l in out.splitlines() if l.strip().startswith("FAIL")]
        assert all("api.holyarrs.com" in l for l in fails), fails
        assert re.search(r"\b0 WARN", out), out
        # The same umask and group as the service.
        uid = machine.succeed("id -u holyarrs").strip()
        gid = machine.succeed("id -g holyarrs").strip()
        assert re.search(rf"OK +running as {uid}:{gid}, groups {gid}, umask 0002", out), out
        machine.fail("holyarrs-cli serve")
        # check-config finds the service's config file by itself.
        out = machine.succeed("holyarrs-cli check-config 2>&1")
        assert "check-config: the file reads well" in out, out
        # Another file, named relative to where the admin stands. The
        # service user opens it, so it must be able to read it.
        machine.succeed("install -d -m 0700 -o holyarrs -g holyarrs /srv/import")
        machine.succeed("printf 'version: 1\\n' > /srv/import/extra.yaml && chown holyarrs /srv/import/extra.yaml")
        out = machine.succeed("cd /srv/import && holyarrs-cli check-config -file extra.yaml 2>&1")
        assert "check-config: the file reads well" in out, out
        # $NAME in an argument stays as typed: systemd does not fill it in
        # from the environment file.
        status, out = machine.execute("cd /tmp && holyarrs-cli check-config -file '$PROWLARR_KEY' 2>&1")
        assert status != 0 and "$PROWLARR_KEY" in out and "0123456789abcdef" not in out, out
        # A folder the service user cannot enter is named, not a silent 200.
        status, out = machine.execute("cd /root && holyarrs-cli doctor 2>&1")
        assert status == 1 and "cannot enter /root" in out, out
        # A TERM to the wrapper stops its unit at once.
        machine.succeed("cd /tmp && (sleep 100 | holyarrs-cli reset-owner >/dev/null 2>&1 & echo $! > /tmp/cli.pid)")
        machine.wait_until_succeeds("systemctl list-units --no-legend 'holyarrs-cli-*' | grep -q running")
        machine.succeed("kill -TERM $(cat /tmp/cli.pid)")
        machine.wait_until_succeeds("! systemctl list-units --no-legend 'holyarrs-cli-*' | grep -q .", timeout=15)
        # Two at once.
        machine.succeed("holyarrs-cli check-config & holyarrs-cli check-config; wait")

    with subtest("the config file's secrets were read"):
        assert api("/api/v1/downloaders", "${key1}") == "200"
        assert "qBittorrent" in machine.succeed("cat /tmp/body")
        assert api("/api/v1/sources", "${key1}") == "200"
        assert "Prowlarr" in machine.succeed("cat /tmp/body")

    # This shows the noupdater build at work: with the tag, the app reports
    # the updater off and locked before it reads HOLYARRS_UPDATES. That the
    # module also sets the variable is checked in checks-assertions.nix.
    with subtest("the in-app updater is off and locked"):
        assert api("/api/v1/app/update/install", "${key1}") == "200"
        u = json.loads(machine.succeed("cat /tmp/body"))
        assert u["available"] is False and u["mode"] == "off" and u["mode_locked"] is True, u
        assert u["source"] == "image", u

    with subtest("reset-owner --code works while HolyArrs runs"):
        out = machine.succeed("holyarrs-cli reset-owner --code 2>/dev/null").strip()
        assert out, "no code printed"

    with subtest("the admin command works with HolyArrs stopped"):
        machine.systemctl("stop holyarrs")
        out = machine.succeed("holyarrs-cli check-config 2>&1")
        assert "check-config: the file reads well" in out, out

    with subtest("import-secrets keeps HolyArrs's own checks on the file"):
        d = "/srv/import"
        body = "version: 1\\ntrakt:\\n  client_id: 0123456789abcdef0123456789abcdef\\n"
        def secrets(name, mode):
            machine.succeed(f"printf '{body}' > {d}/{name} && chown holyarrs {d}/{name} && chmod {mode} {d}/{name}")
        def imp(args):
            return machine.execute(f"cd {d} && holyarrs-cli import-secrets {args} 2>&1")
        # Readable by others: refused, kept.
        secrets("open.yaml", "644")
        status, out = imp("-file open.yaml -delete")
        assert status != 0 and "chmod 600" in out, out
        machine.succeed(f"test -e {d}/open.yaml")
        # A link: refused, and neither it nor its target is touched.
        secrets("target.yaml", "600")
        machine.succeed(f"ln -s target.yaml {d}/link.yaml")
        status, out = imp("-file link.yaml -delete")
        assert status != 0 and "is a link" in out, out
        machine.succeed(f"test -L {d}/link.yaml && test -s {d}/target.yaml")
        # A dry run with -delete changes nothing and keeps the file.
        secrets("s.yaml", "600")
        status, out = imp("-file s.yaml -dry-run -delete")
        assert status == 0 and "dry run: nothing was changed" in out, out
        machine.succeed(f"test -s {d}/s.yaml")
        # The real run sets the value and deletes the file.
        status, out = imp("-file s.yaml -delete")
        assert status == 0 and "overwritten with zeros and deleted" in out, out
        machine.fail(f"test -e {d}/s.yaml")
        # The value is in: a second run finds it unchanged.
        secrets("again.yaml", "600")
        status, out = imp("-file again.yaml")
        assert status == 0 and "unchanged" in out, out
        machine.systemctl("start holyarrs")
        wait_up()

    with subtest("restore refuses while HolyArrs runs"):
        status, out = machine.execute("holyarrs-cli restore 2>&1")
        assert status != 0 and "stop HolyArrs first" in out, out

    with subtest("the password file may go after the first start"):
        machine.succeed("rm /etc/holyarrs/owner")
        machine.systemctl("restart holyarrs")
        wait_up()
        assert api("/api/v1/auth/me", "${key1}") == "200"

    def app_exit(how):
        # The app asks to confirm: {} gives an id, which the second call sends.
        post = f"curl -s -X POST -H 'X-Api-Key: ${key1}' -H 'Content-Type: application/json' http://127.0.0.1:6262/api/v1/app/{how}"
        ask = json.loads(machine.succeed(f"{post} -d '{{}}'"))
        assert "confirm" in ask, ask
        machine.succeed(f"{post} -d '{{\"confirm\": \"{ask['confirm']}\"}}'")

    with subtest("Restart in the app (exit 75) is started again"):
        before = machine.succeed("systemctl show -p MainPID --value holyarrs").strip()
        app_exit("restart")
        machine.wait_until_succeeds(f"test \"$(systemctl show -p MainPID --value holyarrs)\" != {before}")
        machine.wait_until_succeeds("test \"$(systemctl show -p MainPID --value holyarrs)\" != 0")
        wait_up()

    with subtest("Shut down in the app stays down"):
        app_exit("shutdown")
        machine.wait_until_succeeds("systemctl show -p ActiveState --value holyarrs | grep -qx inactive")
        machine.succeed("sleep 6")
        machine.succeed("systemctl show -p ActiveState --value holyarrs | grep -qx inactive")
        machine.systemctl("start holyarrs")
        wait_up()

    with subtest("a restart keeps the owner and the key"):
        machine.systemctl("restart holyarrs")
        wait_up()
        assert api("/api/v1/auth/me", "${key1}") == "200"

    with subtest("a new key in the file replaces the old one"):
        machine.succeed("printf '%s\\n' '${key2}' > /etc/holyarrs/api-key")
        machine.systemctl("restart holyarrs")
        wait_up()
        assert api("/api/v1/auth/me", "${key2}") == "200"
        assert api("/api/v1/auth/me", "${key1}") == "401"
  '';
}
