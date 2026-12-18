# Project Maya (Hy4-Flash + Qwen-3.8-Flash-Next) as a systemd service.
#
# Like strata, the engine, its venv and its models live OUT of the Nix tree in
# /home/maya (one-time clone + build, docs/maya.md §4.2); only this unit, the
# pinned setup script and the directories are Nix-managed. Disabled by default:
# flip services.maya.enable only after the out-of-tree setup in docs/maya.md
# §4.2 has run by hand and one completion has been eyeballed.
#
# "One engine, two models" (docs/maya.md §1): Maya runs Hy4-Flash on its own
# engine (maya-hy4) and Qwen-3.8-Flash-Next on the maya engine, both from one
# install on one port, so switching between them is a model name, not a
# service. Port 8080 on 0.0.0.0 (opened in default.nix). strata (8081) stays
# as the manually started fallback path for Qwen.
#
# Three separate module contributions, not one attrset merged with //. Reading
# config.services.maya (this module's own option) while building the returned
# config is a cycle: `optionalAttrs cfg.enable` fails with "infinite recursion
# encountered" while `mkIf cfg.enable` does not, because mkIf hands the condition
# to the module system unevaluated. And `A // lib.mkIf ...` puts _type /
# condition / content into A, which makes the module system use only mkIf's
# `content` and drop A. Both were caught with
#   nix eval .#nixosConfigurations.donnager.config.users.users
let
  options = { lib, ... }: {
    options.services.maya = {
      enable = lib.mkEnableOption "Project Maya (Hy4-Flash + Qwen-3.8-Flash-Next, port 8080)";

      srcDir = lib.mkOption {
        type = lib.types.str;
        default = "/home/maya/src";
        description = "Maya's checkout; built out-of-tree by /etc/maya/setup.sh.";
      };

      modelsDir = lib.mkOption {
        type = lib.types.str;
        default = "/home/maya/models";
        # / is 841G with ~267G free, /home (nvme0n1p4, the same NVMe) has ~724G.
        # Hy4-Flash Maya-M is ~141G (model 68.4 + n-gram table 63.4 + MTP 7.5 +
        # drafter 0.9 + vision 0.8) and CYBER-FROST ~113G, so the models cannot
        # sit beside the OS.
        description = "Maya's --models-dir. Must be on /home (nvme0n1p4): the two model sets are ~254G.";
      };

      startConfig = lib.mkOption {
        type = lib.types.str;
        # Both setups write model_name "hy4-flash", the API model name.
        # Measured on donnager 2026-11-20 on the same 170HX: Maya-XS 37.9 tok/s
        # decode (maya-bench.txt) vs Maya-M 9.1 tok/s with 4,879 of 20,992
        # routed experts on the CPU lane over gen2 x4 PCIe. XS is the default
        # for speed; set services.maya.startConfig to go back to Maya-M.
        default = "maya-hy4-flash-maya-xs.json";
        description = ''
          Which per-model config the unit boots with. Maya names them
          maya-<setup model>.json, not maya-<model name>.json, so check what the
          setup wrote: ls /home/maya/src/maya-*.json
        '';
      };

      ramTierMaxGb = lib.mkOption {
        # 0 means "no cap, Maya chooses".
        # types.int, not types.ints: lib.types.ints is the attrset of integer
        # types (ints.positive, ints.between, ...), and using it as a type breaks
        # the build when the option is read (modules.nix:1175 wants
        # opt.type.deprecationMessage). nullOr of it fails one step earlier, at
        # lib/types.nix:1766 (nullOr.getSubModules -> the primitive's missing
        # getSubModules). Both measured on this flake, 2026-11-20.
        type = lib.types.int;
        default = 58;
        # Measured on donnager 2026-11-20 (docs/maya-runbook.md §2): at the moment
        # Maya loaded, /proc/meminfo read MemTotal 94 GiB, MemAvailable 88.6 GiB
        # (strata stopped; 51 GiB of that was reclaimable page cache) and SwapFree
        # 11 GiB. Maya's formula took 70% of 88.6 + 80% of 11 = 70 GiB of pinned
        # resident tier, which is 9 GiB MORE than strata's own 61.6 GiB
        # (MemoryCurrent) - it would have left the box with ~24 GiB for everything
        # else. Maya's pool is not resident tier alone: it is the resident tier
        # plus the experts it reads through the page cache plus the n-gram table on
        # the SSD (docs/SETTINGS.md's "what Maya does with your RAM"), so capping
        # the pinned part is not a loss of reach, it is headroom for the kernel, the
        # server, the page cache and strata's swap.
        # Set 0 to let Maya choose for itself. A value above free RAM is refused
        # by Maya itself (it falls back to its own choice).
        # Tuning: this is the knob for "too many experts on the CPU lane, too
        # little RAM". It is also settable without a rebuild in
        # /home/maya/src/maya.env (MAYA_RAM_TIER_MAX_GB = 58).
        description = ''
          MAYA_RAM_TIER_MAX_GB for the service: the ceiling on Maya's pinned
          resident expert tier, in GiB. 0 = Maya chooses from MemAvailable.
        '';
      };

      fairSliceSeconds = lib.mkOption {
        type = lib.types.int;
        default = 0;
        description = ''
          MAYA_FAIR_SLICE_S for the server: seconds a long answer yields to a
          waiting request before the engine goes to the next one. 0 = off.
          This is read from the server process environment, so it belongs here
          rather than in a per-model config.
        '';
      };
    };
  };

  # The account, the model directory and the pinned setup script are NOT behind
  # services.maya.enable: §4.2 has to run before the engine exists, and it must
  # run as the maya user into a maya-owned directory. So `enable = false` adds a
  # user, two directories and one file, starts nothing, and leaves strata alone.
  infrastructure = { config, lib, ... }:
    let cfg = config.services.maya; in {
      config = {
        users.users.maya = {
          isSystemUser = true;
          group = "maya";
          home = "/home/maya";
        };
        users.groups.maya = { };

        # Created at activation, so the maya user has a writable HOME and a
        # models directory before the setup script is ever run.
        systemd.tmpfiles.rules = [
          "d /home/maya 0750 maya maya -"
          "d ${cfg.modelsDir} 0750 maya maya -"
        ];

        # The pinned setup command as an executable the rebuild carries,
        # mirroring /etc/strata/setup.sh:
        #   sudo -u maya /etc/maya/setup.sh
        environment.etc."maya/setup.sh" = {
          source = ./files/maya-setup.sh;
          mode = "0755";
        };

        # (The build shell is not installed here: the setup script copies this
        # repo's flake.nix and flake.lock into /home/maya/flake for its own
        # `nix develop`. Neither tool can use /etc/nixos as the maya user - nix's
        # flake fetcher refuses a git repository it does not own and git calls it
        # "dubious ownership" - and handing the flake over as an environment.etc
        # entry is worse still: both .source and .text land as a symlink into
        # /etc/static, which is dangling inside the store copy nix makes of a
        # flake directory. Measured 2026-11-20.)
      };
    };

  service = { config, lib, pkgs, llmPkgs, ... }:
    let
      cfg = config.services.maya;
      # A checkout update makes Maya try to rebuild from the service. Nix's
      # ninja spawns `sh` through PATH and nvcc wants gcc/g++ through PATH;
      # the old unit PATH had neither. These also keep the store paths that
      # CMakeCache hardcodes (cmake, ninja, nvcc, gcc-wrapper) as GC roots.
      buildPath = lib.makeBinPath [
        llmPkgs.bash
        llmPkgs.gcc13
        llmPkgs.cudaPackages.cuda_nvcc
        llmPkgs.cmake
        llmPkgs.ninja
        pkgs.coreutils
        pkgs.findutils
        pkgs.gnugrep
        pkgs.gnused
        pkgs.systemd
      ];
    in
    lib.mkIf cfg.enable {
      systemd.services.maya = {
        description = "Project Maya inference engine (Hy4-Flash / Qwen-3.8-Flash-Next, port 8080)";
        # Boot slot: services.strata.enable = true owns it, false hands it to
        # Maya. services.maya.enable only installs the unit. Both engines stay
        # startable by hand; `systemctl start maya` stops strata and vice versa.
        wantedBy = lib.mkIf (!config.services.strata.enable) [ "multi-user.target" ];
        after = [ "network-online.target" ];
        wants = [ "network-online.target" ];

        # One big model per card and per RAM pool. Maya pins "most of the free
        # RAM (all but about 6 GB)" for its expert tier, and strata alone is
        # 56.4 GiB RSS plus a 26.8 GiB PLE table of 94 GiB (docs/strata.md
        # §4.5), so these two never run together. Conflicts= both ways means
        # `systemctl start strata` hands the card and the RAM over instead of
        # OOMing the box.
        conflicts = [ "strata.service" "nemo.service" ];

        unitConfig = {
          # services.maya.enable = true is not the flag that says "§4.2 has run",
          # so the unit has to survive being enabled on a box with no checkout:
          # without this condition maya.sh is missing, ExecStart fails, and
          # Restart=on-failure re-fails every 30 s forever.
          #
          # Measured on donnager 2026-11-20 (§4.4): the condition does skip the
          # unit cleanly - journal "skipped, unmet condition check
          # ConditionPathExists=/home/maya/src/maya.sh", Result=success, no
          # restart attempts. It does NOT stop Conflicts= from firing: `systemctl
          # start maya` still took strata down (back up 5 s later). Starting Maya
          # before §4.2 has run is therefore harmless but pointless, and it costs
          # strata.
          ConditionPathExists = "${cfg.srcDir}/maya.sh";
        };

        serviceConfig = {
          User = "maya";
          Group = "maya";
          SupplementaryGroups = [ "video" "render" ];
          WorkingDirectory = cfg.srcDir;

          Environment = [
            # An update changes the source hash; Maya refuses an old engine and
            # tries to compile. PATH must therefore contain sh (Nix's ninja
            # spawns it by name), gcc/g++ (nvcc's host compiler) and the
            # cached tool paths. The five system dirs are the PATH systemd
            # gave the unit before this fix.
            "PATH=${buildPath}"

            # The maya account's home has to be writable: Maya keeps its measured
            # drive-read settings in ~/.config/project-maya/drive-reads.txt, and
            # a system user's default home (/var/empty) is not.
            "HOME=/home/maya"

            # Same trap as strata (hosts/donnager/strata.nix): the engine binary
            # carries a RUNPATH into the CUDA toolkit's lib/stubs, i.e. a STUB
            # libcuda, and dies with "CUDA driver is a stub library". An
            # inherited LD_LIBRARY_PATH beats the RUNPATH.
            #
            # stdenv.cc.cc.lib is for Maya's .venv: pip's numpy is a manylinux
            # wheel, and spawning `python` with libstdc++.so.6 unreachable failed
            # the CYBER-FROST setup with "ImportError: importing the numpy
            # C-extensions failed ... Original error was: libstdc++.so.6: cannot
            # open shared object file". Inside `nix develop` it works because the
            # shell exports that path; a service start has no shell, so the unit
            # has to carry it.
            "LD_LIBRARY_PATH=/run/opengl-driver/lib:${pkgs.stdenv.cc.cc.lib}/lib"
          ] ++ lib.optionals (cfg.ramTierMaxGb > 0) [
            # Applied whenever the unit runs, which is only ever with strata
            # stopped (Conflicts= above): the cap is sized against the
            # whole 94 GiB pool being Maya's.
            "MAYA_RAM_TIER_MAX_GB=${toString cfg.ramTierMaxGb}"
          ] ++ lib.optionals (cfg.fairSliceSeconds > 0) [
            "MAYA_FAIR_SLICE_S=${toString cfg.fairSliceSeconds}"
          ];

          # Port, host and API key are NOT here: they live in the config the
          # pinned setup script wrote (docs/maya.md §4.2). This is upstream's own
          # systemd shape (project-maya docs/SETUP.md, "Running Maya as a systemd
          # service"): maya.sh --config maya-<model>.json.
          ExecStart = "${cfg.srcDir}/maya.sh --config ${cfg.srcDir}/${cfg.startConfig}";

          # A 220B model at a long context takes minutes to come up (it pins its
          # expert tier in RAM and warms its caches) and minutes to save its
          # conversations and give the GPUs back. systemd must not kill either,
          # or a slow start loads it again forever.
          TimeoutStartSec = 3600;
          TimeoutStopSec = 600;

          # Maya's expert tier is pinned RAM; the strata unit already needs this
          # for its PLE table. Re-measure before trusting it (docs/maya.md §5).
          LimitMEMLOCK = "infinity";

          Restart = "on-failure";
          RestartSec = 30;
        };
      };
    };
in
{
  imports = [ options infrastructure service ];
}
