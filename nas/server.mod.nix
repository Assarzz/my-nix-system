/*
  Imperative steps: create the cloudflare token file for the acme certificate (see "Real certificate from Let's Encrypt").
  You can reference data directories from the different services in the backup mod file if you want to back them up. This is not done automatically.
*/
let

  conf = import ./conf.nix;
  serverIP = conf.nasIP;
  servicesDataDir = conf.nasMountPoint;

  domain = conf.nasDomain;
  host = subdomain: "${subdomain}.${domain}";

  # Each service is reached at <subdomain>.${domain}, ports can be changed here.
  subdomains = {
    "jellyfin" = "8096"; # default jellyfin port
    "kavita" = "8081";
    "forgejo" = "8082";
    "qbittorrent" = "8080";
    "komga" = "8085";
    "vaultwarden" = "8222";
    "audiobookshelf" = "8083";
  };
  excludeFromAutoGen = [
    "qbittorrent"
  ];

  # Every virtual host uses the same wildcard certificate and redirects http to https.
  proxyTo = target: {
    useACMEHost = domain;
    forceSSL = true;

    # If you include extra after the domain name, you can add extra functionality. "/" is a catch all.
    locations."/" = {
      # This tells nginx to proxy instead of for example redirect or serve static files.
      proxyPass = target;
      proxyWebsockets = true; # needed if you need to use WebSocket
      extraConfig =
        # required when the target is also TLS server with multiple hosts
        "proxy_ssl_server_name on;"
        +
          # required when the server wants to use HTTP Authentication
          "proxy_pass_header Authorization;";
    };
  };
