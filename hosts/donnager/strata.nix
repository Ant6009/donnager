# Strata (Qwen3.8-Flash-Next) as a systemd service.
#
# The engine, venv and model live OUT of the Nix tree in /var/lib/strata
# (one-time build, see docs/strata.md §4.2) — only this unit is
# Nix-managed. Disabled by default: enable only after the out-of-tree
# build is verified by hand (run the generated run script directly,
# strata_bench.py, eyeball a completion).
#
# Port 8081 is firewall-open for pi's fallback provider. `enable` now means
# "owns the boot slot", not "install the unit": false leaves strata startable
# by hand while Maya boots.
{ config, pkgs, lib, ... }:
let
  cfg = config.services.strata;
in
{
  options.services.strata.enable =
    lib.mkEnableOption "the Strata inference engine (Qwen3.8-Flash-Next, port 8081)";

  config = {
    systemd.services.strata = {
      description = "Strata inference engine (Qwen3.8-Flash-Next, port 8081)";
      wantedBy = lib.mkIf cfg.enable [ "multi-user.target" ];
      after = [ "network-online.target" ];

      # Maya (hosts/donnager/maya.nix) pins nearly all the free RAM for its
      # expert tier and strata alone is 56.4 GiB RSS of 94 GiB (§4.5): the two
      # never run together. Conflicts= both ways, so `systemctl start maya`
      # stops strata instead of OOMing the box, and `systemctl start strata`
      # is the fallback from Maya without a rebuild (docs/maya.md §4.4).
      conflicts = lib.optionals config.services.maya.enable [ "maya.service" ]
        ++ [ "nemo.service" ];

      serviceConfig = {
        User = "strata";
        Group = "strata";
        SupplementaryGroups = [ "video" "render" ];
        WorkingDirectory = "/var/lib/strata/src";

        # From the generated run-iq3_xxs.sh (minus --open, which pops a
        # browser — headless here). The config carries the engine args,
        # model paths, MTP, port and lib_dirs (CUDA 13.0 from the store).
        #
        # Pictures are config-driven, not unit-driven: setup.sh writes --vision
        # plus a "vision" section into strata-iq3_xxs.json (docs/strata.md §4.2),
        # and the server starts engine/strata-vision from it. The GPU reader
        # keeps ~1.4 GiB on the card and setup reserves 700 MiB of the expert
        # cache for it.
        ExecStart = "/var/lib/strata/src/.venv/bin/python /var/lib/strata/src/serve/server.py --engine strata --config /var/lib/strata/src/strata-iq3_xxs.json --port 8081";

        Environment = [
          # The engine binary carries a RUNPATH into the CUDA toolkit's
          # lib/stubs (a STUB libcuda) — first start died with "CUDA driver
          # is a stub library". LD_LIBRARY_PATH beats RUNPATH, and the
          # server prepends lib_dirs to the inherited value, so this wins.
          "LD_LIBRARY_PATH=/run/opengl-driver/lib"
          # --- Stage 1: bit-exact, PR #3779 set (measured on a CMP 170HX) ---
          "STRATA_GRAPH_PRIO=1"     # decode +1.8 %
          "STRATA_MMVQ_IL_PF=1"     # decode +1.4 %
          "STRATA_MMVQ_IL_SM80=0"   # decode +2.7..3.2 %
          "STRATA_CKPT_ASYNC=1"     # conversation cache: background copies
          "STRATA_PARK_ASYNC=1"     # conversation cache: async park
          "STRATA_CKPT_GATHER=1"    # conversation cache: gather
          # TODO(runbook): values for these three:
          # "STRATA_CKPT_VRAM_SLOTS=*"
          # "STRATA_CKPT_POOL=*"
          # "STRATA_PARK_VRAM_MIB=*"
          # TODO(runbook): AVX2 CPU switch — exact name:
          # "STRATA_*=*"
          # --- Stage 2: prompt-path tensor cores — enable only after the
          # --- stage-1 baseline is recorded (strata_bench.py output saved) ---
          # "STRATA_PF_FUSED_F16=1"  # prompts +2..6 % (NOT bit-exact)
          # "STRATA_PF_FUSED_WS=1"
          # "STRATA_GDN_TC=1"        # DeltaNet scan: prompts +6.6..7.6 %
        ];

        # The PLE table (26.8 GiB) is mapped but not locked at the default
        # 8 MiB limit, which the engine itself reports: "the PLE table was
        # not locked in RAM ... It still works, with the table's pages
        # faulted in but reclaimable; the lock was measured up to 6% faster
        # in decode". Locked, it cannot be evicted under memory pressure.
        LimitMEMLOCK = "infinity";

        Restart = "on-failure";
        RestartSec = 5;

        # RAM, not VRAM, is the tight resource: parked conversation KV and
        # the 26.8 GiB PLE table land in system RAM. Measured 2026-11-03 at
        # 256K context: strata-host RSS 56.4 GiB of 94 GiB, MemAvailable
        # ~38 GiB, and the engine runs its own guard ("memory guard: limit
        # 94.2 GiB ... floor 2560 MiB").
        #
        # No MemoryMax here: a cgroup limit counts the reclaimable page cache
        # holding the mmap'd PLE table and experts, so the 40 GB the runbook
        # guessed would OOM-kill a healthy engine. Anything set here has to
        # clear ~60 GiB. LimitMEMLOCK=infinity makes that worse (locked pages
        # are not reclaimable), so re-measure before adding one.
      };
    };

    # The pinned setup command (§4.2) as an executable the rebuild carries:
    # regenerates strata-iq3_xxs.json with the context/KV/port/host/key this
    # unit and the clients are sized for.
    #   sudo -u strata /etc/strata/setup.sh            # reuse the engine
    #   sudo -u strata /etc/strata/setup.sh --build    # recompile for sm_80
    environment.etc."strata/setup.sh" = {
      source = ./files/strata-setup.sh;
      mode = "0755";
    };

    users.users.strata = {
      isSystemUser = true;
      group = "strata";
    };
    users.groups.strata = { };
  };
}
