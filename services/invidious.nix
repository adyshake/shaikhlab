{
  config,
  lib,
  pkgs,
  vars,
  ...
}: let
  domain = "invidious.adnanshaikh.com";
  stateDir = "/var/lib/invidious";
  cacheDir = "${stateDir}/companion-cache";
  companionKey = "${stateDir}/companion_key";
  companionEnv = "${stateDir}/companion.env";
  companionSettings = "${stateDir}/companion.json";
  companionImage = "quay.io/invidious/invidious-companion:latest";

  proxyExtraConfig = ''
    proxy_buffering off;
    proxy_http_version 1.1;
    proxy_set_header Connection "";
    proxy_read_timeout 3600s;
    proxy_send_timeout 3600s;
  '';
in {
  imports = [
    ./_nginx.nix
  ];

  # The module turns on DynamicUser, which wants to move this directory
  # under /var/lib/private. It is a bind mount, so that move fails.
  users.users.invidious = {
    isSystemUser = true;
    group = "invidious";
    home = stateDir;
  };
  users.groups.invidious = {};

  # The Crystal app serves the website and the API. Companion is what
  # actually fetches playable streams; the old sig helper no longer works.
  # Companion publishes no version tags, so this tracks Quay's latest.
  services.invidious = {
    enable = true;
    address = "127.0.0.1";
    # 3000 is Grafana, 3001 is Forgejo.
    port = 3010;
    domain = domain;

    settings = {
      https_only = true;
      external_port = 443;
      # stateVersion is 23.11, which would pair user "kemal" with database
      # "invidious" and fail local provisioning.
      db.user = "invidious";
      db.dbname = "invidious";
      invidious_companion = [
        {
          private_url = "http://127.0.0.1:8282/companion";
          # Route video segments straight to companion via nginx instead
          # of double-hopping through the Crystal app on :3010.
          public_url = "https://${domain}/companion";
        }
      ];
      captcha_enabled = false;
      popular_enabled = false;
      admins = [vars.userName];
      # Video.js VHS defaults to 30s/60s ahead. 60s/120s buffers further
      # ahead without hitting browser MSE SourceBuffer quota eviction
      # (300s+ triggers QuotaExceededError stutter in Video.js VHS).
      videojs = {
        goal_buffer_length = 60;
        max_goal_buffer_length = 120;
      };
      # Blank homepage is the search page. An empty feed menu leaves both
      # slots on Search; the preferences form drops blank entries.
      default_user_preferences = {
        autoplay = true;
        continue_autoplay = false;
        related_videos = false;
        search_privacy = true;
        default_home = "";
        feed_menu = [];
        quality = "dash";
        quality_dash = "1080p";
        # Proxy streams through companion on svr1shaikh so YouTube's
        # IP-bound URLs keep working away from home / over Tailscale.
        local = true;
      };
    };

    extraSettingsFile = companionSettings;
  };

  # Companion key is 16 characters and must match on both sides. It stays
  # out of the store. Invidious generates its own hmac key beside this.
  systemd.services.invidious = {
    unitConfig.RequiresMountsFor = [stateDir];
    serviceConfig.DynamicUser = lib.mkForce false;
    preStart = lib.mkAfter ''
      if [[ ! -e ${companionKey} ]]; then
        ${pkgs.pwgen}/bin/pwgen 16 1 | tr -d '\n' > ${companionKey}
        chmod 0600 ${companionKey}
      fi
      key="$(tr -d '\n' < ${companionKey})"
      printf 'SERVER_SECRET_KEY=%s\n' "$key" > ${companionEnv}
      chmod 0600 ${companionEnv}
      ${pkgs.jq}/bin/jq -n --arg key "$key" '{invidious_companion_key: $key}' > ${companionSettings}
      chmod 0600 ${companionSettings}
    '';
  };

  virtualisation.podman.enable = true;
  virtualisation.oci-containers.backend = "podman";
  virtualisation.oci-containers.containers.invidious-companion = {
    image = companionImage;
    ports = ["127.0.0.1:8282:8282"];
    environmentFiles = [companionEnv];
    volumes = ["${cacheDir}:/var/tmp/youtubei.js:rw"];
    extraOptions = [
      "--read-only"
      "--cap-drop=ALL"
      "--security-opt=no-new-privileges"
      "--user=10001:10001"
    ];
  };

  systemd.services.podman-invidious-companion = {
    after = ["invidious.service"];
    unitConfig.RequiresMountsFor = [stateDir];
    serviceConfig.ExecStartPre = lib.mkAfter [
      "${pkgs.coreutils}/bin/install -d -m 0750 -o 10001 -g 10001 ${cacheDir}"
    ];
  };

  # Companion tracks :latest on Quay and /var/lib/containers is persisted,
  # so Podman otherwise never refreshes the image when YouTube changes
  # player/po_token handling. Pull nightly and restart only on a new digest.
  systemd.services.invidious-companion-update = {
    description = "Pull latest invidious-companion image and restart if updated";
    after = ["network-online.target" "podman-invidious-companion.service"];
    wants = ["network-online.target"];
    serviceConfig = {
      Type = "oneshot";
      ExecStart = pkgs.writeShellScript "invidious-companion-update" ''
        set -euo pipefail
        before="$(${pkgs.podman}/bin/podman image inspect --format '{{.Id}}' ${companionImage} 2>/dev/null || true)"
        ${pkgs.podman}/bin/podman pull -q ${companionImage}
        after="$(${pkgs.podman}/bin/podman image inspect --format '{{.Id}}' ${companionImage})"
        if [ "$before" != "$after" ]; then
          ${pkgs.systemd}/bin/systemctl restart podman-invidious-companion.service
          ${pkgs.podman}/bin/podman image prune -f >/dev/null || true
        fi
      '';
    };
  };

  systemd.timers.invidious-companion-update = {
    description = "Nightly check for invidious-companion container updates";
    wantedBy = ["timers.target"];
    timerConfig = {
      OnCalendar = "*-*-* 04:30:00";
      Persistent = true;
      RandomizedDelaySec = "15m";
    };
  };

  # hmac key, companion key, and the companion's player cache. Root is tmpfs.
  # Postgres for this app lives with the existing cluster on /data.
  # Container images live under /var/lib/containers, which is also tmpfs.
  environment.persistence."/nix/persist".directories = [
    stateDir
    "/var/lib/containers"
  ];

  # Companion's outbound path is podman0. Without this, NixOS drops
  # the YouTube requests it is here to make.
  networking.firewall.trustedInterfaces = ["podman0"];

  services.nginx.virtualHosts.${domain} = {
    forceSSL = true;
    useACMEHost = "adnanshaikh.com";
    locations = {
      "/" = {
        recommendedProxySettings = true;
        proxyPass = "http://127.0.0.1:3010";
        extraConfig = proxyExtraConfig;
      };
      # No trailing slash on proxyPass: companion expects the /companion prefix.
      "/companion" = {
        recommendedProxySettings = true;
        proxyPass = "http://127.0.0.1:8282";
        extraConfig = proxyExtraConfig;
      };
    };
  };
}
