#!/bin/sh
# Fresh-machine build of Jacob, following README.md step by step, inside a
# throwaway container started by ci/run-podman.sh (run as root there).
#
# It checks that the README's instructions work on a bare distro:
# Prerequisites -> Mocka + cocktail -> ./configure, make, make clean && make
# -> ./test.sh -> compiling and running an Oberon-2 program. Any failing
# step, or any compiler/assembler/linker warning in the build, fails the run.
#
# Environment (all optional):
#   JACOB_TAR    tarball of the Jacob tree to test (run-podman.sh mounts it);
#                if unset, clone JACOB_GIT at JACOB_REF instead
#   JACOB_GIT    default https://github.com/m2spring/jacob.git
#   JACOB_REF    default master
#   MOCKA_REF    Mocka collection commit, default: last known-good; "latest" = HEAD
#   COCKTAIL_REF cocktail commit, default: last known-good; "latest" = HEAD
#   ALLOW_WARNINGS=1  don't fail on build warnings
#   VERBOSE=1    also show each step's full output (always saved to its log)
set -eu

MOCKA_GIT=https://github.com/GunterMueller/Mocka_Modula-2_Compilers_and_Murus
COCKTAIL_GIT=https://github.com/cocolab8/cocktail.git
MOCKA_REF=${MOCKA_REF:-a4fe7b5d8a5a20422f5724f1a510d1cc2e484703}
COCKTAIL_REF=${COCKTAIL_REF:-c8c9b8f891c677a80eb05769d0837fb3d9f8cc18}
JACOB_GIT=${JACOB_GIT:-https://github.com/m2spring/jacob.git}
JACOB_REF=${JACOB_REF:-master}
JACOB_TAR=${JACOB_TAR:-}
ALLOW_WARNINGS=${ALLOW_WARNINGS:-0}
VERBOSE=${VERBOSE:-0}

WORK=/work
LOGS=${LOGS:-/out}
mkdir -p "$WORK" "$LOGS"

STEP=start
step() { STEP=$1; echo; echo "==> [$(date +%T)] $1"; }

# Facts for run-podman.sh's summary table, written to $LOGS/summary.txt
# (one "key<TAB>value" per line) however the run ends.
OS="" GCC="" JACOB="" FRONTEND="" BACKEND=""
write_summary() {
    {
        printf 'result\t%s\n'   "$1"
        printf 'step\t%s\n'     "$STEP"
        printf 'os\t%s\n'       "$OS"
        printf 'gcc\t%s\n'      "$GCC"
        printf 'jacob\t%s\n'    "$JACOB"
        printf 'frontend\t%s\n' "$FRONTEND"
        printf 'backend\t%s\n'  "$BACKEND"
    } > "$LOGS/summary.txt"
}
trap 'rc=$?
      if [ $rc -ne 0 ]; then
          echo "==> FAILED at step: $STEP (exit $rc)"; write_summary FAIL
      else
          write_summary PASS
      fi
      exit $rc' EXIT

# Run a command, keeping its full output in $LOGS/<name>.log; with VERBOSE=1
# also show it as it runs, otherwise only its last lines if it fails.
logged() {
    name=$1; shift
    if [ "$VERBOSE" = 1 ]; then
        echo "    \$ $*"
        # plain sh has no pipefail: carry the command's status past tee
        { rc=0; "$@" 2>&1 || rc=$?; echo $rc > "$LOGS/.rc"; } | tee "$LOGS/$name.log"
        rc=$(cat "$LOGS/.rc"); rm -f "$LOGS/.rc"
    else
        rc=0; "$@" > "$LOGS/$name.log" 2>&1 || rc=$?
        [ $rc -eq 0 ] || tail -40 "$LOGS/$name.log"
    fi
    if [ "$rc" -ne 0 ]; then
        echo "==> '$*' failed (exit $rc); full output in $name.log"
        return 1
    fi
}

clone() { # url dir ref
    if [ "$VERBOSE" = 1 ]; then git clone "$1" "$2"; else git clone -q "$1" "$2"; fi
    if [ "$3" != latest ]; then git -C "$2" checkout -q "$3"; fi
    echo "    $2 @ $(git -C "$2" rev-parse --short HEAD)"
}

# ---------------------------------------------------------------------------
step "Prerequisites: install packages"
. /etc/os-release
echo "    distro: $PRETTY_NAME"
OS=$PRETTY_NAME
case " $ID ${ID_LIKE:-} " in
    *" debian "*|*" ubuntu "*)
        export DEBIAN_FRONTEND=noninteractive
        logged apt-update apt-get update
        # ca-certificates: on every real machine, not in minimal images.
        logged apt-install-certs apt-get install -y ca-certificates
        # Exactly the README's apt line -- keep the two in sync.
        logged apt-install apt-get install -y build-essential gcc-multilib git python3
        ;;
    *" fedora "*|*" rhel "*)
        logged dnf-install dnf install -y git make gcc gcc-c++ glibc-devel.i686 libgcc.i686 libatomic.i686 python3 diffutils
        ;;
    *" arch "*)
        # 32-bit libraries live in the [multilib] repository, off by default.
        sed -i '/^#\[multilib\]/,/^#Include/ s/^#//' /etc/pacman.conf
        logged pacman-install pacman -Syu --noconfirm --needed \
            git make gcc python diffutils lib32-glibc lib32-gcc-libs
        ;;
    *)
        echo "    no package recipe for '$ID' -- add one to ci/fresh-build.sh"
        exit 1
        ;;
