#!/usr/bin/env bash
# Fetches the LocalVQE Core ML models that the noise-reduction processing stage
# bundles, and verifies them.
#
# The models are committed under Sources/Models, so this only needs rerunning to
# re-verify it or to move to a new upstream revision. Bundled rather than downloaded
# at first use: the stage matters most where there is no signal.
#
# Source: https://huggingface.co/FluidInference/localvqe-coreml (Apache-2.0),
# a Core ML export of https://github.com/localai-org/LocalVQE.
set -euo pipefail

REVISION="4205430781c240397073d6f7bf676fb4c732fc12"
BASE="https://huggingface.co/FluidInference/localvqe-coreml/resolve/${REVISION}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
DEST="${ROOT}/Sources/Models/LocalVQE"

# Both checkpoints (v1.3 4.8M, v1.2 1.3M) in both chunk sizes (16 ms, 256 ms per call).
# The chunk sizes of one checkpoint share identical weights; git stores them once.
# path sha256 ("-": no published hash; model.mil is checked to be a MIL program below)
FILES=(
  "localvqe-v1.3-4.8M-16ms.mlmodelc/coremldata.bin 795709e1ad528f94a7d76226e0e408d1897ee0a6603d32fdfad9ffb5b668fd22"
  "localvqe-v1.3-4.8M-16ms.mlmodelc/analytics/coremldata.bin b38b26719f7fdb1d37d0ea66e2a72c0cb2f111105b606636d733b958ea3d7892"
  "localvqe-v1.3-4.8M-16ms.mlmodelc/weights/weight.bin fc5f290cbfb497718d9d9568ee965c352bfe4663bab49b30a10e91f8fcfff826"
  "localvqe-v1.3-4.8M-16ms.mlmodelc/model.mil -"
  "localvqe-v1.3-4.8M-256ms.mlmodelc/coremldata.bin 9ac719cbfbc018ce1f1168062ee1629b77bd86f4881567bca8668591817f402f"
  "localvqe-v1.3-4.8M-256ms.mlmodelc/analytics/coremldata.bin a0e97d957f54c9a144993bfbb9d3d8320def9de35a77844e20fbf0703fa461c6"
  "localvqe-v1.3-4.8M-256ms.mlmodelc/weights/weight.bin fc5f290cbfb497718d9d9568ee965c352bfe4663bab49b30a10e91f8fcfff826"
  "localvqe-v1.3-4.8M-256ms.mlmodelc/model.mil -"
  "localvqe-v1.2-1.3M-16ms.mlmodelc/coremldata.bin 8da3ff4db9396b06b3deff2ae1158502e4f88862660148842b03a2430a62bdef"
  "localvqe-v1.2-1.3M-16ms.mlmodelc/analytics/coremldata.bin 0e225fbf955fd44bf92d0e43f17c5e80ec21df2da2e83b0725e982479d2e015a"
  "localvqe-v1.2-1.3M-16ms.mlmodelc/weights/weight.bin 1da2eb2865195ca42bed2733d23b3442ec8797a02208f98369ba43eed38ee829"
  "localvqe-v1.2-1.3M-16ms.mlmodelc/model.mil -"
  "localvqe-v1.2-1.3M-256ms.mlmodelc/coremldata.bin db6af400c5bd922a4e23e1e34157aa18ac959ee6b061a374cf628f7a3f1b8acf"
  "localvqe-v1.2-1.3M-256ms.mlmodelc/analytics/coremldata.bin a072da4f7410510920656c84f8339fff4f5fc70216f22aecea1642b4cc858fe6"
  "localvqe-v1.2-1.3M-256ms.mlmodelc/weights/weight.bin 1da2eb2865195ca42bed2733d23b3442ec8797a02208f98369ba43eed38ee829"
  "localvqe-v1.2-1.3M-256ms.mlmodelc/model.mil -"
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
for mil in "${DEST}"/*.mlmodelc/model.mil; do
  grep -q "^program(" "${mil}" || { echo "${mil} is not a MIL program" >&2; exit 1; }
done
echo "LocalVQE models in ${DEST}"
