#!/bin/sh
# Run ci/fresh-build.sh (the README's build steps on a bare system) in a
# throwaway podman container, once per base distro image.
#
# Usage: ci/run-podman.sh [-v] [--git] [image ...]
#
#   image   any podman image name, e.g. ubuntu:24.04, debian:12, fedora:41.
#           Short Docker Hub names are fine (archlinux, not docker.io/...).
#           Default: $DISTROS, or ubuntu:22.04 ubuntu:24.04 ubuntu:26.04
#           debian:12 debian:13 fedora:45 archlinux.
#   -v      verbose: also show each step's full output (package installs,
#           cocktail/Jacob builds, tests) as it runs; without it, only the
#           step headings, plus the last lines of a step that fails.
#   --git   test what's on GitHub (JACOB_REF, default master) instead of
#           this working tree (including uncommitted changes).
#
# Passed through to the container if set: JACOB_REF, MOCKA_REF,
# COCKTAIL_REF, ALLOW_WARNINGS (see ci/fresh-build.sh).
#
# Ends with a summary table: per image the result (PASS/FAIL/ERROR), time,
# OS, GCC version, and test results or the step that failed; also saved as
# ci-out/summary.txt.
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
    set -- ${DISTROS:-ubuntu:22.04 ubuntu:24.04 ubuntu:26.04 debian:12 debian:13 fedora:45 archlinux}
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

# Full image reference for a short Docker Hub name, which podman only
# resolves by itself for the names in its alias list (ubuntu, fedora, ...):
# archlinux -> docker.io/library/archlinux, user/img -> docker.io/user/img.
qualify() {
    case "$1" in
        */*) first=${1%%/*}
             case "$first" in
                 *.*|*:*|localhost) echo "$1" ;;
                 *) echo "docker.io/$1" ;;
             esac ;;
        *) echo "docker.io/library/$1" ;;
    esac
}

# One value from a container's summary.txt ("key<TAB>value" lines).
summary_get() { if [ -f "$2" ]; then sed -n "s/^$1	//p" "$2" | head -1; fi; }

ROWS="$OUT/summary.tsv"   # image, result, time, OS, GCC, notes
: > "$ROWS"
JACOB_SRC=""

add_row() { # image dir seconds
    f="$2/summary.txt"
    result=$(summary_get result "$f"); step=$(summary_get step "$f")
    fe=$(summary_get frontend "$f"); be=$(summary_get backend "$f")
    if [ -z "$result" ]; then
        result=ERROR; notes="container did not run; see console.log"
    elif [ "$result" = PASS ]; then
        notes="front-end $fe, back-end $be"
    elif [ "$step" = "Jacob: ./test.sh" ]; then
        notes="front-end $fe, back-end $be"
    else
        notes="failed at: $step"
    fi
    [ -n "$JACOB_SRC" ] || JACOB_SRC=$(summary_get jacob "$f")
    printf '%s\t%s\t%d:%02d\t%s\t%s\t%s\n' "$1" "$result" $(($3 / 60)) $(($3 % 60)) \
        "$(summary_get os "$f")" "$(summary_get gcc "$f")" "$notes" >> "$ROWS"
}

print_summary() { # color: 1 or 0
    awk -F '\t' -v color="$1" '
        BEGIN { h[1]="IMAGE"; h[2]="RESULT"; h[3]="TIME"; h[4]="OS"; h[5]="GCC"; h[6]="NOTES"
                for (i = 1; i <= 6; i++) w[i] = length(h[i]) }
        { n++; for (i = 1; i <= 6; i++) { c[n, i] = $i; if (length($i) > w[i]) w[i] = length($i) } }
        function row(r, i, line, v, pad) {
            line = ""
            for (i = 1; i <= 6; i++) {
                v = (r ? c[r, i] : h[i]); pad = (i < 6 ? sprintf("%-" w[i] "s", v) : v)
                if (r && i == 2 && color)
                    pad = (v == "PASS" ? "\033[32m" : "\033[1;31m") pad "\033[0m"
                line = line pad (i < 6 ? "  " : "")
            }
            print line
        }
        END {
            row(0); sep = ""
            for (i = 1; i <= 6; i++) { s = sprintf("%" w[i] "s", ""); gsub(/ /, "-", s); sep = sep s (i < 6 ? "  " : "") }
            print sep
            for (r = 1; r <= n; r++) row(r)
        }' "$ROWS"
}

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
        "$(qualify "$image")" sh /ci/fresh-build.sh 2>&1 | tee "$dir/console.log" || true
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
    add_row "$image" "$dir" "$secs"
    CASES="$CASES<testcase classname=\"fresh-build\" name=\"$image\" time=\"$secs\">$result</testcase>
"
done

cat > "$OUT/junit.xml" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<testsuite name="fresh-build" tests="$#" failures="$failures">
$CASES</testsuite>
EOF

summary() { # color(1|0) image...
    echo
    echo "==================== Summary ===================="
    if [ -n "$JACOB_SRC" ]; then echo "Jacob source: $JACOB_SRC"; fi
    echo
    print_summary "$1"
    echo
    shift
    echo "$(( $# - failures ))/$# distro(s) passed; logs in $OUT"
}
summary 0 "$@" > "$OUT/summary.txt"
if [ -t 1 ]; then summary 1 "$@"; else cat "$OUT/summary.txt"; fi
[ $failures -eq 0 ]
