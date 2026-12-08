#!/usr/bin/env bash
# Fetches the LocalVQE v1.3 (4.8M parameters, 16 ms hop) Core ML model that the
# noise-reduction processing stage bundles, and verifies it.
#
# The model is committed under Sources/Models, so this only needs rerunning to
# re-verify it or to move to a new upstream revision. Bundled rather than downloaded
# at first use: the stage matters most where there is no signal.
#
# Source: https://huggingface.co/FluidInference/localvqe-coreml (Apache-2.0),
# a Core ML export of https://github.com/localai-org/LocalVQE.
set -euo pipefail

REVISION="4205430781c240397073d6f7bf676fb4c732fc12"
NAME="localvqe-v1.3-4.8M-16ms.mlmodelc"
BASE="https://huggingface.co/FluidInference/localvqe-coreml/resolve/${REVISION}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${ROOT}/Sources/Models/LocalVQE"

# path sha256 (empty: no published hash; the file is small text and is checked below)
FILES=(
  "${NAME}/coremldata.bin 795709e1ad528f94a7d76226e0e408d1897ee0a6603d32fdfad9ffb5b668fd22"
  "${NAME}/analytics/coremldata.bin b38b26719f7fdb1d37d0ea66e2a72c0cb2f111105b606636d733b958ea3d7892"
  "${NAME}/weights/weight.bin fc5f290cbfb497718d9d9568ee965c352bfe4663bab49b30a10e91f8fcfff826"
  "${NAME}/model.mil -"
  "LICENSE -"
)

mkdir -p "${DEST}"
for entry in "${FILES[@]}"; do
  path="${entry% *}"
  expected="${entry##* }"
  mkdir -p "${DEST}/$(dirname "${path}")"
  curl -fsSL "${BASE}/${path}" -o "${DEST}/${path}"
  if [[ "${expected}" != "-" ]]; then
    actual="$(shasum -a 256 "${DEST}/${path}" | cut -d' ' -f1)"
    if [[ "${actual}" != "${expected}" ]]; then
      echo "checksum mismatch for ${path}: ${actual}" >&2
      exit 1
    fi
  fi
done
grep -q "^program(" "${DEST}/${NAME}/model.mil" || { echo "model.mil is not a MIL program" >&2; exit 1; }
echo "LocalVQE model in ${DEST}"
