{
  config,
  pkgs,
  vars,
  ...
}: let
  domain = "git.adnanshaikh.com";
  # Grafana already binds 127.0.0.1:3000, so Forgejo lives on 3001.
  httpPort = 3001;
  # Built-in sshd so we don't have to introduce a `git` system user with an
  # AuthorizedKeysCommand on the host's port-22 sshd. Tailscale-only exposure
  # makes this safe; clones look like:
  #   ssh://git@git.adnanshaikh.com:2222/adnan/<repo>.git
  sshPort = 2222;

  # Extra commit-author emails to attach to the admin account so commits
  # authored as any of these resolve to user `adnan` in the UI. Primary stays
  # vars.userEmail (used for notifications).
  secondaryEmails = ["github@adnanshaikh.com" "automation@adnanshaikh.com"];
in {
  imports = [
    ./_acme.nix
    ./_nginx.nix
  ];

  # Rotated by editing sops + redeploying — the bootstrap unit below refreshes
  # the password from this secret on every activation.
  sops.secrets."forgejo-admin-password" = {
    owner = "forgejo";
    group = "forgejo";
  };

  services.forgejo = {
    enable = true;

    # State on the RAID5 volume so repos and the SQLite DB are protected by
    # mdadm + watched by services/drive-health.nix. Default would be
    # /var/lib/forgejo on the unprotected NVMe.
    stateDir = "/data/forgejo";

    lfs.enable = true;

    # SQLite is the implicit default and is sufficient for a single-user
    # homelab; revisit if usage ever justifies Postgres.

    settings = {
      server = {
        DOMAIN = domain;
        ROOT_URL = "https://${domain}/";
        HTTP_ADDR = "127.0.0.1";
        HTTP_PORT = httpPort;
        START_SSH_SERVER = true;
        SSH_PORT = sshPort;
        SSH_LISTEN_PORT = sshPort;
        BUILTIN_SSH_SERVER_USER = "git";
        LANDING_PAGE = "login";
      };
      service = {
        DISABLE_REGISTRATION = true;
        REQUIRE_SIGNIN_VIEW = true;
      };
      security = {
        INSTALL_LOCK = true;
        MIN_PASSWORD_LENGTH = 12;
      };
      session.COOKIE_SECURE = true;
      log.LEVEL = "Warn";
    };
  };

  # Bootstrap / reconcile the admin user from sops on every activation.
  # Idempotent: tries change-password first (covers "user already exists,
  # rotate password to current sops value"); falls back to create on first
  # deploy ever (or after wiping /data/forgejo).
  #
  # FORGEJO_WORK_DIR + FORGEJO_CUSTOM mirror what services/forgejo.service sets,
  # so the CLI discovers app.ini at $FORGEJO_CUSTOM/conf/app.ini without us
  # hard-coding the path.
  systemd.services.forgejo-admin-bootstrap = {
    description = "Reconcile Forgejo admin user from sops";
    after = ["forgejo.service"];
    requires = ["forgejo.service"];
    wantedBy = ["multi-user.target"];

    environment = {
      FORGEJO_WORK_DIR = config.services.forgejo.stateDir;
      FORGEJO_CUSTOM = config.services.forgejo.customDir;
    };

    serviceConfig = {
      Type = "oneshot";
      User = "forgejo";
      Group = "forgejo";
      RemainAfterExit = true;
      WorkingDirectory = config.services.forgejo.stateDir;
    };

    script = let
      forgejoBin = "${config.services.forgejo.package}/bin/forgejo";
      pwFile = config.sops.secrets."forgejo-admin-password".path;
      curlBin = "${pkgs.curl}/bin/curl";
      jqBin = "${pkgs.jq}/bin/jq";
      apiBase = "http://127.0.0.1:${toString httpPort}/api/v1";
      secondaryEmailsList = builtins.concatStringsSep " " secondaryEmails;
    in ''
      set -eu

      # Wait for forgejo to finish first-run DB init (migrations).
      for _ in $(seq 1 60); do
        if ${forgejoBin} admin user list >/dev/null 2>&1; then
          break
        fi
        sleep 1
      done

      PW=$(cat ${pwFile})

      # --must-change-password=false is critical: the default flips it back to
      # true on every rotation, which then 403s every /api/v1/user/* call with
      # "You must change your password" until it's cleared via the web UI.
      if ${forgejoBin} admin user change-password \
            --username "${vars.userName}" --password "$PW" \
            --must-change-password=false >/dev/null 2>&1; then
        echo "forgejo: refreshed password for ${vars.userName}"
      else
        ${forgejoBin} admin user create \
          --admin \
          --username "${vars.userName}" \
          --email   "${vars.userEmail}" \
          --password "$PW" \
          --must-change-password=false
        echo "forgejo: created admin ${vars.userName}"
      fi

      # Reconcile secondary commit-author emails. The forgejo CLI has no
      # email-management verbs, so we drive the REST API as the admin user.
      EXISTING=$(${curlBin} -sS --fail -u "${vars.userName}:$PW" \
        "${apiBase}/user/emails" | ${jqBin} -r '.[].email')
      for EMAIL in ${secondaryEmailsList}; do
        if printf '%s\n' "$EXISTING" | grep -qFx "$EMAIL"; then
          echo "forgejo: secondary email $EMAIL already present"
        else
          ${curlBin} -sS --fail -u "${vars.userName}:$PW" \
            -H 'Content-Type: application/json' \
            -X POST "${apiBase}/user/emails" \
            -d "{\"emails\":[\"$EMAIL\"]}" >/dev/null
          echo "forgejo: added secondary email $EMAIL"
        fi
      done
    '';
  };

  services.nginx.virtualHosts."${domain}" = {
    forceSSL = true;
    useACMEHost = "adnanshaikh.com";
    locations."/" = {
      recommendedProxySettings = true;
      proxyPass = "http://127.0.0.1:${toString httpPort}";
      extraConfig = ''
        # Stream large git pushes / LFS objects instead of buffering in tmpfs.
        client_max_body_size 512M;
        proxy_request_buffering off;
        # Long-running git ops (clone of a big repo, fetch with delta resolution).
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
      '';
    };
  };

  # Built-in SSH for git push/pull. Host sshd/initrd stay on :22 (WAN unlock).
  # 80/443 are already opened on tailscale0 by services/_acme.nix.
  networking.firewall.interfaces.tailscale0.allowedTCPPorts = [sshPort];
}
