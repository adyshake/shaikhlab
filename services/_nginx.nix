{
  imports = [./_acme.nix];

  services.nginx = {
    enable = true;
    recommendedTlsSettings = true;
    recommendedOptimisation = true;
    recommendedGzipSettings = true;

    # First matching TLS server was git.adnanshaikh.com, so unknown Host
    # headers (beancount after Fava was removed, typos, probes) served Forgejo.
    virtualHosts."_" = {
      default = true;
      addSSL = true;
      useACMEHost = "adnanshaikh.com";
      locations."/".return = "404";
    };
  };

  # nginx terminates every vhost, including jail origins. Cap it so a
  # public flood cannot take the rest of the host with it.
  # No MemoryHigh: request bodies buffered to /tmp are tmpfs pages, and with
  # swap off the kernel cannot reclaim them. Over MemoryHigh the worker
  # sleeps in reclaim forever and every HTTPS vhost times out (384M in
  # September, 2G in December). MemoryMax OOM-kills instead and
  # Restart=always brings nginx back in 10s. Vhosts that take large uploads
  # must set proxy_request_buffering off.
  # TimeoutStopSec: a reclaim-stuck worker ignores SIGTERM.
  systemd.services.nginx.serviceConfig = {
    MemoryMax = "3G";
    MemorySwapMax = "0";
    CPUQuota = "200%";
    TasksMax = 256;
    TimeoutStopSec = "15s";
  };
}
