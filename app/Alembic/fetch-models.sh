#!/bin/bash
# Fetch the Core ML speaker-embedding models used by voice diarization into
# Models/ (gitignored), from a pinned Hugging Face revision.
#
# Downloads exactly the files of FBank.mlmodelc and Embedding.mlmodelc listed in
# models.sha256 (next to this script) and checks every one against its SHA-256
# there. A model is installed only once all of its files match, so a failed or
# tampered download never leaves a partial model in Models/. A model already in
# Models/ that does not match exactly (wrong file set or checksum) is removed and
# fetched again.
#
# Idempotent: when every file is present and matches, it does nothing and needs
# no network. Uses only curl and shasum; sends a plain GET per file (no tokens,
# no cookies, ~/.curlrc ignored). The app itself never downloads anything.
#
# Models: pyannote Community-1 FBank + WeSpeaker ResNet34 embedding, Core ML
# conversions by Fluid Inference, CC-BY-4.0. See THIRD-PARTY-NOTICES.md.
#
# Usage: bash fetch-models.sh

set -euo pipefail

REPO="FluidInference/speaker-diarization-coreml"
REVISION="7eab74f3463c736418d0eb10296261ae581146c9"
BASE_URL="https://huggingface.co/${REPO}/resolve/${REVISION}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MANIFEST="${SCRIPT_DIR}/models.sha256"
DEST="${SCRIPT_DIR}/Models"

[[ -f "$MANIFEST" ]] || { echo "error: manifest not found: $MANIFEST" >&2; exit 1; }
# Manifest paths become URLs and file paths: allow only <Name>.mlmodelc/<relative path>.
if grep -vqE '^[0-9a-f]{64}  [A-Za-z0-9_]+\.mlmodelc/[A-Za-z0-9_./-]+$' "$MANIFEST" || grep -q '\.\.' "$MANIFEST"; then
    echo "error: malformed line in $MANIFEST" >&2
    exit 1
fi
MODELS=()
while IFS= read -r model; do MODELS+=("$model"); done < <(awk '{ split($2, p, "/"); print p[1] }' "$MANIFEST" | sort -u)

manifest_lines() { grep -F "  $1/" "$MANIFEST"; }

# True when <root>/<model> holds exactly the manifest's files and every checksum matches.
model_ok() {
    local root="$1" model="$2"
    [[ -d "$root/$model" ]] || return 1
    [[ "$(manifest_lines "$model" | awk '{ print $2 }' | sort)" == "$(cd "$root" && find "$model" -type f | sort)" ]] || return 1
    (cd "$root" && manifest_lines "$model" | shasum -a 256 --check --status)
}

missing=()
for model in "${MODELS[@]}"; do
    if ! model_ok "$DEST" "$model"; then
        if [[ -e "$DEST/$model" ]]; then
            echo "==> $model in Models/ does not match models.sha256; removing it and fetching again."
            rm -rf "${DEST:?}/$model"
        fi
        missing+=("$model")
    fi
done

if [[ ${#missing[@]} -eq 0 ]]; then
    echo "==> Diarization models present and verified (${MODELS[*]})."
    exit 0
fi

mkdir -p "$DEST"
STAGING="$(mktemp -d "$DEST/.download.XXXXXX")"
trap 'rm -rf "$STAGING"' EXIT

for model in "${missing[@]}"; do
    echo "==> Downloading $model from $REPO @ ${REVISION:0:8}…"
    while read -r _ path; do
        mkdir -p "$STAGING/$(dirname "$path")"
        if ! curl -q --fail --location --silent --show-error \
                --proto '=https' --proto-redir '=https' \
                --connect-timeout 20 --max-time 600 --retry 2 \
                --output "$STAGING/$path" "$BASE_URL/$path"; then
            echo "error: download failed: $BASE_URL/$path" >&2
            echo "       Check the network connection and run fetch-models.sh again." >&2
            exit 1
        fi
    done < <(manifest_lines "$model")
    if ! model_ok "$STAGING" "$model"; then
        echo "error: $model downloaded from $REPO @ $REVISION does not match models.sha256:" >&2
        (cd "$STAGING" && manifest_lines "$model" | shasum -a 256 --check 2>&1 | grep -v ': OK$' >&2) || true
        echo "       $model was not installed." >&2
        exit 1
    fi
    mv "$STAGING/$model" "$DEST/$model"
    echo "    Installed and verified $model."
done
echo "==> Diarization models ready in $DEST"
