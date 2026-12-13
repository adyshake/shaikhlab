{
  config,
  pkgs,
  ...
}: let
  # https://spotizerr-phoenix.readthedocs.io/en/latest/user/getting-started/
  # Compose publishes 7171 and runs Redis with REDIS_PASSWORD. This host
  # binds both to localhost and puts nginx in front, same as the other UIs.
  domain = "spotizerr.adnanshaikh.com";
  stateDir = "/var/lib/spotizerr";
  downloadsDir = "/data/fun/spotizerr/downloads";
  cacheFile = "${stateDir}/cache";
  envFile = "${stateDir}/env";
  # Podman looks this name up inside the image, which has no spotizerr
  # account. The numeric ids are the ones activation already assigned.
  runAs = "${toString config.users.users.spotizerr.uid}:${toString config.users.groups.spotizerr.gid}";

  # Personal-use defaults from upstream .env.example. Auth stays off;
  # the hostname is only in blocky, so it is LAN/Tailscale, not the tunnel.
  # SSO is off because no Google/GitHub client is configured.
  # Secrets (Redis password, JWT, admin password) are generated once into envFile.
  appEnv = {
    HOST = "127.0.0.1";
    REDIS_HOST = "127.0.0.1";
    REDIS_PORT = "6380";
    REDIS_DB = "0";
    EXPLICIT_FILTER = "false";
    UMASK = "0022";
    SKIP_SET_PERMISSIONS = "false";
    ENABLE_AUTH = "false";
    JWT_EXPIRATION_HOURS = "720";
    DEFAULT_ADMIN_USERNAME = "admin";
    DISABLE_REGISTRATION = "true";
    SSO_ENABLED = "false";
    SSO_BASE_REDIRECT_URI = "https://${domain}/api/auth/sso/callback";
    FRONTEND_URL = "https://${domain}";
    LOG_LEVEL = "info";
  };
in {
  imports = [
    ./_nginx.nix
  ];

  users.users.spotizerr = {
    isSystemUser = true;
    group = "spotizerr";
    uid = 983;
    extraGroups = ["media"];
  };
  users.groups.spotizerr.gid = 973;
  users.groups.media = {};

  # Credentials and Redis stay on the persisted root. Music files are
  # large, so they go on /data, beside the library but not inside it
  # (Navidrome only scans /data/fun/library/music).
  environment.persistence."/nix/persist".directories = [
    {
      directory = stateDir;
      user = "spotizerr";
      group = "spotizerr";
      mode = "0750";
    }
  ];

  systemd.tmpfiles.settings.spotizerr = {
    ${stateDir}.d = {
      user = "spotizerr";
      group = "spotizerr";
      mode = "0750";
    };
    "${stateDir}/data".d = {
      user = "spotizerr";
      group = "spotizerr";
      mode = "0750";
    };
    "${stateDir}/logs".d = {
      user = "spotizerr";
      group = "spotizerr";
      mode = "0750";
    };
    "${stateDir}/redis".d = {
      user = "root";
      group = "root";
      mode = "0750";
    };
    ${downloadsDir}.d = {
      user = "spotizerr";
      group = "media";
      mode = "2775";
    };
    # Compose mounts a file, not a directory. Podman creates a directory
    # if this is missing, and the mount then hides the app's cache.
    ${cacheFile}.f = {
      user = "spotizerr";
      group = "spotizerr";
      mode = "0640";
    };
  };

  # Tag 4.0.17 is the 2026-01-26 release `latest` also pointed at.
  # Compose runs as uid 1000; this uses the spotizerr system user instead.
  virtualisation.podman.enable = true;
  virtualisation.oci-containers.backend = "podman";
  virtualisation.oci-containers.containers = {
    spotizerr-redis = {
      image = "docker.io/library/redis:7-alpine";
      ports = ["127.0.0.1:6380:6379"];
      environmentFiles = [envFile];
      volumes = ["${stateDir}/redis:/data"];
      cmd = [
        "sh"
        "-c"
        "redis-server --requirepass \"$REDIS_PASSWORD\" --appendonly yes"
      ];
    };

    spotizerr = {
      image = "docker.io/spotizerrphoenix/spotizerr:4.0.17";
      user = runAs;
      environment = appEnv;
      environmentFiles = [envFile];
      dependsOn = ["spotizerr-redis"];
      extraOptions = ["--network=host"];
      volumes = [
        "${stateDir}/data:/app/data"
        "${downloadsDir}:/app/downloads"
        "${stateDir}/logs:/app/logs"
        "${cacheFile}:/app/.cache"
      ];
    };
  };

  systemd.services.spotizerr-init = {
    description = "Prepare Spotizerr directories and secrets";
    requiredBy = [
      "podman-spotizerr.service"
      "podman-spotizerr-redis.service"
    ];
    before = [
      "podman-spotizerr.service"
      "podman-spotizerr-redis.service"
    ];
    unitConfig.RequiresMountsFor = [stateDir downloadsDir];
    serviceConfig = {
      Type = "oneshot";
      RemainAfterExit = true;
    };
    script = ''
      install -d -m 0750 -o spotizerr -g spotizerr \
        ${stateDir} ${stateDir}/data ${stateDir}/logs
      install -d -m 0750 -o root -g root ${stateDir}/redis
      install -d -m 2775 -o spotizerr -g media ${downloadsDir}
      if [[ ! -f ${cacheFile} ]]; then
        install -m 0640 -o spotizerr -g spotizerr /dev/null ${cacheFile}
      fi
      if [[ ! -e ${envFile} ]]; then
        umask 077
        {
          printf 'REDIS_PASSWORD=%s\n' "$(${pkgs.pwgen}/bin/pwgen -s 32 1)"
          printf 'JWT_SECRET=%s\n' "$(${pkgs.pwgen}/bin/pwgen -s 48 1)"
          printf 'DEFAULT_ADMIN_PASSWORD=%s\n' "$(${pkgs.pwgen}/bin/pwgen -s 24 1)"
        } > ${envFile}
        chown root:root ${envFile}
        chmod 0400 ${envFile}
      fi
    '';
  };

  systemd.services.podman-spotizerr.unitConfig.RequiresMountsFor = [
    stateDir
    downloadsDir
  ];
  systemd.services.podman-spotizerr-redis.unitConfig.RequiresMountsFor = [stateDir];

  services.nginx.virtualHosts.${domain} = {
    forceSSL = true;
    useACMEHost = "adnanshaikh.com";
    locations."/" = {
      recommendedProxySettings = true;
      proxyWebsockets = true;
      proxyPass = "http://127.0.0.1:7171";
      extraConfig = ''
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
      '';
    };
  };
}
