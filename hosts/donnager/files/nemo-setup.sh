#!/usr/bin/env bash
# One-time, idempotent out-of-tree install for NemoChonk Nano.
# Run as the service user: sudo -u nemo /etc/nemo/setup.sh
set -euo pipefail

BASE=/var/lib/nemo
CACHE="$BASE/cache"
CONFIG_DIR="$BASE/config"
MODEL_DIR="$BASE/models"

NINFER_VERSION="2026-12-18.12"
NINFER_ARCHIVE="ninfer-linux-x64-cuda13.4-sm75-80-86-89-120a-0ef63597af28.tar.zst.001"
NINFER_SHA="42c790fb6a56ee2ff9b97ee18fc5adddbfd7230322ce15a6849e4a7c80a97de0"
NINFER_RELEASE_URL="https://github.com/iamwavecut/ninfer-all/releases/download/${NINFER_VERSION}"

MODEL_REPO="WaveCut/NemoChonk-Nano-95B-A7B-Preview-MXFP4-NInfer-all"
MODEL_FILE="NemoChonk-Nano-95B-A7B-Preview-MXFP4-ninferall-v4.ninfer"
MODEL_SHA="338618b4d8ea0ba27971d6a056d34973370f1146a64d50aefc6ea2430c1f4792"
MODEL_URL="https://huggingface.co/${MODEL_REPO}/resolve/main/${MODEL_FILE}?download=true"

# NInfer's launcher finds its backends/ directory relative to /proc/self/exe.
# A copy of the Nix loader must therefore live beside the launchers; using a
# symlink here would resolve back to the Nix store directory.
LOADER_SRC="/nix/store/pqyiidz5mi73wv5f91d48s9plcqyj5bz-glibc-2.44-57/lib/ld-linux-x86-64.so.2"

if systemctl is-active --quiet nemo.service 2>/dev/null; then
  echo "stop nemo.service before replacing the engine or model" >&2
  exit 1
fi

mkdir -p "$CACHE" "$CONFIG_DIR" "$MODEL_DIR"

# find(1) cannot restore an inaccessible caller cwd when run as nemo via sudo
# from /home/antoine. Put the script in its own workspace before using it.
cd "$BASE"

# Download and verify the pinned NInfer release archive.
archive="$CACHE/$NINFER_ARCHIVE"
if [ ! -f "$archive" ] || ! printf '%s  %s\n' "$NINFER_SHA" "$archive" | sha256sum -c --quiet -; then
  echo "downloading NInfer $NINFER_VERSION"
  tmp=$(mktemp "$CACHE/ninfer.archive.XXXXXX")
  curl -fL --retry 3 --connect-timeout 30 -o "$tmp" "$NINFER_RELEASE_URL/$NINFER_ARCHIVE"
  printf '%s  %s\n' "$NINFER_SHA" "$tmp" | sha256sum -c --quiet -
  mv -f "$tmp" "$archive"
fi

# Extract to a stable directory and verify the archive's own checksum file.
install_dir="$BASE/ninfer-$NINFER_VERSION"
work=$(mktemp -d "$CACHE/ninfer.extract.XXXXXX")
trap 'rm -rf "$work"' EXIT
cat "$archive" | tar --zstd -xf - -C "$work"
extracted=$(find "$work" -maxdepth 1 -mindepth 1 -type d -name 'ninfer-linux-x64-*' -print -quit)
if [ -z "$extracted" ]; then
  echo "no ninfer-linux-x64-* directory in the release archive" >&2
  exit 1
fi
( cd "$extracted" && sha256sum -c SHA256SUMS.txt )
rm -rf "$install_dir"
mv "$extracted" "$install_dir"
ln -sfn "$install_dir" "$BASE/ninfer"
[ -f "$LOADER_SRC" ] || { echo "Nix glibc loader missing: $LOADER_SRC" >&2; exit 1; }
install -m 0755 "$LOADER_SRC" "$install_dir/ld-linux-x86-64.so.2"

# The release config is copied into /var/lib/nemo, not /etc, so Nix owns only
# the run/setup scripts and does not fight a hand-edited model config.
cfg=$(find "$install_dir" -type f -path '*/configs/nemochonk-nano-host.ini' -print -quit)
if [ -z "$cfg" ]; then
  echo "nemochonk-nano-host.ini not found in the NInfer release" >&2
  exit 1
fi
install -m 0644 "$cfg" "$CONFIG_DIR/nemochonk-nano-host.ini"

# Download and verify the WaveCut MXFP4 artifact. The LFS oid is SHA-256.
model="$MODEL_DIR/$MODEL_FILE"
if [ ! -f "$model" ] || ! printf '%s  %s\n' "$MODEL_SHA" "$model" | sha256sum -c --quiet -; then
  echo "downloading $MODEL_FILE"
  tmp=$(mktemp "$MODEL_DIR/nemo.model.XXXXXX")
  curl -fL --retry 3 --connect-timeout 30 -o "$tmp" "$MODEL_URL"
  printf '%s  %s\n' "$MODEL_SHA" "$tmp" | sha256sum -c --quiet -
  mv -f "$tmp" "$model"
fi

echo "Nemo install ready. Start with: sudo systemctl start nemo"
