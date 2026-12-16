#!/usr/bin/env bash
# Fails when a layer of the image overwrites a binary that an earlier layer of the same image added.
#
# Why: an overwritten file is hidden in the final file system, but it stays in the earlier layer.
# `jf docker scan` and Trivy scan the final file system, so they miss it. The Xray watch on the
# jfrog-cli release bundles scans every layer and finds it: the runc of containerd.io, replaced by a
# COPY in a later layer, blocked the distribution of the jfrog-cli-full-v2-jf 2.138.0 image.
# Replace a binary in the same RUN that installs it instead.
#
# The layers of the base image (FROM) are skipped: the `apt-get upgrade` layer updates their files.
#
# Usage: check_overwritten_binaries.sh <image> <base image>
set -euo pipefail

IMAGE="${1:?image required}"
BASE="${2:?base image required}"

docker image inspect "$BASE" >/dev/null 2>&1 || docker pull -q "$BASE" >/dev/null
BASE_LAYERS=$(docker image inspect "$BASE" --format '{{len .RootFS.Layers}}')

WORK=$(mktemp -d)
trap 'rm -rf "$WORK"' EXIT
docker save "$IMAGE" -o "$WORK/image.tar"
tar -xf "$WORK/image.tar" -C "$WORK" manifest.json
mapfile -t LAYERS < <(jq -r '.[0].Layers[]' "$WORK/manifest.json")
echo "Image ${IMAGE}: ${#LAYERS[@]} layers, the first ${BASE_LAYERS} are from ${BASE}"

# One line per regular file under a bin or sbin folder: <layer index> TAB <path>.
: > "$WORK/files.tsv"
for i in "${!LAYERS[@]}"; do
  (( i < BASE_LAYERS )) && continue
  # Extract the layer to a file: GNU tar detects a gzip or zstd layer from a file, not from a pipe.
  tar -xf "$WORK/image.tar" -C "$WORK" "${LAYERS[$i]}"
  tar -tvf "$WORK/${LAYERS[$i]}" \
    | awk -v n="$i" '$1 ~ /^-/ && $NF ~ /(^|\/)s?bin\// {print n "\t" $NF}' >> "$WORK/files.tsv"
  rm -f "$WORK/${LAYERS[$i]}"
done

FOUND=$(awk -F'\t' '{c[$2]++; l[$2] = l[$2] " " $1} END {for (p in c) if (c[p] > 1) print p " (layers" l[p] ")"}' "$WORK/files.tsv" | sort)
if [[ -n "$FOUND" ]]; then
  while IFS= read -r line; do
    echo "::error title=Binary overwritten in a later layer::${line}. The earlier copy stays in the image and the Xray watch on the release bundles scans it. Replace the file in the same RUN that installs it."
  done <<< "$FOUND"
  exit 1
fi
echo "No binary is overwritten by a later layer."
