{ config, ... }:
{
  imports = [ ./omp/index-repo.nix ];
  # ChromaDB vector database for semantic code search.
  # Used by omp's `chroma` MCP server on client machines.
  # Runs as a DynamicUser systemd service, state under /var/lib/chromadb.
  # Bound to the LAN IP (not 0.0.0.0): the API is unauthenticated and must not be
  # reachable on the server's public interface. LAN clients reach 192.168.1.2:8000.
  services.chromadb = {
    enable = true;
    host = config.services.index-repo.host;
    port = config.services.index-repo.port;
    openFirewall = true;
  };

  # LAN IP is DHCP-assigned; order after network-online so bind() to 192.168.1.2
  # doesn't race the lease at boot (upstream unit only waits for network.target).
  systemd.services.chromadb = {
    after = [ "network-online.target" ];
    wants = [ "network-online.target" ];
    unitConfig.RequiresMountsFor = [ "/var/lib/private/chromadb" ];
  };

  fileSystems."/var/lib/private/chromadb" = {
    device = "/drive/state/chromadb";
    fsType = "none";
    options = [
      "bind"
      "nofail"
      "x-systemd.requires=zfs-mount.service"
    ];
  };
}