in
{
  insomniac.modules = [

    # dns server
    {
      # Clients connect to the dns server over these ports
      networking.firewall.allowedTCPPorts = [ 53 ];
      networking.firewall.allowedUDPPorts = [ 53 ];

      services.dnsmasq = {
        enable = true;
        alwaysKeepRunning = true;

        settings = {
          # Answers ${domain} and all its subdomains locally with the lan ip, so devices at home don't need tailscale. Queries for it are never forwarded.
          address = "/${domain}/${conf.nasIP}";
          cache-size = 500;

          server = [
            "8.8.8.8" # google dns server
            "1.1.1.1" # cloudflare dns server
          ];
        };
      };

    }

    # nginx server
    (
      { lib, ... }:
      {
        # A benefit of using a reverse proxy is that i only need to expose these ports on the firewall because all requests to server services go via nginx, and then over localhost to reach the services.
        networking.firewall.allowedTCPPorts = [
          80
          443
        ];

        services.nginx = {
          enable = true;
          recommendedProxySettings = true;
          recommendedTlsSettings = true;

          # virtual hosts that dont require any custom configuration.
          # Explanation for how nginx know what request to send to which port : so even though all the domains get turned into the same ip, after the browser has received the ip from the dns server of the specified domain it THEN creates its finished request to the nginx server in which the originally specified domain is included as the Host header, which presumably nginx maps to virtualHosts.
          virtualHosts = lib.mapAttrs' (
            subdomain: port: lib.nameValuePair (host subdomain) (proxyTo "http://127.0.0.1:${port}")
          ) (lib.filterAttrs (name: _: !builtins.elem name excludeFromAutoGen) subdomains);
        };
      }
    )

    # Real certificate from Let's Encrypt
    # Imperative step: create /var/lib/secrets/acme-cloudflare.env (owned by root, chmod 600) containing
    # CLOUDFLARE_DNS_API_TOKEN=<token with Zone.DNS:Edit and Zone.Zone:Read for dreamsof.net>
    {
      security.acme = {
        acceptTerms = true;
        defaults.email = conf.acmeEmail;

        # One wildcard certificate for all services. It also keeps the service names out of the public certificate transparency logs.
        # DNS-01 challenge: lego proves ownership by creating a TXT record through the cloudflare api, so let's encrypt never needs to reach the nas.
        certs.${domain} = {
          domain = "*.${domain}";
          dnsProvider = "cloudflare";
          environmentFile = "/var/lib/secrets/acme-cloudflare.env";
          # The local dnsmasq answers ${domain} itself, so lego must check the TXT record with a public resolver.
          dnsResolver = "1.1.1.1:53";
          group = "nginx"; # so nginx can read the certificate
        };
      };
    }

    # Vaultwarden service
    ({lib, pkgs, config, ...}: {
    services.vaultwarden = {
      enable = true;
      backupDir = "/var/local/vaultwarden/backup";
      config = {
        # Refer to https://github.com/dani-garcia/vaultwarden/blob/main/.env.template
        DOMAIN = "https://${host "vaultwarden"}";
        SIGNUPS_ALLOWED = true; # Set to false after creating your account

        # Rocket is the name of the underlying tool for configuring these things
        ROCKET_ADDRESS = "127.0.0.1";
        ROCKET_PORT = lib.toInt subdomains."vaultwarden";

      };
    };

    # backup-vaultwarden.timer runs daily at 23:00 and writes consistent SQLite backups to backupDir
    services.borgbackup.jobs.nas.paths = [
      config.services.vaultwarden.backupDir
    ];
    systemd.services.backup-vaultwarden.onFailure = [ "notify-failure@%n.service" ];

    })

    # jellyfin server
    (
      { config, pkgs, ... }:
      {

        # 2. CRITICAL FOR N100: Enable firmware loading to prevent GuC errors
        hardware.enableAllFirmware = true;

        # 3. Tell the system to use the modern Intel iHD driver
        systemd.services.jellyfin.environment.LIBVA_DRIVER_NAME = "iHD";
        environment.sessionVariables = { LIBVA_DRIVER_NAME = "iHD"; };

        # 4. Enable hardware graphics and install the specific packages for your CPU
        hardware.graphics = {
          enable = true;
          extraPackages = with pkgs; [
            intel-media-driver      # The main driver for modern Intel GPUs
            intel-ocl               # Generic OpenCL support
            intel-compute-runtime   # Compute support for modern Intel chips
            vpl-gpu-rt              # Video Processing Library for 11th Gen+
          ];
        };
        services.jellyfin = {
          enable = true;
          user = "jellyfin";
          group = "jellyfin";
        };
        users.users.jellyfin.extraGroups = [ "samba-general" ];
        # Jellyfin source code hardcodes the root dataDir to permissions 700, which would mean that no matter what another group would not be able to read files in that directory. However since jellyfin works by having paths to media and not store it itself, it does not matter.

      }
    )
    # kavita reader server
    (
      {
        config,
        lib,
        pkgs,
        ...
      }:
      let
        # pkgs.runCommand : https://ryantm.github.io/nixpkgs/builders/trivial-builders/
        # The result is a path in the /nix/store, e.g., /nix/store/....-kavita-token-key
        kavitaTokenFile = pkgs.runCommand "kavita-token-key" { } ''
          head -c 64 /dev/urandom | base64 --wrap=0 > $out
        '';
      in
      {
        services.kavita = {
          enable = true;
          dataDir = "${servicesDataDir}/kavita";
          settings.Port = lib.toInt subdomains."kavita";
          tokenKeyFile = kavitaTokenFile;

          # Add this block to fix the error
        };
        # Without this kavita fails to create this directory and fails with "cannot create regular file '/mnt/nas/share/kavita/config/appsettings.json': No such file or directory"
        systemd.services.kavita.preStart = lib.mkBefore ''
          mkdir -p ${config.services.kavita.dataDir}/config
        '';
        # Adds kavita user to users samba-general
        # This means that kavita will only ever be able to get its media from files with this group.
        users.users.kavita.extraGroups = [ "samba-general" ];
      }
    )

    # audiobookshelf
    ({config, lib, pkgs, ...}: {
        services.audiobookshelf.enable = true;
        services.audiobookshelf.port = lib.toInt subdomains."audiobookshelf";
        users.users.audiobookshelf.extraGroups = [ "samba-general" ];
    })

    # forgejo software forge server
    (
      { lib, config, ... }:
      let
        cfg = config.services.forgejo;
        srv = cfg.settings.server;
      in
      {
        # Forgejo is behind nginx like the other services. The clone urls are generated from DOMAIN and ROOT_URL, not from the address forgejo listens on, so they still point to the real domain.
        # ssh cloning goes directly to the nas sshd on port 22: ssh://forgejo@forgejo.nas.dreamsof.net/assar/repo.git
        services.forgejo = {
          enable = true;
          stateDir = "${servicesDataDir}/forgejo";
          database.type = "postgres";
          user = "forgejo";
          group = "forgejo";
          # Enable support for Git Large File Storage
          lfs.enable = true;
          settings = {
            server = {
              DOMAIN = host "forgejo";
              # You need to specify this to remove the port from URLs in the web UI.
              ROOT_URL = "https://${srv.DOMAIN}/";
              HTTP_ADDR = "127.0.0.1"; # only reachable through nginx
              HTTP_PORT = lib.toInt subdomains."forgejo";
            };
            # You can temporarily allow registration to create an admin user.
            service.DISABLE_REGISTRATION = false;
            # Add support for actions, based on act: https://github.com/nektos/act
            actions = {
              ENABLED = true;
              DEFAULT_ACTIONS_URL = "github";
            };
          };
        };

        # Consistent nightly PostgreSQL dump (runs before Borg backup at 00:15).
        # Uncompressed SQL deduplicates much better in Borg, which compresses with zstd.
        services.postgresqlBackup = {
          enable = true;
          startAt = "*-*-* 23:30:00";
          compression = "none";
        };
        systemd.timers.postgresqlBackup.timerConfig.Persistent = true;
        systemd.services.postgresqlBackup.onFailure = [ "notify-failure@%n.service" ];

        services.borgbackup.jobs.nas.paths = [
          cfg.stateDir
          config.services.postgresqlBackup.location
        ];
      }
    )

    # minecraft server

 ({pkgs, ... }:

{
services.minecraft-server = {
    enable = true;
    eula = true;
    openFirewall = true;

    # 1. Switch to Paper for better performance
    package = pkgs.papermc; 

    declarative = true;

    # 2. Optimize View Distance settings
    serverProperties = {
      view-distance = 14;
      difficulty="normal";

      # "Simulation Distance": How far physics run (Crops grow, mobs move)
      # Keep this low (5-6) to save CPU on your NAS while keeping nice views.
      simulation-distance = 6;
      
      # Other useful tweaks
      motd = "My High Performance Server";
      max-players = 10;
    };
    
jvmOpts = builtins.concatStringsSep " " [
      "-Xms8G -Xmx8G"
      "-XX:+UseG1GC"
      "-XX:+ParallelRefProcEnabled"
      "-XX:MaxGCPauseMillis=200"
      "-XX:+UnlockExperimentalVMOptions"
      "-XX:+DisableExplicitGC"
      "-XX:+AlwaysPreTouch"
      "-XX:G1NewSizePercent=30"
      "-XX:G1MaxNewSizePercent=40"
      "-XX:G1HeapRegionSize=8M"
      "-XX:G1ReservePercent=20"
      "-XX:G1HeapWastePercent=5"
      "-XX:G1MixedGCCountTarget=4"
      "-XX:InitiatingHeapOccupancyPercent=15"
      "-XX:G1MixedGCLiveThresholdPercent=90"
      "-XX:G1RSetUpdatingPauseTimePercent=5"
      "-XX:SurvivorRatio=32"
      "-XX:+PerfDisableSharedMem"
      "-XX:MaxTenuringThreshold=1"
    ];
  };

  services.tailscale.enable = true;
networking.firewall.checkReversePath = "loose"; # Often needed for Tailscale on NixOS
  
})

    # qbittorrent server
    (
      { pkgs, ... }:
      let
        externalInterface = "enp2s0";

        # When interface is setup in container this needs to be a path inside the container, but when we move it to the container network namespace it should be defined globally.
        privateKeyFile = "/home/assar/vpn-private-key";
        vpnServerIPIdentification = "10.2.0.2/32";
        serverPublicKey = "cfDg7Cz1q3WiJp6bzAr68QXd/Eu7fYepYC9gh3YQaDA=";
        vpnServerIP = "31.13.191.98";
        wgNamespace = "qbittorrent";
      in
      {
        # The veth pair creates a network, and we target the ip in the container network namespace not even the hosts veth ip.
        # A little bit confused how this works without NAT.
        services.nginx.virtualHosts.${host "qbittorrent"} = proxyTo "http://192.168.200.2:${subdomains."qbittorrent"}";

        # One part of NAT is IP forwarding.
        # Without a firewall, enabling IP forwarding would mean that any device on your LAN (192.168.50.x) could potentially send packets to your NAS and have them forwarded into your container's private network
        #networking.firewall.trustedInterfaces = [ "ve-qbittorrent" ];
        networking.firewall.logRefusedPackets = true;
        # Since its in a container its sneaky. Things don't work the way they normally work with systemd, like tmpfiles path being altered to be be under var/lib/nixos-containers and journalctl not working normally.
        # sudo journalctl -M qbittorrent

        systemd.services.create-wireguard-namespace = {
          description = "Create WireGuard network namespace";
          wantedBy = [ "multi-user.target" ];
          before = [
            "wireguard-wg0.service"
            "container@qbittorrent.service"
          ];

          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
          };

          script = ''
            ${pkgs.iproute2}/bin/ip netns add ${wgNamespace} || true
          '';

          preStop = ''
            ${pkgs.iproute2}/bin/ip netns del ${wgNamespace} || true
          '';
        };
        systemd.services.setup-container-bridge = {

          # Without this, it wont automatically start since you have not specified when systemd should start it.
          wantedBy = [ "multi-user.target" ];
          requires = [ "create-wireguard-namespace.service" ];
          # requires alone does not order, without this it can run before the namespace exists.
          after = [ "create-wireguard-namespace.service" ];
          before = [ "container@qbittorrent.service" ];

          # If container is stopped or restarted, so is this
          partOf = [ "container@qbittorrent.service" ];

          serviceConfig = {
            Type = "oneshot";

            # Keep the service marked as active after the script exits. So the preStop script is not run immediately after the script has run.
            RemainAfterExit = true;
          };
          script = ''
            # Remove leftovers from a previous run so the script can be rerun
            ${pkgs.iproute2}/bin/ip link delete veth-qb 2>/dev/null || true

            # Create veth pair
            ${pkgs.iproute2}/bin/ip link add veth-qb type veth peer name veth-qb-ns

            # Move one end to namespace
            ${pkgs.iproute2}/bin/ip link set veth-qb-ns netns ${wgNamespace}

            # Configure host side
            ${pkgs.iproute2}/bin/ip addr add 192.168.200.1/24 dev veth-qb
            ${pkgs.iproute2}/bin/ip link set veth-qb up

            # Configure namespace side (only local route, no default)
            ${pkgs.iproute2}/bin/ip netns exec ${wgNamespace} ${pkgs.iproute2}/bin/ip addr add 192.168.200.2/24 dev veth-qb-ns
            ${pkgs.iproute2}/bin/ip netns exec ${wgNamespace} ${pkgs.iproute2}/bin/ip link set veth-qb-ns up

            # Shenanigans to activate the loopback interface in the namespace (idk why its not up by default, perhaps because of no privateNetwork).
            ${pkgs.iproute2}/bin/ip netns exec ${wgNamespace} ${pkgs.iproute2}/bin/ip link set lo up
          '';
          # Clean up when service stops
          # Deleting the main veth interface also deletes the peer interface.
          preStop = ''
            ${pkgs.iproute2}/bin/ip link delete veth-qb || true
          '';
        };

        # wg0 only needs the namespace to exist, which create-wireguard-namespace provides.
        # Do NOT order it after container@qbittorrent: nixpkgs orders wireguard-wg0 before network.target and containers after network.target,
        # so that creates an ordering cycle and systemd silently drops wireguard-wg0 at boot (no default route in the namespace -> "Network unreachable").
        systemd.services.wireguard-wg0 = {
          requires = [ "create-wireguard-namespace.service" ];
          after = [ "create-wireguard-namespace.service" ];
        };
        networking.wireguard.interfaces = {
          # "wg0" is the network interface name. You can name the interface arbitrarily.
          wg0 = {

            # The interface is moved into this network namespace, leaving the original socket behind. Allowing for teleportation!
            interfaceNamespace = wgNamespace;

            # Determines the IP address and subnet of the client's end of the tunnel interface.
            # Mullvad needs to distinguish users using the same mullvad server. It does this via this peer-to-peer ip.
            # I got it by this, it was found in a script from their wireguard linux tutorial: curl -sSL https://api.mullvad.net/wg -d account="<account-number>" --data-urlencode pubkey="$(wg pubkey <<<"<private-key>")"
            # Infact it is way easier to get it by just downloading and looking at the generated mullvad-config from the website.
            ips = [
              vpnServerIPIdentification
              #"fc00:bbbb:bbbb:bb01::5:7521/128"
            ];
            listenPort = 51820; # to match firewall allowedUDPPorts (without this wg uses random port numbers)

            # Path to the private key file. Remember that its run in a container. We can't access a path outside the container.
            privateKeyFile = privateKeyFile;

            peers = [
              # For a client configuration, one peer entry for the server will suffice.

              {
                # Public key of the server (not a file path).
                publicKey = serverPublicKey;

                # Forward all the traffic via VPN. The value 0.0.0.0/0 is a special notation that means "all possible IPv4 addresses"
                # This sets up the routing entry in the container.
                allowedIPs = [ "0.0.0.0/0" ];
                # Or forward only particular subnets
                #allowedIPs = [ "10.100.0.1" "91.108.12.0/22" ];

                # Set this to the server IP and port.
                endpoint = "${vpnServerIP}:51820"; # ToDo: route to endpoint not automatically configured https://wiki.archlinux.org/index.php/WireGuard#Loop_routing https://discourse.nixos.org/t/solved-minimal-firewall-setup-for-wireguard-client/7577
                # Send keepalives every 25 seconds. Important to keep NAT tables alive.
                persistentKeepalive = 25;
              }
            ];
          };

        };

        containers.qbittorrent =
          let
            qbittorrentDownloadsDir = "/qbittorrent-downloads";
          in
          {

            bindMounts.samba-share = {
              mountPoint = qbittorrentDownloadsDir;
              hostPath = "${conf.nasMountPoint}/samba-general/qbittorrent";
              isReadOnly = false;
            };
            autoStart = true; # Starts the container automatically when the host boots up.
            networkNamespace = "/var/run/netns/${wgNamespace}";

            config =
              {
                lib,
                ...
              }:
              {
                environment.systemPackages = with pkgs; [
                  dnslookup
                  (writeShellApplication {
                    name = "natpmp-script";
                    runtimeInputs = [
                      libnatpmp
                      coreutils # provides date
                    ];
                    text = ''
                    while true; do
                        date
                        if natpmpc -a 1 0 udp 60 -g 10.2.0.1 && natpmpc -a 1 0 tcp 60 -g 10.2.0.1; then
                          sleep 45
                        else
                          echo -e "ERROR with natpmpc command \a"
                          break
                        fi
                      done
                      '';

                  })
                ];
                users.users."samba-general" = {
                  isSystemUser = true; # The difference between normal and system user IN LINUX is purely organizational. UID bellow 1000 is for normal users. However i don't think it has an effect since i set UID explicitly.
                  group = "samba-general";
                  # Aligns with the host samba-general user because the bindmounted directory is owned by this uid even in the container.
                  uid = 991;
                };
                # Note you need this line, because this is the line that creates the group.
                users.groups."samba-general" = { };

                services.qbittorrent = {
                  enable = true;
                  user = "samba-general";
                  group = "samba-general";
                  webuiPort = lib.toInt subdomains."qbittorrent";
                  serverConfig = {
                    Preferences = {
                      WebUI = {
                        AlternativeUIEnabled = true;
                        RootFolder = "${pkgs.vuetorrent}/share/vuetorrent";
                        Username = "assar";
                        # generated with:
                        # nix run 'git+https://codeberg.org/feathecutie/qbittorrent_password' -- -p password
                        Password_PBKDF2 = "yaBixdwgdNiw8NOsrwzAmg==:i6oS+jX70/srRxhi8pfQf68fTbEDQLYsL2MGTB8bcsJ4qUHemYLGTEKAoR7MGgrj0sg6kqPhTrl/919ZEp3WMw==";
                      };
                      Downloads.SavePath = qbittorrentDownloadsDir;
                    };
                  };
                };
                networking = {
                  # This inner container must be accessible from the outside.
                  firewall.allowedTCPPorts = [ (lib.toInt subdomains."qbittorrent") ];

                  # By default all forwarded traffic are blocked by the firewall. This makes any traffic coming from the container allowed
                  #firewall.trustedInterfaces = [ "ve-qbittorrent" ]; # should not be needed

                  # Use systemd-resolved inside the container
                  # Workaround for bug https://github.com/NixOS/nixpkgs/issues/162686
                  # "Gemini: This is an important networking detail. It tells the container not to simply copy the host's DNS settings.
                  # Instead, it runs its own DNS resolver (systemd-resolved) inside the container. This improves isolation and prevents certain network-related bugs."
                  # See https://discourse.nixos.org/t/what-does-mkdefault-do-exactly/9028 for explanation on mkForce
                  useHostResolvConf = lib.mkForce false;
                };

                services.resolved.enable = true;

                # Before i was using sytemd.network, but since i am not managing the interfaces with systemd-networkd, i think thats why it didn't work.
                # These entries are added to /etc/systemd/resolved.conf, and not /etc/resolv.conf because we abstract away with resolved and in fact you can see that the only entry in /etc/resolv.conf is 127.0.0.53, pointing to resolved dns resolver (treated as a dns server) itself.
                networking.nameservers = [
                  "1.1.1.1" # Cloudflare
                  "8.8.8.8" # Google
                ];

                system.stateVersion = "25.05";

                # "This should not be needed i think unless the vpn want to be the one to initiate traffic." Indeed but its peer-to-peer so there will be incoming traffic.
                # Opening a port is down for the whole namespace. Also you should think of ports as tied to process. Only open firewall if process is listening on a port, in that case there is incoming traffic.
                # In this case wireguard service connects to the network via this port.
                networking.firewall = {
                  allowedUDPPorts = [ 51820 ]; # Clients and peers can use the same port, see listenport
                };

                # Enable WireGuard
                networking.wireguard.enable = true;

                # This one made ping request be able to leave the container. the difference in routing table seem to be an added "proto static" for the wg0 interface
                #networking.wireguard.useNetworkd = true;

              };
          };
      }
    )
  ];
}