esac

step "Prerequisites: cc -m32 can link"
GCC=$(cc -dumpfullversion 2>/dev/null || cc -dumpversion)
logged cc-m32 sh -c "echo 'int main(void){return 0;}' | cc -m32 -x c - -o /dev/null"

# ---------------------------------------------------------------------------
step "Mocka: clone"
cd "$WORK"
clone "$MOCKA_GIT" Mocka_Modula-2_Compilers_and_Murus "$MOCKA_REF"

step "cocktail: clone, ./config, make, make install"
clone "$COCKTAIL_GIT" cocktail "$COCKTAIL_REF"
cd cocktail
logged cocktail-config ./config CC="cc -m32 -std=gnu89"
logged cocktail-make make CC="cc -m32 -std=gnu89"
logged cocktail-install make install DIR="$(pwd)"
./bin/puma -h 2>&1 | grep -q "usage: puma"
cd ..

# ---------------------------------------------------------------------------
step "Jacob: get source"
if [ -n "$JACOB_TAR" ]; then
    # Not GNU tar: restoring the mode of the tree's symlinks makes newer
    # tar/glibc call fchmodat2, which older podman (e.g. 3.4) blocks with
    # EPERM. Python's tarfile doesn't touch symlink modes.
    python3 - "$JACOB_TAR" jacob <<'PY'
import sys, tarfile
with tarfile.open(sys.argv[1]) as t:
    if hasattr(tarfile, "fully_trusted_filter"):  # Python >= 3.12 (and backports)
        t.extraction_filter = tarfile.fully_trusted_filter
    t.extractall(sys.argv[2])
PY
    JACOB="local $(cat jacob/.ci-source 2>/dev/null || echo tree)"
    echo "    from local tree: ${JACOB#local }"
else
    clone "$JACOB_GIT" jacob "$JACOB_REF"
    JACOB="git $(git -C jacob rev-parse --short HEAD)"
fi
cd jacob

step "Jacob: ./configure"
logged configure ./configure

step "Jacob: make"
logged make make

step "Jacob: make clean && make"
logged make-clean-all sh -c 'make clean && make'
test -x Jacob

step "Jacob: build is warning-free"
if grep -i "warning" "$LOGS/make-clean-all.log"; then
    if [ "$ALLOW_WARNINGS" = 1 ]; then
        echo "    (warnings allowed: ALLOW_WARNINGS=1)"
    else
        echo "==> build warnings found (set ALLOW_WARNINGS=1 to accept)"
        exit 1
    fi
fi

step "Jacob: ./test.sh"
test_ok=1; logged test ./test.sh || test_ok=0
suite_result() { # "Front-End"|"Back-End": passed / FAILED (failing tests)
    r=$(sed -n "s/^==> $1: \([A-Za-z]*\).*/\1/p" "$LOGS/test.log" | tail -1)
    if [ "$r" = FAILED ] && [ "$1" = Back-End ]; then
        bad=$(grep -o "Checking [^ ]*\.ob2\.\.\. *DIFFERENT" "$LOGS/test.log" \
              | sed 's/Checking \(.*\)\.ob2.*/\1/' | tr '\n' ' ' | sed 's/ $//; s/ /, /g')
        [ -n "$bad" ] && r="FAILED ($bad)"
    fi
    echo "${r:-?}"
}
FRONTEND=$(suite_result Front-End)
BACKEND=$(suite_result Back-End)
if [ $test_ok = 0 ]; then
    # keep the suites' own diff files, which test.log only points to
    cp src/OberonTest/CTest/alldiffs "$LOGS/backend-alldiffs.txt" 2>/dev/null || true
    cp src/OberonTest/FTest/out/differences "$LOGS/frontend-differences.txt" 2>/dev/null || true
    exit 1
fi
grep "^==>" "$LOGS/test.log"
if grep -i "warning" "$LOGS/test.log"; then
    [ "$ALLOW_WARNINGS" = 1 ] || { echo "==> warnings during tests"; exit 1; }
fi

step "Jacob: compile and run an Oberon-2 program"
mkdir -p /tmp/hello && cd /tmp/hello
cat > Hello.ob2 <<'EOF'
MODULE Hello;
IMPORT Out;
BEGIN
  Out.String("Hello from Jacob"); Out.Ln
END Hello.
EOF
logged hello-compile "$WORK/jacob/bin/oc" Hello.ob2
[ "$(./Hello)" = "Hello from Jacob" ]

STEP=done
echo
echo "==> [$(date +%T)] ALL STEPS PASSED ($PRETTY_NAME)"
