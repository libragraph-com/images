#!/usr/bin/env bash
# run-native.sh <image-reference> <os/arch> <builder-endpoint> <command words...>
# Provenance: cloud's gateway2/run-native.sh, taken whole from cloud PR 521 (pm#299); below this line the two are the same file.
#
# Run a command of the image's <os/arch> variant on a host of that architecture, never under emulation, and print its stdout.
#   - the box's own engine is of that architecture: it runs the variant (`docker run`);
#   - otherwise the BuildKit builder at <builder-endpoint> runs it, as one uncached build step over the variant exactly as the engine
#     holds it, named by its manifest digest. The endpoint is the box's Gradle property `libragraph.container.builder.<os>-<arch>`, the
#     one build-tools builds that platform's half of the image with; none, or a builder that only emulates the platform, is refused.
# The command is named whole: the image's entrypoint is not added. stderr names the host that ran it. Nothing is pushed, and nothing is
# left on either host but the builder's layer cache.
set -euo pipefail

[ "$#" -ge 4 ] || { echo "usage: run-native.sh <image-reference> <os/arch> <builder-endpoint> <command words...>" >&2; exit 64; }
image="$1"; platform="$2"; endpoint="$3"; shift 3
property="libragraph.container.builder.${platform/\//-}"
refuse() { echo "run-native: $*" >&2; exit 1; }

own="$(docker info --format '{{.OSType}}/{{.Architecture}}')"
own="${own/x86_64/amd64}"; own="${own/aarch64/arm64}"
if [ "$own" = "$platform" ]; then
    echo "run-native: $platform runs on this box's own engine" >&2
    command="$1"; shift
    exec docker run --rm --platform "$platform" --entrypoint "$command" "$image" "$@"
fi
[ -n "$endpoint" ] || refuse "this box's engine is $own, so it runs no $platform image, and the Gradle property $property names no builder of that architecture"

# The words go into a JSON-form RUN, so only those that need no escaping are taken.
words=""
for word in "$@"; do
    case "$word" in *[!A-Za-z0-9_./=:-]*) refuse "the command word '$word' holds a character this script does not pass on" ;; esac
    words="$words, \"$word\""
done

scratch="$(mktemp -d "${TMPDIR:-/tmp}/run-native.XXXXXX")"
trap 'rm -rf "${scratch:?}"' EXIT
mkdir "$scratch/image" "$scratch/context" "$scratch/out"
export BUILDX_CONFIG="$scratch/buildx"    # the builder's record lives for this call alone

docker buildx create --name native --driver remote "$endpoint" >/dev/null
# BuildKit lists the platform its daemon runs on first, and every one it only emulates after it.
natively="$(docker buildx inspect native | sed -n 's/^Platforms:[[:space:]]*\([^,]*\).*/\1/p')"
[ "$natively" = "$platform" ] || refuse "the builder $endpoint ($property) is natively '${natively:-unreachable}', not $platform"

docker save --platform "$platform" "$image" | tar -x -C "$scratch/image"
digest="$(grep -o '"digest":"sha256:[0-9a-f]*"' "$scratch/image/index.json" | cut -d'"' -f4)"
case "$digest" in ""|*[!a-z0-9:]*) refuse "the engine's copy of $image holds not one $platform variant: '$digest'" ;; esac

cat > "$scratch/context/Dockerfile" <<EOF
FROM variant AS run
RUN --network=none ["/bin/sh", "-c", "\"\$@\" > /run-native.out && uname -nrm > /run-native.host", "run-native"$words]
FROM scratch
COPY --from=run /run-native.out /run-native.host /
EOF
docker buildx build --builder native --platform "$platform" --no-cache --provenance=false --progress=plain \
    --build-context "variant=oci-layout://$scratch/image@$digest" --output "type=local,dest=$scratch/out" "$scratch/context" \
    > "$scratch/log" 2>&1 || { cat "$scratch/log" >&2; refuse "$platform: '$*' failed on $endpoint"; }
echo "run-native: $platform ($digest) ran on $endpoint: $(cat "$scratch/out/run-native.host")" >&2
cat "$scratch/out/run-native.out"
