{
  config,
  pkgs,
  lib,
  ...
}: {
  imports = [
    ../../hardware-configuration.nix
    ./gpu.nix
    ./nvidia.nix
    ./open-terminal.nix
    ./openwebui.nix
    ./searx.nix
    ./strata.nix
    ./maya.nix
    ./nemo.nix
    ./t2fanrd.nix
    ./caddy.nix
    ../../modules/git/default.nix
    ../../modules/mcp-servers/default.nix
  ];
  
  nixpkgs.config.allowUnfree = true;  

  # Strata (Qwen3.8-Flash-Next IQ3_XXS) on port 8081 stays installed as the
  # manual fallback. `false` only drops its boot slot; `systemctl start strata`
  # still works (docs/strata.md). Out-of-tree build in /var/lib/strata.
  services.strata.enable = false;

  # Project Maya (Hy4.1-Flash Maya-XS + Qwen-3.8-Flash-Next CYBER-FROST) on
  # 8080: one engine, both models, switched by model name (docs/maya.md §4.4).
  # Out-of-tree build in /home/maya. Maya owns the boot slot now;
  # services.strata.enable = false only removes strata's wantedBy, not its unit.
  services.maya.enable = true;
  services.maya.fairSliceSeconds = 15; # MAYA_FAIR_SLICE_S for the server

  # NemoChonk Nano (NInfer-all) on 8082 stays installed as a manual swap.
  # `false` only drops its boot slot; `systemctl start nemo` still works and
  # stops Maya/strata. Out-of-tree engine and model in /var/lib/nemo.
  services.nemo.enable = false;

  # ---- Boot ----------------------------------------------------------------
  boot.loader.systemd-boot.enable = true;
  # /boot is a tiny 300M partition: cap boot entries so old initrds (76M each)
  # don't fill it up. Rollback still works via nixos-rebuild --rollback.
  boot.loader.systemd-boot.configurationLimit = 5;
  boot.loader.efi.canTouchEfiVariables = true;
  # Target A (external): Mac firmware finds \EFI\BOOT\BOOTX64.EFI reliably.
  # Uncomment for external installs:
  # boot.loader.efi.canTouchEfiVariables = false;
  # boot.loader.systemd-boot.efiInstallAsRemovable = true;
  # T2 desktops don't need suspend; it's also unreliable. Kill it.
  systemd.targets.sleep.enable = false;
  systemd.targets.suspend.enable = false;
  systemd.targets.hibernate.enable = false;
  systemd.targets.hybrid-sleep.enable = false;

  # ---- Networking (wired 10GbE) -------------------------------------------
  networking.hostName = "donnager";
  # Static IP so the AdGuard record donnager.lan -> 192.168.68.128 (used by
  # the Caddy HTTPS front for Open WebUI on phones) can't rot via DHCP.
  networking.useDHCP = false;
  networking.interfaces.enp4s0.ipv4.addresses = [{
    address = "192.168.68.128"; prefixLength = 24;
  }];
  networking.interfaces.enp4s0.wakeOnLan.enable = true;
  networking.defaultGateway = "192.168.68.1";
  networking.nameservers = [ "192.168.68.3" ];    # AdGuard LXC

  # SSH (keys only, see below) + services used from the LAN:
  # roci (pi) → mcp-nixos:8001, searxng:8888, strata:8081, maya:8080;
  # browser → open-webui:3000. The box sits behind the NAT router
  # (192.168.68.1), so the LAN is the trust boundary; none of these
  # ports are reachable from the internet unless the router forwards
  # them (it doesn't — re-check if that ever changes).
  # 8080 is Maya's default port (the old llama.nix leftover is gone: Maya
  # writes the port into its own config, hosts/donnager/files/maya-setup.sh).
  # 8081 (strata) is opened for pi on rocinante; Open WebUI reaches it
  # locally. docs/strata.md §4.4, docs/maya.md §4.4.
  # NixOS's firewall has no per-port source restriction, so per-source
  # lockdown would mean switching to the nftables backend + custom
  # ruleset — not worth it on a NATed single-LAN box.
  networking.firewall.allowedTCPPorts = [ 22 3000 4242 8001 8888 8080 8081 8082 ];

  # ---- Headless / SSH ------------------------------------------------------
  services.openssh = {
    enable = true;
    settings.PasswordAuthentication = false;
    settings.PermitRootLogin = "no";
  };

  users.users.antoine = {
    isNormalUser = true;
    extraGroups = ["wheel" "video" "render"];
    openssh.authorizedKeys.keys = [ 
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIJixPpkSmWnkNAwXZ2t8xZLUqNJbLPmvNvGrlsJa1wpf"

      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIB2lSCTjjEAbX1WYy/kc+3QXjxLVHvwB0F1lNDIEZK4D razorback"
    ];
  };
  security.sudo.wheelNeedsPassword = false; # convenience on a lab box; your call
  # ---- MCP Servers ---------------------------------------------------------

  services.mcp-servers = {
    enable = true;
    servers = {
      nixos = {
        package = pkgs.mcp-nixos;
        transport = "http";
        httpPort = 8001;
        httpHost = "0.0.0.0";
        httpPath = "/mcp";
      };
    };
  };

  # ---- Niceties ------------------------------------------------------------
  nix.settings.experimental-features = ["nix-command" "flakes"];
  nix.settings.substituters = ["https://cache.soopy.moe"];
  nix.settings.trusted-public-keys = [
    "cache.soopy.moe-1:0RZVsQeR+GOh0VQI9rvnHz55nVXkFardDqfm4+afjPo="
  ];

  environment.systemPackages = with pkgs; [
    vim
    git
    pinentry-tty # gpg-agent passphrase prompts over SSH (headless box)
    htop
    btop
    tmux
    pciutils
    ethtool
    lm_sensors
    python313Packages.huggingface-hub
    mcp-nixos
    nvtopPackages.nvidia # nvidia-smi TUI (the Vega II is gone from the config)
  ];

nixpkgs.overlays = [
  (final: prev: {
    python314Frictionless = prev.python314Frictionless.overrideAttrs (old: {
      doCheck = false;
    });
  })
  # nixpkgs bumped python `mcp` to 2.x, which removed mcp.server.fastmcp.
  # Several packages (fastmcp-slim, posthog, ...) are blanket-marked
  # `broken = versionAtLeast mcp.version "2"` and our closure pulls in both
  # (mcp-nixos via fastmcp, open-webui via posthog). Nothing here needs mcp
  # 2, so pin the whole python set to the 1.x line until the upstream
  # rework lands (e.g. NixOS/nixpkgs#577109).
  (final: prev: {
    python3Packages = prev.python3Packages.overrideScope (finalPy: superPy: {
      mcp = superPy.mcp_1;
    });
  })
  # nixpkgs' kmod aggregator (used by system.modulesTree) unconditionally
  # merges modules.cer, which kmodigest generates in newer kernel builds.
  # Our frozen T2 kernel predates kmodigest and is unsigned (no modules.cer),
  # so make the merge conditional. Same as upstream aggregator.nix plus a
  # guard (upstream has no guard for unsigned kernels).
  (final: prev: {
    aggregateModules = modules: prev.buildEnv {
      name = "kernel-modules";
      paths = modules;
      pathsToLink = [ "/lib/modules" "/etc/depmod.d" ];
      postBuild = ''
        source ${prev.stdenvNoCC}/setup

        if ! test -d "$out/lib/modules"; then
          echo "No modules found."
          # To support a kernel without modules
          exit 0
        fi

        kernelVersion=$(cd $out/lib/modules && ls -d *)
        if test "$(echo $kernelVersion | wc -w)" != 1; then
           echo "inconsistent kernel versions: $kernelVersion"
           exit 1
        fi

        echo "kernel version is $kernelVersion"

        shopt -s extglob

        # Regenerate the depmod map files.  Be sure to pass an explicit
        # kernel version number, otherwise depmod will use `uname -r'.
        if test -w $out/lib/modules/$kernelVersion; then
            rm -f $out/lib/modules/$kernelVersion/modules.!(builtin*|order*|cer)
            ${prev.buildPackages.kmod}/bin/depmod -b $out -C $out/etc/depmod.d -a $kernelVersion
            cd -- "$out/lib/modules/$kernelVersion"

            # Merge the single-module certificates for external modules.
            # Guarded: only kmodigest-built kernels have modules.cer.
            if test -f modules.cer; then
              cp --no-preserve=mode,ownership --remove-destination \
                -- "$(readlink -f modules.cer)" modules.cer
              sed "1,$(wc -l < modules.order)d; s/\\.ko.*/.ko.cer/" modules.dep \
                  | xargs -d'\\n' cat >> modules.cer
            fi
        fi
      '';
    };
  })
];
  time.timeZone = "Europe/London";
  system.stateVersion = "25.11"; # match your nixpkgs

  # ---- 42 (local Perplexity-style answer engine) --------------------------
  # LLM and SearXNG endpoints are editable at runtime by admins in the UI;
  # the TOML only seeds initial values plus bind/db path.
  services.fortytwo.enable = true;
  # 42's LLM client reads OPENAI_API_KEY at request time (patched in the
  # fortytwo input); Maya rejects keyless requests. Same key as Open WebUI.
  systemd.services."42".serviceConfig.EnvironmentFile = [
    config.age.secrets."maya-api-key".path
  ];

  environment.etc."42/42.toml".text = ''
[server]
bind = "0.0.0.0:4242"

[llm]
base_url = "http://127.0.0.1:8080/v1"
model = "hy4.1-flash"
context_window = 32768

[search]
base_url = "http://127.0.0.1:8888"
max_sources = 8
snippet_chars = 500

[database]
path = "/var/lib/42/42.sqlite"
history_turns = 10
'';
}
