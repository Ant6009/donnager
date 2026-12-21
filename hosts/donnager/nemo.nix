# NemoChonk Nano 95B-A7B as a systemd service.
#
# Like Maya and strata, the engine and model live OUT of the Nix tree in
# /var/lib/nemo; only this unit and the pinned setup/run scripts are
# Nix-managed. Disabled by default: enable only after the out-of-tree setup
# has run by hand and a completion has been eyeballed (docs/nemo.md).
#
# NInfer-all is the engine. The official Mistral vLLM fork supports SM90 and
# SM100/SM103 only, so it cannot run on donnager's CMP 170HX (SM80).
{ config, lib, pkgs, ... }:
let
  cfg = config.services.nemo;
in
{
  options.services.nemo.enable =
    lib.mkEnableOption "NemoChonk Nano inference engine (port 8082)";

  config = {
    systemd.services.nemo = {
      description = "NemoChonk Nano inference engine (port 8082)";
      wantedBy = lib.mkIf cfg.enable [ "multi-user.target" ];
      after = [ "network-online.target" ];
      wants = [ "network-online.target" ];

      # One big model per card and per RAM pool. Nemo keeps about 6 GiB of
      # weights on the card and pins about 45 GiB of routed experts in host
      # RAM. It cannot run beside Maya or strata. Systemd Conflicts are
      # symmetric, so declaring it here makes `systemctl start nemo` hand the
      # card and RAM over instead of OOMing the box, and starting Maya or
      # strata stops Nemo. Maya and strata unit files stay untouched.
      conflicts = [ "maya.service" "strata.service" ];

      unitConfig = {
        # Do not start into a restart loop before the out-of-tree setup has
        # laid down the binary and the pinned config.
        ConditionPathExists = "/var/lib/nemo/ninfer/ninfer-serve";
      };

      serviceConfig = {
        User = "nemo";
        Group = "nemo";
        SupplementaryGroups = [ "video" "render" ];
        WorkingDirectory = "/var/lib/nemo";

        # The existing Maya key is an agenix EnvironmentFile exporting
        # OPENAI_API_KEY. Reuse it for now so no new secret has to be created
        # or printed. Split this into nemo-api-key.age if Nemo gets its own
        # ACL later.
        EnvironmentFile = [ config.age.secrets."maya-api-key".path ];

        # NInfer's prebuilt binary is dynamically linked against libstdc++
        # and zlib; point it at the Nix-provided copies.
        Environment = [
          "LD_LIBRARY_PATH=/run/opengl-driver/lib:${pkgs.stdenv.cc.cc.lib}/lib:${pkgs.zlib}/lib"
        ];

        ExecStart = "/etc/nemo/run.sh";

        # Routed experts are pinned; without this the engine falls back to
        # reclaimable pages and loses decode speed.
        LimitMEMLOCK = "infinity";

        # First load can take minutes. Do not set MemoryMax: cgroup accounting
        # includes the page cache holding the model file, as in docs/strata.md.
        Restart = "on-failure";
        RestartSec = 30;
        TimeoutStartSec = 3600;
        TimeoutStopSec = 600;
      };
    };

    # NInfer ships generic-linux ELF binaries with /lib64/ld-linux... as their
    # interpreter. NixOS only has a stub there, so launch them explicitly with
    # the Nix glibc loader and a library path containing the private CUDA
    # runtime backend and the Nix libstdc++/zlib. Interpolate these paths in
    # the generated scripts so a glibc/zlib rebuild updates them.
    environment.etc."nemo/run.sh" = {
      text = ''
        #!${pkgs.bash}/bin/bash
        set -euo pipefail

        : "''${OPENAI_API_KEY:?missing OPENAI_API_KEY from the agenix EnvironmentFile}"

        LOADER="/var/lib/nemo/ninfer/ld-linux-x86-64.so.2"
        LIBPATH="/run/opengl-driver/lib:/var/lib/nemo/ninfer/backends/cuda13:${pkgs.stdenv.cc.cc.lib}/lib:${pkgs.zlib}/lib"

        exec "$LOADER" --library-path "$LIBPATH" \
          /var/lib/nemo/ninfer/ninfer-serve \
          --config /var/lib/nemo/config/nemochonk-nano-host.ini \
          --host 0.0.0.0 \
          --port 8082 \
          --model-id nemochonk-nano \
          --expert-residency host \
          --max-context 1048576 \
          --api-key "$OPENAI_API_KEY"
      '';
      mode = "0755";
    };

    environment.etc."nemo/cli.sh" = {
      text = ''
        #!${pkgs.bash}/bin/bash
        set -euo pipefail

        LOADER="/var/lib/nemo/ninfer/ld-linux-x86-64.so.2"
        LIBPATH="/run/opengl-driver/lib:/var/lib/nemo/ninfer/backends/cuda13:${pkgs.stdenv.cc.cc.lib}/lib:${pkgs.zlib}/lib"
        MODEL="/var/lib/nemo/models/NemoChonk-Nano-95B-A7B-Preview-MXFP4-ninferall-v4.ninfer"

        exec "$LOADER" --library-path "$LIBPATH" \
          /var/lib/nemo/ninfer/ninfer "$MODEL" "$@"
      '';
      mode = "0755";
    };

    environment.etc."nemo/setup.sh" = {
      source = ./files/nemo-setup.sh;
      mode = "0755";
    };

    users.users.nemo = {
      isSystemUser = true;
      group = "nemo";
      home = "/var/lib/nemo";
    };
    users.groups.nemo = { };

    systemd.tmpfiles.rules = [
      "d /var/lib/nemo 0755 nemo nemo -"
      "d /var/lib/nemo/config 0755 nemo nemo -"
      "d /var/lib/nemo/models 0755 nemo nemo -"
      "d /var/lib/nemo/cache 0755 nemo nemo -"
    ];
  };
}
