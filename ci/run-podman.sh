#!/bin/sh
# Run ci/fresh-build.sh (the README's build steps on a bare system) in a
# throwaway podman container, once per base distro image.
#
# Usage: ci/run-podman.sh [-v] [--git] [image ...]
#
#   image   any podman image name, e.g. ubuntu:24.04, debian:12, fedora:41.
#           Default: $DISTROS, or ubuntu:22.04 ubuntu:24.04 ubuntu:26.04 debian:12.
#   -v      verbose: also show each step's full output (package installs,
#           cocktail/Jacob builds, tests) as it runs; without it, only the
#           step headings, plus the last lines of a step that fails.
#   --git   test what's on GitHub (JACOB_REF, default master) instead of
#           this working tree (including uncommitted changes).
#
# Passed through to the container if set: JACOB_REF, MOCKA_REF,
# COCKTAIL_REF, ALLOW_WARNINGS (see ci/fresh-build.sh).
#
# Output, per image, in ci-out/<image>/: console.log plus each step's log;
# ci-out/junit.xml (one test case per image, for a CI server). Exit status is
# non-zero if any image failed.
set -eu

HERE=$(cd "$(dirname "$0")" && pwd)
REPO=$(dirname "$HERE")
OUT=${OUT:-$REPO/ci-out}

SOURCE=local
VERBOSE=0
while [ $# -gt 0 ]; do
    case "$1" in
        -v|--verbose) VERBOSE=1 ;;
        --git) SOURCE=git ;;
        -h|--help) sed -n '2,/^set -eu/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
        -*) echo "run-podman.sh: unknown option '$1' (try -h)" >&2; exit 2 ;;
        *) break ;;
    esac
    shift
done
if [ $# -eq 0 ]; then
    # shellcheck disable=SC2086
    set -- ${DISTROS:-ubuntu:22.04 ubuntu:24.04 ubuntu:26.04 debian:12}
fi

rm -rf "$OUT"
mkdir -p "$OUT"

TAR_ARGS=""
if [ $SOURCE = local ]; then
    # Everything git would commit (tracked + untracked-but-not-ignored),
    # but none of the local build products or configure-generated files.
    TAR="$OUT/jacob-src.tar"
    (cd "$REPO" && git ls-files -z -co --exclude-standard \
        | tar --null --ignore-failed-read -T - -cf "$TAR" 2>/dev/null)
    git -C "$REPO" describe --always --dirty > "$OUT/.ci-source"
    tar -rf "$TAR" -C "$OUT" .ci-source
    TAR_ARGS="-v $TAR:/jacob-src.tar:ro,z -e JACOB_TAR=/jacob-src.tar"
fi

ENV_ARGS="-e VERBOSE=$VERBOSE"
for v in JACOB_REF MOCKA_REF COCKTAIL_REF ALLOW_WARNINGS; do
    eval "val=\${$v:-}"
    [ -n "$val" ] && ENV_ARGS="$ENV_ARGS -e $v=$val"
done

xml_escape() { sed -e 's/&/\&amp;/g' -e 's/</\&lt;/g' -e 's/>/\&gt;/g'; }

CASES=""
failures=0
for image in "$@"; do
    name=$(echo "$image" | tr '/:' '__')
    dir="$OUT/$name"
    mkdir -p "$dir"
    echo "=================== $image ==================="
    start=$(date +%s)
    # shellcheck disable=SC2086
    podman run --rm --pull=newer \
        -v "$HERE/fresh-build.sh:/ci/fresh-build.sh:ro,z" \
        -v "$dir:/out:z" \
        $TAR_ARGS $ENV_ARGS \
        "$image" sh /ci/fresh-build.sh 2>&1 | tee "$dir/console.log" || true
    if tail -1 "$dir/console.log" | grep -q "ALL STEPS PASSED"; then
        result=""
    else
        failures=$((failures + 1))
        msg=$(grep "FAILED at step" "$dir/console.log" | tail -1 | xml_escape)
        [ -n "$msg" ] || msg="container did not complete"
        body=$(tail -60 "$dir/console.log" | xml_escape)
        result="<failure message=\"$msg\">$body</failure>"
    fi
    secs=$(( $(date +%s) - start ))
    CASES="$CASES<testcase classname=\"fresh-build\" name=\"$image\" time=\"$secs\">$result</testcase>
"
done

cat > "$OUT/junit.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="fresh-build" tests="$#" failures="$failures">
$CASES</testsuite>
EOF

echo
echo "==> $(( $# - failures ))/$# distro(s) passed; logs in $OUT"
[ $failures -eq 0 ]
