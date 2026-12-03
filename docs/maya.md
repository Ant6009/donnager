# Running Project Maya (Hy4-Flash + Qwen-3.8-Flash-Next) on donnager — work plan

Status: **deployed (2026-11-20), upgraded to v1.1.93 on 2026-12-03**.
`services.maya.enable = true` gives Maya the boot slot;
`services.strata.enable = false` keeps strata as the manual fallback (§6).
Both model configs, the 58 GiB tier cap, `idle_unload_s = 900`,
`MAYA_HY4_SLOT_KEEP=1` and `MAYA_FAIR_SLICE_S=15` are on the box. The unit
boots the Maya-XS pack; Maya-M remains selectable via
`services.maya.startConfig`. Sections 4-6 are the install record.

Research current as of 2026-12-03 against Project Maya tag `v1.1.93`
(`4c85ea5bbf54`), cloned to `/tmp/project-maya` for reading. The v1.1.69
measurements below are the pre-upgrade baseline.

---

## 1. What Maya is, and what "one engine, two models" means

[Project Maya](https://github.com/mw00/project-maya) is an inference engine
for the giant open MoE models: GLM-5.3, GLM-5.3-Flash, DeepSeek-V4.1-Flash-1017,
MiniMax-M3.1-Flash and, since **v1.1.68 (2026-11-19, PR #1040 by
@needmorevram)**, **Hy4-Flash** (Tencent's 220B). Each model gets its own
compiled engine (`build/maya`, `maya-hy4`, `maya-ds4`, `maya-mm3`), and every
one of them keeps the model in three tiers: the most-used routed experts in
VRAM, the next-most-used in pinned RAM, and the rest read from the NVMe file
while the model answers. The n-gram tables (Hy4's is 63.4 GB, Qwen's 52 GB)
always stay on the SSD and never count toward memory.

It also gives us, out of the box:

- an OpenAI-compatible API at `/v1` **and** Anthropic's at `/v1/messages`;
- llama.cpp's model-management endpoints `POST /models/load`,
  `POST /models/unload`, `GET /models/sse` (`MAYA_MODEL_MANAGEMENT=1`, on by
  default) plus `/api/tags`, `/api/ps`, `/api/pull`, `/api/delete`;
- **a request naming a model that is not loaded swaps to it**, and `keep_alive`
  unloads it when idle;
- `idle_unload_s` (config) / `--idle-unload 900` (command line): after that
  many idle seconds the engine ends and hands back its VRAM **and its pinned
  RAM tier** (an RTX 3090 with Maya-S24: 22.9 GB VRAM and 79 GB RAM given
  back), the dashboard keeps listing the model as `unloaded`, and the next
  request reloads it (about a minute before the first token).

**Why option 2.** Maya runs Qwen-3.8-Flash-Next too (`--model cyber-frost`,
peasantsmith's Q5_K/IQ4_NL GGUF of Blackfrost-AI's CYBER-FROST-3.8 fine-tune),
so Hy4-Flash and the QFN model live in **one install on one port**. Switching
between them is a model name in the request, or one `POST /models/load`: no
service juggling, no rebuild, no second provider endpoint to keep aligned. The
cost is honest and unmeasured: QFN leaves strata's engine — tuned for this card
over a month of work in docs/strata.md — for Maya's Qwen path. strata stays
installed as the fallback, one `systemctl start strata` away (§4.4).

## 2. What this box has to work with

Measured on donnager 2026-11-20 (`ssh donnager`):

| | |
| --- | --- |
| GPU | CMP 170HX, 65536 MiB, cc 8.0, driver 610.57.04 |
| Host RAM | 94 GiB total; strata alone is 56 GiB used, ~38 GiB available |
| CPU | Xeon W-3235, 12 cores / 24 threads |
| Disk | `/` on `nvme0n1p3`, 267 GB free; `/home` on `nvme0n1p4` (same NVMe), 724 GB free |
| Live backends | `strata` active, `llama-swap` inactive |
| PCIe | **x4, Gen1 (~0.85 GB/s measured, ~1.7 with the Gen2 unlock)** — docs/cmp170hx.md §1 |

Maya sizes a model by **VRAM + RAM together** (`docs/MEMORY.md`): this box is
one 158 GB pool, which is the top of its recommended band for Hy4-Flash
Maya-M (80-96) and inside it for Maya-L (104-128).

| Hy4-Flash quant | held in RAM+VRAM | model file | meant for | non-expert VRAM at 32K |
| --- | --- | ---: | --- | ---: |
| Maya-XS (2-bit experts) | 52 GB | 44.8 GB | 56-64 | 9.83 GiB |
| Maya-S (2/3-bit) | 64 GB | 53.0 GB | 68-80 | 10.13 GiB |
| **Maya-M (3-bit, 4-bit on 7 layers)** | **76 GB** | **68.4 GB** | **80-96** | **10.99 GiB** |
| Maya-L (4-bit, 5-bit on 5 layers) | 100 GB | 89.5 GB | 104-128 | 11.12 GiB |

Every size shares one 63.4 GB n-gram table (hard-linked into each folder), plus
the MTP block file (7.5 GB on SSD, about 4 GiB of VRAM when drafting) and a
DFly2 drafter (0.9 GB, ~0.7-0.9 GiB of VRAM) for when the MTP block does not
fit. Disk for Maya-M: **~141 GB**. CYBER-FROST is one 112.5 GB GGUF plus its
0.9 GB mmproj: **~113 GB**. Both together, ~254 GB, which is why
`--models-dir` points at `/home` and not at `/`.

Maya-M was the pick from the paper sizes. Everything that is not a routed
expert needs ~11 GiB of VRAM at a 32K context, so the card has ~52 GiB for the
expert pool and Maya-M's 76 GB set is nearly all resident. On this box, though,
Maya-M measured 9.1 tok/s decode with 4,879 of 20,992 experts on the CPU lane,
while Maya-XS measured 37.9 tok/s (§5); XS is now the default `startConfig`.
Maya-L fits the pool but parks ~40 GB of experts out of VRAM. Switching Hy4
sizes later is `--setup --hy4-quant maya-l` (same model name, same config).

## 3. The PCIe link is the open question

Maya's tiering assumes a normal x16 link. `docs/AGENT_BENCH.md` counts
`ram_fetch` as "RAM-tier experts fetched **over PCIe** a token", and its own
calibration log (docs/DGX_SPARK.md) compares the two paths directly:

```
CPU lane: 13 threads, an expert 0.171 ms on the CPU vs 0.117 ms over PCIe
```

That PCIe figure is a healthy link. On a Gen1 x4 CMP 170HX the same transfer is
30-50x slower, so Maya's per-expert choice should land on the CPU lane, and
decode speed then belongs to the 12-core Xeon and 8-channel DDR4 rather than to
the card. For Hy4-Flash specifically this is the designed path, not a
degradation: `docs/MEMORY.md` — "everything but the routed experts has to fit
on the card; the experts that do not fit are **computed on the CPU from RAM**".
The V100 reports in the changelog (16 GB and 12 GB cards, "with the CPU
computing the other experts") are the closest published analogue for the
resident-expert fraction we will have.

What to read on the first run: the engine's load lines for the expert pool size
and the CPU/PCIe choice, `nvidia-smi` for what the card actually holds, and
Maya's **Monitor** page for the per-GPU fill. `./maya.sh --report` writes
`maya-report.txt` with the hardware, the setup and the engine's speed lines.
`./maya.sh --calibrate` / `--speed-calibration` are what tune the CPU lanes, and
they have to run in a terminal: a service start measures nothing.

Build side: `CMakeLists.txt` needs `find_package(CUDAToolkit REQUIRED)`,
`CMakeLists.txt:110` defaults `CMAKE_CUDA_ARCHITECTURES` to 120, but
`maya.py:arch_setting` overrides it with the compute capabilities of the cards
it picked, so the 170HX is compiled for 80 without being told. Maya finds nvcc
from `PATH`/`CUDA_PATH`/`/usr/local/cuda*`/`/opt/cuda*`, and `nvcc_range` accepts
CUDA >= 12.0 for sm_80 with no upper bound (CUDA 13 is fine for Ampere). The
flake's `devShells.maya` supplies nvcc 13.4.92 with **gcc 13** as the host
compiler, because nixpkgs' own stdenv here is gcc 16.2 and nvcc will refuse a
host compiler that new; `--host-compiler g++-13` is the escape hatch if it ever
picks one anyway.

**Measured on the first run here (2026-11-20, Maya and strata both loaded).**
The engine's own lines, from `/home/maya/src/maya-hy4-flash-maya-m.log`:

| Line | What it says here |
| --- | --- |
| VRAM it got | `14.6 GB of VRAM over 1 GPUs` (strata held 49.3 GB of the 64 GB at the time, `nvidia-smi` per-process: strata 49302 MiB, maya-hy4 15100 MiB) |
| Expert placement | `CPU lane: 164 of 20992 routed experts in VRAM (1%), the rest on 12 CPU threads from the model's file` |
| Context | `context 32768`, chosen by Maya; KV in 8-bit rows (`0.73 GB` at 32K, F16 would be `1.29 GB`) |
| Prompt chunk | `prompt chunk: 1024 tokens` (auto: the largest of 4096 / 2048 / 1024 the remaining VRAM holds) |
| Engram table | `4 layers, the table read from the disk a row at a time` |
| Load time | `loaded in 28.2 s`, `warmed up in 20.5 s` |
| Pictures | vision tower `815 MB in host memory`, up to 829 MB on the card while one is read, "no VRAM kept for pictures" |
| Speed, one request | 29 prompt tokens in 11.7 s (**2.5 tok/s prefill**), 42 tokens in 19.9 s (**2.1 tok/s decode**), draft 38 proposed / 28 accepted |

That is the starved case: the card already had 15 GB free, so Maya put 99% of the
routed experts on the CPU lane and 2.1 tok/s is what a 12-thread CPU lane costs.
It is not the answer to the PCIe question — the same engine with the card to
itself should hold a much larger expert share in VRAM. The clean run is §4.2's
last step with strata stopped, and `./maya.sh --report` afterwards.

## 4. Install plan

### 4.1 Pre-flight

1. Disk: `df -h /home` — needs ~245 GB for both models (measured: Hy4 Maya-M is
   131.8 GB in 2 files), ~132 GB for Hy4 alone.
2. Outbound HTTPS to huggingface.co (the setup prints every download and its
   sha256 before starting it; it continues where a download stopped).
3. **Done 2026-11-20.** The rebuild with `services.maya.enable = true` created
   uid/gid `maya` (988/986), `/home/maya` 0750 maya:maya, `/home/maya/models`,
   `/etc/maya/setup.sh` 0755, and opened 8080 (nothing listens on it yet). It
   started no service and left strata running.
4. **Done 2026-11-20:** `/home/maya/maya-api.key` (0600, maya-owned) already
   holds the API key, generated before §4.2 so the pi and Open WebUI clients can
   be configured first. The setup script's key order is existing config, then
   this file, then generate, so it reuses this one. pi's copy is in
   `~/.pi/agent/auth.json` as `maya` (docs/maya.md §4.4).

### 4.2 One-time setup (on donnager)

The whole pinned command lives in `hosts/donnager/files/maya-setup.sh`, which
the module installs at `/etc/maya/setup.sh`:

```sh
sudo -u maya /etc/maya/setup.sh
```

What it pins, in order:

| Step | Command |
| --- | --- |
| Build shell | copies `flake.nix` + `flake.lock` into `/home/maya/flake`, then `nix develop /home/maya/flake#maya -c ...` (self-wrapping, only when `nvcc` is missing) |
| Checkout | `git clone https://github.com/mw00/project-maya.git /home/maya/src` at `v1.1.93` |
| API key | reuse the key an existing `maya-*.json` carries, else `/home/maya/maya-api.key`, else generate one and print it once |
| Hy4-Flash | `./maya.sh --setup --model hy4-flash-maya-xs --models-dir /home/maya/models --host 0.0.0.0 --port 8080 --api-key "$KEY" --yes --download-model --env MAYA_HY4_SLOT_KEEP=1` |
| Qwen | the same with `--model cyber-frost` |
| Calibrate | opt-in (`CALIBRATE=1`): `./maya.sh --config <cfg> --speed-calibration --no-start` per config. Off by default now: it loads the model, and it measures nothing useful while strata is resident |
| Idle unload | writes `"idle_unload_s": 900` into each config (skip with `IDLE_UNLOAD=0`) |
| Verify | lists the `maya-*.json` files it wrote and each one's model name, host, port, context |

Flags deliberately **not** pinned: `--context` (Hy4 needs more VRAM the longer
the context and Maya "picks the context that fits the card", 4K to 1M — pin it
later with `--setup --context N` once the load lines are known) and `--no-vision`
(both models read pictures; Hy4's needs no VRAM of its own since v1.1.69).

`--drafting on` **is** pinned, and that is a deliberate change from the default.
`--yes` means `--drafting measure`, which loads the model twice to time the
drafter (docs/SETUP.md: "`on` = draft with it, `off` = without it - both skip the
measuring"). Running that measurement on a box with strata resident loaded 112 GB
of CYBER-FROST against strata's 54.7 GB and left 7 GB of RAM free; the number it
would have produced measures a starved machine anyway. The measurement belongs in
the window of docs/maya-runbook.md §5, with the card to itself.

`--yes` takes the recommended answers; `--download-model` is what actually lets
the download start; `--plain` gets the text setup if the script is ever run from
a pipe. The setup screen's whole output is also in `maya-setup.log`.

Updating later: `cd /home/maya/src && git fetch && git checkout <tag>`, then
run the pinned setup (`sudo -u maya /etc/maya/setup.sh`) as in
[docs/maya-runbook.md](maya-runbook.md) §2b. It rebuilds the engines, restores
`idle_unload_s` and `MAYA_HY4_SLOT_KEEP=1`, and
does not download the model again. Do not start the unit straight after the
checkout: its old PATH had no `sh` for Nix's ninja and no gcc/g++ for nvcc, so
Maya's automatic rebuild failed. `--import-model FOLDER` / `--model-dir DIR`
take files downloaded some other way, matched by size and sha256.

**The four things that broke on the first run here, all now in the script.**

1. `nix develop /etc/nixos#maya` as the maya user: `repository path '/etc/nixos'
   is not owned by current user` (libgit2 error 7), and `git clone /etc/nixos`
   says the same in git's words (`detected dubious ownership in repository at
   '/etc/nixos/.git'`). Giving the flake to `/etc/maya/flake` via
   `environment.etc` does not help either: `.source` and `.text` both land as a
   symlink into `/etc/static`, which is dangling inside the store copy nix makes
   of a flake directory (`environment.etc` has no `forceCopy`; that option
   belongs to `users.<name>.files`). Copying the two files into
   `/home/maya/flake` works: a directory is a path flake, nothing has to be
   owned, and `devShells.maya` needs only the locked nixpkgs input.
2. Maya takes `.venv/bin/<tool>` before PATH's (maya.py's `venv_tool`), and pip
   wheel binaries are not executable on NixOS: the engine configure died on
   `-DCMAKE_MAKE_PROGRAM=/home/maya/src/.venv/bin/ninja` with "NixOS cannot run
   dynamically linked executables intended for generic linux environments".
   `cmake` dodged the same trap by accident - `pick_cmake` runs `--version` and
   the wheel scored (0,0), so the shell's cmake 4.4.4 was used. `fix_venv_tools`
   now links the shell's ninja and cmake over the venv's copies. The venv exists
   only after Maya's own setup created it, so the script relinks and retries the
   Hy4 setup once; a stopped setup keeps everything it already did.
3. The setup's last act is to start the model in the foreground. Ctrl+C there
   stopped the script as well (`EXIT=130`) with CYBER-FROST never attempted, so
   the script now runs `trap '' INT`: Maya's python installs its own handler and
   still stops on Ctrl+C, the script goes on to the next model. `--no-start` is
   passed on both setups too (maya.py's own wording: "set up, but do not start the
   dashboard"), and the Ctrl+C is what ends the run when it starts anyway.
4. Run `git pull` in `/etc/nixos` as antoine, not with `sudo`: root has no GitHub
   key (`Please make sure you have the correct access rights`), and /etc/nixos is
   antoine-owned. Rebuild with `sudo nixos-rebuild switch --flake .#donnager`.

With the engine compiled, the model step says what it is fetching in plain
numbers - for Maya-M: 131.8 GB in 2 files, the second one shared with Maya-XS
(`Hy4-Flash-Maya-XS-IQ2_XXS-00002-of-00002.gguf`, the n-gram table), from
`peasantsmith/Hy4-Flash-Maya-GGUF`, `776 GB free there`, and the exact resumable
`curl` commands it uses. Measured throughput here: 113 MB/s, 2 files at once,
18 minutes for 132 GB.

### 4.3 NixOS modules `strata.nix` and `maya.nix`

`hosts/donnager/maya.nix`: `services.maya.enable` (set **true** in
`hosts/donnager/default.nix`), `srcDir` (`/home/maya/src`), `modelsDir`
(`/home/maya/models`), `startConfig` (`maya-hy4-flash-maya-xs.json` by
default), `ramTierMaxGb` (58) and `fairSliceSeconds` (15, set in
`default.nix`). The unit is upstream's own systemd shape:

```nix
ExecStart = "/home/maya/src/maya.sh --config /home/maya/src/maya-hy4-flash-maya-xs.json";
```

**Who owns the boot slot.** `services.strata.enable` is now a boot-slot flag,
not an install flag: `false` drops only strata's `wantedBy` and leaves its unit
startable by hand. Maya's `wantedBy` is
`lib.mkIf (!config.services.strata.enable) [ "multi-user.target" ]`, so Maya
boots with `services.strata.enable = false`. To give the boot slot back to
strata, set it to `true` and rebuild. Either way `systemctl start maya` /
`systemctl start strata` swaps without a rebuild through `Conflicts=`.

**The guard that makes installing early safe.** `unitConfig.ConditionPathExists =
"/home/maya/src/maya.sh"`. Without it, an enabled Maya on a box where §4.2 has not
run would fail ExecStart every time and `Restart = "on-failure"` would re-fail it
every 30 seconds forever.

Measured on donnager 2026-11-20 with the engine absent (`sudo systemctl start maya`):
the unit is skipped cleanly - journal `Project Maya inference engine ... skipped,
unmet condition check ConditionPathExists=/home/maya/src/maya.sh`, `Result=success`,
`ActiveState=inactive`, no restart attempts. What the condition does **not** do is
block `Conflicts=`: strata went inactive anyway and took 5 s to bring back with
`sudo systemctl start strata`. So the guard prevents the failure loop, not the
hand-over: starting Maya before §4.2 has run is harmless but pointless, and it costs
strata until you start it again.

- Port, host and API key are **not** in the unit: they are in the config the
  setup script wrote. Passing `--port` to `maya.sh --config ...` is not what
  upstream's systemd recipe does.
- `TimeoutStartSec = 3600`, `TimeoutStopSec = 600`: a big model at a long
  context takes minutes to load (it pins its expert tier and warms caches) and
  minutes to save conversations and free the GPUs. systemd kills a unit that is
  not up in time and then loads it again, forever.
- `Environment`: `HOME=/home/maya` (Maya keeps
  `~/.config/project-maya/drive-reads.txt`, a system user's default
  `/var/empty` is not writable), `LD_LIBRARY_PATH=/run/opengl-driver/lib` for
  the stub-libcuda trap recorded in `hosts/donnager/strata.nix`, `PATH` with
  bash, gcc13, nvcc, cmake and ninja (a checkout update makes the service
  rebuild), `MAYA_RAM_TIER_MAX_GB=58` and `MAYA_FAIR_SLICE_S=15`.
- `LimitMEMLOCK = "infinity"` for the pinned expert tier, same as strata's PLE
  table. **Not measured for Maya yet** (§5).
- `conflicts = [ "strata.service" ]`, mirrored in `strata.nix`: Maya pins
  "most of the free RAM (all but about 6 GB)" for its expert tier while strata
  alone is 56.4 GiB RSS of 94 GiB, so the two never run at once.
- `systemd.tmpfiles.rules` create `/home/maya` (0750 maya:maya) and
  `modelsDir` at activation.

Flake side: `devShells."${system}".maya` from `llmPkgs` —
`cudaPackages.cuda_nvcc` (13.4.92), `cudaPackages.cuda_cudart`,
`cudaPackages.libcublas` (the toolkit's `CUDA::cublas`, which `CMakeLists.txt:193`
links), `gcc13`/`g++13` exported as `CC`/`CXX`, `cmake`, `ninja`, `make`,
`python3`, `git`, `pkg-config`. It is a build shell, not a runtime dependency:
the service runs the out-of-tree engine.

Both flag states were checked with `nix eval` (2026-11-20), not just written:
with `enable = false` the `maya` user, `/home/maya`, `/home/maya/models`,
`/etc/maya/setup.sh` and port 8080 exist and no unit does, `strata` is
untouched (`wantedBy` is `[]` for strata, its unit is still installed); with
`enable = true` the unit resolves to
`ExecStart = /home/maya/src/maya.sh --config /home/maya/src/maya-hy4-flash-maya-xs.json`,
`Environment = [ PATH=... HOME=/home/maya LD_LIBRARY_PATH=...
MAYA_RAM_TIER_MAX_GB=58 MAYA_FAIR_SLICE_S=15 ]` (rechecked 2026-12-03),
`TimeoutStartSec 3600`, `TimeoutStopSec 600`, `LimitMEMLOCK infinity`,
`conflicts = [ strata.service ]`, and strata gains the `maya.service`
conflict. That eval is also what caught the module-merge trap
recorded at the top of `hosts/donnager/maya.nix`.

### 4.4 Switching

**Inside Maya (the point of option 2).** One endpoint,
`http://192.168.68.128:8080/v1`, and two model names — Maya's ids are fixed in
`maya.py`: `hy4-flash` (`HY4_MODEL_NAME`, line 845) and `cyber-frost-3.8-ps`
(`QWEN_MODEL_NAME`, line 761; unsloth's smaller `qwen3.8-flash-next` if that
quant is ever set up). Three ways to switch:

1. Send the other model name — "a request for a model that is not loaded swaps
   to it". First token waits for the load (expect minutes for these sizes).
2. Warm it first: `curl -X POST -H "Authorization: Bearer $KEY" -H 'Content-Type: application/json' -d '{"model":"hy4-flash"}' http://127.0.0.1:8080/models/load`, and `POST /models/unload` to give the card back. `GET /models/sse` watches the state.
3. Maya's own dashboard on `http://127.0.0.1:8080`: the Models page loads,
   unloads and deletes every model set up on the machine.

`idle_unload_s = 900` (§4.2) is what keeps the card and the RAM free between
sessions instead of holding 76 GB of pinned tier overnight.

**Clients.**

- **pi (rocinante):** configured 2026-11-20. Provider `maya` in
  `~/.pi/agent/models.json`, `baseUrl http://192.168.68.128:8080/v1`, two model
  entries: `hy4-flash` at 32768 (measured, this is what Maya chose for this card)
  and `cyber-frost-3.8-ps` at 131072 (**placeholder** — set it to what the CYBER-FROST
  setup writes), the key in
  `~/.pi/agent/auth.json` as `{"maya":{"type":"api_key","key":"..."}}` (0600,
  outranks env vars), and `~/.local/bin/pi-backend [strata|maya|maya-qwen]`
  sets the default for a NEW session (`maya` → `hy4-flash`, `maya-qwen` →
  `cyber-frost-3.8-ps`); `pi --provider maya --model hy4-flash` is the immediate
  form. 8080 answers as soon as Maya is started (`systemctl start maya`, or
  `cd /home/maya/src && ./maya.sh --config maya-hy4-flash-maya-xs.json`).
- **Open WebUI (donnager):** Maya is an OpenAI-compatible endpoint at
  `http://127.0.0.1:8080/v1`. `openwebui.nix` sets that as the default provider
  and supplies the required key from an agenix EnvironmentFile; the UI can
  still add the same endpoint as a per-chat pick. With `--host 0.0.0.0` Maya
  answers `401 missing or wrong API key` without a key.

**Back to strata (the fallback).** `sudo systemctl start strata` stops Maya
(`Conflicts=` both ways) and starts QFN on 8081 with the engine tuned in
docs/strata.md. Persistent choice is one flag in `hosts/donnager/default.nix`:
`services.strata.enable = false` boots Maya, `true` boots strata - then rebuild.
Without a rebuild the hand-over is `systemctl start maya` / `systemctl start
strata`. Budget minutes for a
swap in either direction: Maya's load and unload are slow (§4.3), strata's park
and checkpoint paths are the fast ones.

Measured on the box 2026-11-20, before §4.2: `sudo systemctl start maya` on a machine
with no `/home/maya/src` skips maya (unmet condition) and still stops strata;
`sudo systemctl start strata` restored it 5 s later, `active` on 8081 since. Maya's
unit is `linked` (installed, not enabled), which is what `wantedBy` gated off
`!services.strata.enable` looks like in `systemctl show -p UnitFileState`.

### 4.5 The RAM tier, measured, and the 58 GiB cap in the unit

What the box reported at the moment a model was about to load, with strata
stopped, taken from `/proc/meminfo`:

```
MemTotal:      98615664 kB   = 94.03 GiB
MemAvailable:  92863216 kB   = 88.55 GiB     (MemFree 1611408 kB = 1.54 GiB)
SwapTotal:     12025852 kB   = 11.47 GiB     (SwapFree 11546856 kB = 11.01 GiB)
zfs: arc 6.17 GiB above its 0.10 GiB floor   (arcstats: arc 6611902976, c_min 107374182)
```

- "88 GB free" is not 88 GB free: 51 GiB was reclaimable page cache (the 51 GiB
  strata had just stopped holding; `buff/cache` 51 GB against `free` 1.5 GB), and
  Maya itself adds ZFS's reclaimable ARC on top of `MemAvailable` (its `mem_gb`,
  with `zfs_arc_gb` and the comment that `MemAvailable` leaves it out).
- Maya's expert-pool formula (docs/SETTINGS.md, "RAM as the expert pool") is
  resident tier `0.7 x MemAvailable + 0.8 x SwapFree`, streamed rows
  `0.15 x MemAvailable`: **70.2 GiB pinned** here, and its "floor" - what it
  leaves for everything else - is `max(4 GiB, 12% of RAM)` = 11.3 GiB.
- strata alone keeps 61.6 GiB (`MemoryCurrent=66151907328`), and Maya choosing
  70 GiB pinned is 9 GiB more than that, against a 94 GiB machine.
- 88 GB is Maya's **pool**, not its pinned tier: the tier plus the experts it
  reads through the page cache plus the 63.4 GB n-gram table on the SSD. Capping
  the pinned part is headroom for the kernel, the python server and the page
  cache, not lost reach.

So `hosts/donnager/maya.nix` adds `services.maya.ramTierMaxGb` (default **58**,
0 = Maya chooses) and puts it in the unit as `MAYA_RAM_TIER_MAX_GB=58`.
That is 58 GiB pinned where strata keeps 61.6, and the rest of the pool stays
available to the page cache. Maya enforces it at load (`ram tier cap: 58.0 GiB`),
refuses a cap above free RAM, and `MAYA_RESIDENT_TIER_GB` / `MAYA_RAM_RESERVE_GB`
/ `MAYA_STREAM_GB` are the neighbouring knobs. Without a rebuild it can be set in
`/home/maya/src/maya.env` (docs/SETTINGS.md "Running outside NixOS packages":
`maya.sh` reads `maya.env` from its own directory).

### 4.6 What the two configs say, read off the box (2026-11-20)

Both configs are on disk; the unit boots the XS file (§4.3). The Maya-M config
below stays selectable with `services.maya.startConfig`.

| | `maya-hy4-flash-maya-m.json` | `maya-cyber-frost.json` |
| --- | --- | --- |
| `exe` | `build/maya-hy4` | `build/maya`, plus `build-vision/bin/maya-vision` for pictures |
| `model_name` | `hy4-flash` | `cyber-frost-3.8-ps` |
| `--pack` | `/home/maya/models/Hy4-Flash-Maya-M/maya-hy4` | `/home/maya/models/CYBER-FROST-3.8-PS/pack` |
| other args | `--max-context 32768`, `--mtp` | `--native`/`--ple-gguf` the one gguf, `--spec 4`, `--prefill auto`, `--expert-cache auto`, `--max-context 262144`, `--kv int8`, `--expert-profile pack/expert-profile.bin`, `--vision`, `--mtp pack/mtp` |
| `reasoning_effort` | `high` | `xhigh` |
| sampling | temp 0.9, top_p 1.0 | temp 1.0, top_p 0.95, top_k 20 |
| `idle_unload_s` | 900 | 900 |

`idle_unload_s` was **not** in either config until this afternoon: the pinned
script's tail step (the one that adds it) never ran, because the run before it was
interrupted mid-calibration. Both were patched with the same snippet the script
uses (`idle_unload_s = 900`), as the `maya` user with
`/home/maya/src/.venv/bin/python3` - bare `python3` is only on PATH inside
`nix develop`, which is why the script's own tail step works and a `sudo python3`
outside it does not.

Disk, `du -sh` (GiB, not the decimal GB of `tools/hy4/download.json`):

- `Hy4-Flash-Maya-M` **132 GB**: `Hy4-Flash-Maya-M-IQ3_XXS-00001-of-00002.gguf` 64,
  the shared second shard - named `Hy4-Flash-Maya-XS-IQ2_XXS-00002-of-00002.gguf` -
  60, `Hy4-Flash-mtp-BF16.gguf` 7.0, the DFly2 drafter 858 M,
  `mmproj-Hy4-Flash-Maya-XS.gguf` 749 M, pack metadata 4.8 M. So the Maya-M
  quantization is IQ3_XXS, and its second shard is a file shared with the XS
  quant: the two quants do not cost 2x on disk.
- `CYBER-FROST-3.8-PS` **108 GB**: `CYBER-FROST-3.8-PS-GUFF-Q5_K_M.gguf` 105
  (112534603328 bytes, matching `tools/qwen/download.json`'s 112.5 GB), `pack/`
  2.3 (`dense.bin` 1.5, `expert-profile.bin`, `native_experts.txt`, `mtp/`,
  `tokenizer/`), `vision/mmproj-F16.gguf` 863 M.
- `pack/native_experts.txt` header: `strata native experts v3: layer gu_type
  d_type offset blob_bytes gate_off up_off down_off ... (n_expert 512, total
  78014054400; absolute offsets in CYBER-FROST-3.8-PS-GUFF-Q5_K_M.gguf, or in the
  named shard(s) beside it)` - 72.7 GiB of experts with offsets **inside the
  single gguf**, no separate expert shards, which is what `--native` reads.
- Both configs carry the same `api_key` as `/home/maya/maya-api.key`, both bind
  `0.0.0.0:8080`, both write their own log next to the config.

## 5. Not verified on this box yet

Installed and checked so far (2026-11-20): the module evaluates and activates the
user, directories, setup script and firewall rule; the engine is compiled
(`build/maya-hy4`, 52 targets, sm_80) and Hy4-Flash Maya-M is downloaded
(131.8 GB, sha256 checked) and configured (`maya-hy4-flash-maya-m.json`, context
32768, drafting on with the MTP block, API key from `/home/maya/maya-api.key`);
the pi provider exists; `systemctl start maya` is wired to stop strata. Also done
later the same day: the CYBER-FROST setup (`maya-cyber-frost.json`, 108 GB on disk,
context 262144, its own MTP measurement), `idle_unload_s = 900` in both configs, and
the 58 GiB tier cap in the unit (§4.5, §4.6). A bench on 2026-11-20 measured
Maya-XS at 37.9 tok/s decode against Maya-M at 9.1 tok/s, with 4,879 of 20,992
routed experts on the CPU lane for Maya-M (`maya-bench.txt`); that moved the
default to XS. Still not done: the drafter calibration in §5.

Everything below is a claim from upstream's docs, not a measurement here:

1. ~~A second `--setup` keeps both models in one install.~~ **Measured:** after
   both setups `ls` shows `maya-hy4-flash-maya-m.json` and `maya-cyber-frost.json`
   side by side, the Hy4 one untouched apart from the `idle_unload_s` key added by
   hand, with different `exe` (`build/maya-hy4` vs `build/maya`), different
   `--pack`, and different sampling per model. `/v1/models` after a start that
   loads both is still to be seen.
2. ~~The config filenames.~~ **Measured:** `--setup --model hy4-flash-maya-m`
   wrote `maya-hy4-flash-maya-m.json`, named after the *setup* id, and inside it
   `"model_name": "hy4-flash"` is what the API takes. `startConfig` was set to
   that name at install time, then moved to the XS file after the bench in §5.
   The config also carries `host`, `port`, `api_key`, `log`,
   `reasoning_effort: "high"` and a `thinking budget: 32768 tokens`.
3. **Expert-pool residency and the CPU/PCIe choice on a Gen1 x4 link** (§3):
   partly answered (§3's measured block: 164 of 20992 experts in VRAM when the
   card had only 15 GB left). The clean number still needs strata stopped.
4. **Whether Hy4's n-gram table and CYBER-FROST's table can share page cache
   with everything else** on a single NVMe while strata's 26.8 GiB PLE table is
   also mapped — they cannot run together, but the swap sequence is untested.
5. `LimitMEMLOCK=infinity` and Maya's pinned tier: like strata, a cgroup
   `MemoryMax` would count the reclaimable page cache holding the mmap'd tables,
   so nothing is capped until it is measured.
6. The MTP block file is published on the Hub as a `.gguf_file` (outside the
   Hub's size list) at `mtp_revision`; `tools/hy4/download.json` says the setup
   "takes only a copy already on the PC" until it is uploaded. If drafting is
   missing, Maya falls back to DFly2 (0.7-0.9 GiB of VRAM) or no drafting.
7. Hy4-Flash has **no `--parallel`** yet (one request at a time). pi's
   `parallel_requests: 4` against a Maya model is therefore not a thing to
   expect.
8. Maya's web UI keeps chats in the browser and its MCP-tool and file-reading
   features are untested against Open WebUI here.

## 6. Rollback

Set `services.maya.enable = false` and `services.strata.enable = true`, then
rebuild: Maya's unit, user and etcpin disappear, strata boots again, models stay
on disk. `nixos-rebuild --rollback` restores the previous generation. Deleting the model files is
`rm -rf /home/maya/models/*` or Maya's own Models page.

## 7. Sources

- [Project Maya](https://github.com/mw00/project-maya), tag `v1.1.93`
  (`4c85ea5bbf54`, 2026-12-03); Hy4-Flash landed in `v1.1.68` (2026-11-19,
  PR #1040 by @needmorevram). [Release notes](https://github.com/mw00/project-maya/releases/tag/v1.1.93).
- `docs/MODELS.md` (Hy4 sizes, 185-262; Qwen/CYBER-FROST), `docs/MEMORY.md`
  (pool sizing, "The floor"), `docs/SETUP.md` (options table 186-219, systemd
  recipe 146-185, idle unload 232-250), `docs/SETTINGS.md` (Hy4-Flash
  2330-2430, Qwen-3.8-Flash-Next 2262-2330, `MAYA_MODEL_MANAGEMENT` 233).
- `tools/hy4/download.json` (file names, sizes, sha256, `memory_gb`,
  `plan.need_gib`, MTP and DFly2 drafters), `tools/qwen/download.json`
  (CYBER-FROST-3.8-PS 112.5 GB at commit `32867bb9e228`, mmproj from unsloth at
  `766911a6b736`).
- `maya.py` `nvcc_range` (1477-1481), `find_nvcc`/`nvcc_candidates`
  (1484-1525), `arch_setting` (2598-2603), model names (761, 779, 845);
  `CMakeLists.txt:106-193` (`CUDAToolkit`, `CUDA::cublas`).
- Model cards: [peasantsmith/Hy4-Flash-Maya-GGUF](https://huggingface.co/peasantsmith/Hy4-Flash-Maya-GGUF),
  [tencent/Hy4-flash](https://huggingface.co/tencent/Hy4-flash) (Tencent Hy
  License 1.0, `LICENSE.hy4-flash`),
  [peasantsmith/CYBER-FROST-3.8-PS-GUFF](https://huggingface.co/peasantsmith/CYBER-FROST-3.8-PS-GUFF)
  (Qwen Community License 1.0, `LICENSE.qwen-community-1.0`).
- donnager's own numbers: `docs/strata.md` §4.5 (56.4 GiB RSS of 94 GiB at
  256K), `docs/cmp170hx.md` §1 (x4, Gen1, ~0.85 GB/s measured).
