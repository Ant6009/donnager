# Running NemoChonk Nano 95B-A7B Preview on donnager

Status: **planned, repo staged 2026-12-18**. Not enabled at boot; Maya keeps
the boot slot. `services.nemo.enable = false` installs the unit without giving
it a boot slot. `systemctl start nemo` is the one-command swap.

## Why NInfer-all

- The model is 95.2B total and 6.7B active, MXFP4 routed experts, 1M-token
  source context, text and image input. Official model card:
  <https://huggingface.co/mistralai/NemoChonk-Nano-95B-A7B-Preview>.
- Mistral's vLLM fork supports SM90 and SM100/SM103 only, so it cannot run on
  donnager's CMP 170HX, which is SM80.
- NInfer-all supports SM80. With `--expert-residency host` it keeps about
  6.3 GiB of fixed weights on the card and pins about 44.6 GiB of routed
  experts in system RAM, which fits the 64 GiB card and 94 GiB RAM when Maya
  and strata are stopped.
- The WaveCut artifact bundles the tokenizer, chat template, Pixtral vision
  encoder and MTP drafter. The readily available GGUFs are text-only.

Sources:

- <https://github.com/mistral/Mistral5-NemoChonk-Preview>
- <https://iamwavecut.github.io/ninfer-all/docs/gpus.html>
- <https://iamwavecut.github.io/ninfer-all/docs/mistral5.html>
- <https://huggingface.co/WaveCut/NemoChonk-Nano-95B-A7B-Preview-MXFP4-NInfer-all>

## What is where

| Item | Location |
| --- | --- |
| port | 8082 |
| engine | `/var/lib/nemo/ninfer` symlink to the pinned release |
| config | `/var/lib/nemo/config/nemochonk-nano-host.ini` |
| model | `/var/lib/nemo/models/NemoChonk-Nano-95B-A7B-Preview-MXFP4-ninferall-v4.ninfer` |
| run script | `/etc/nemo/run.sh` |
| setup script | `/etc/nemo/setup.sh` |
| API key | existing agenix `maya-api-key`, exported as `OPENAI_API_KEY` |
| API model alias | `nemochonk-nano`, set with `--model-id` |

The engine and model live out of the Nix tree, the same as Maya and strata.
Nix owns the systemd unit, the service user, the tmpfiles directories and the
two pinned scripts.

## Install

Run as the service user, with Maya and strata stopped:

```sh
sudo systemctl stop maya strata || true
sudo -u nemo /etc/nemo/setup.sh
```

The setup script verifies the NInfer release archive against its published
SHA-256 and the model artifact against the Hugging Face LFS oid.

NInfer's binaries are generic-linux ELFs; `/etc/nemo/run.sh` and
`/etc/nemo/cli.sh` launch them through a copy of the Nix glibc loader placed
in `/var/lib/nemo/ninfer`. The copy has to sit beside the launchers because the
NInfer launcher finds `backends/` relative to `/proc/self/exe`; invoking the
loader directly from `/nix/store` makes it look in the wrong directory. Use
the wrappers rather than calling the binaries directly.

Smoke test before starting the server:

```sh
sudo -u nemo /etc/nemo/cli.sh \
  --expert-residency host \
  --max-context 512 \
  --reasoning-effort low \
  --temperature 0 \
  --max-new 80 \
  --prompt 'What is the capital of France? Reply with only the city name.'
```

Then:

```sh
sudo systemctl start nemo
journalctl -u nemo -f
curl -s http://192.168.68.128:8082/health
KEY=$(sudo nix run github:ryantm/agenix -- -d secrets/maya-api-key.age | sed -n 's/^OPENAI_API_KEY=//p')
curl -s -H "Authorization: Bearer $KEY" http://192.168.68.128:8082/v1/models
```

Never print the key. Use the decrypted value only in the shell command that
needs it.

## Switching

Nemo declares `Conflicts=` against Maya and strata. Systemd conflicts are
symmetric, so `systemctl start nemo` stops the others:

```sh
sudo systemctl start nemo     # stops maya and strata
sudo systemctl start maya     # stops nemo and strata
```

Check after a switch:

```sh
systemctl is-active nemo maya strata
nvidia-smi --query-gpu=memory.used,memory.free --format=csv,noheader
free -g | head -2
journalctl -u nemo -n 100
```

## Memory and context

- Configured at 1,048,576 tokens, four times the model's native 262,144.
  NInfer accepts this with plain RoPE; Mistral 5 Nano refuses `--rope-yarn`.
  Quality beyond the native window is not validated, so expect degradation
  on long prompts. Keep `--expert-residency host`.
- `--expert-residency host` is the safe baseline. `device` keeps about 51.7 GiB
  of text weights on the card before context, workspace, vision and drafter,
  so it may fit only at small contexts. Benchmark before changing the default.
- Do not add `MemoryMax`. Cgroup accounting includes the page cache holding
  the model file, as documented in `docs/strata.md`.
- `LimitMEMLOCK=infinity` is set because the routed experts are pinned.

## Clients

Pi on rocinante and pihub can use a provider with:

- base URL: <http://192.168.68.128:8082/v1>
- model: `nemochonk-nano`
- bearer key: the existing Maya key from `~/.pi/agent/auth.json` or
  `/srv/pi/agent/auth.json`

If Nemo becomes the default for Open WebUI or 42, change
`OPENAI_API_BASE_URL` in `hosts/donnager/openwebui.nix` and `[llm].base_url`
in `hosts/donnager/default.nix`. Keep both on Maya until a Nemo session has
been measured.

## Rollback

```sh
sudo systemctl stop nemo
sudo systemctl start maya
```

Then point clients back to `:8080` and model `hy4-flash`.
