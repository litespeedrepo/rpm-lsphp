#!/usr/bin/env bash
# Sync the PHP patches of the phpNN branches with Remi's scl-phpNN packages.
# Commits on the local phpNN branches; never pushes. See --help.
set -uo pipefail
if ((BASH_VERSINFO[0] < 4)); then
    echo "ERROR: bash 4 or newer is required (found $BASH_VERSION)" >&2
    exit 1
fi

usage() {
    cat << 'EOF'
Usage: ./sync-upstream.sh [options] <all | phpNN>...

Merges the patch changes Remi made since the last sync (UPSTREAM.txt on each
branch) into specs/lsphpNN.spec.in and build/SOURCES, checks in Docker that all
patches apply, and commits on the local phpNN branch. Nothing is pushed.

Options:
  --dry-run            show what would change, commit nothing
  --build              also build and install the rpms and smoke-test them (slow)
  --no-verify          skip the Docker check
  --continue           verify and commit a PENDING branch after fixing its worktree
  --abort              throw away a PENDING branch's worktree
  --base-date <date>   first sync only: start from Remi's last commit before <date>
  --base-rev <rev>     first sync only: start from this commit (one branch)
  -h, --help           show this help

Statuses: SYNCED, UP-TO-DATE, SKIPPED (Remi ships another PHP version),
PENDING (needs manual work), FAILED, DRY-RUN, ABORTED.
Cache: $SYNC_CACHE, default ~/.cache/lsphp-sync
EOF
}

BASE_DATE= BASE_REV=

# repo_flag <flag>: is it known?  repo_flag <flag> <value>: set it.
repo_flag() {
    case $1 in
        --base-date) BASE_DATE=${2:-} ;;
        --base-rev) BASE_REV=${2:-} ;;
        *) return 1 ;;
    esac
}

check_repo_flags() {
    [ -z "$BASE_REV" ] || { [ "$ALL" = 0 ] && [ ${#BRANCHES[@]} -eq 1 ]; } ||
        usage_error "--base-rev needs exactly one branch"
}

pathspecs() { echo "specs/lsphp$NN.spec.in build/SOURCES"; }

VERIFY_IMAGE=lsphp-sync-verify:el9
BUILD_IMAGE=lsphp-sync-build:el9

dockerfile() {
    case $1 in
        "$VERIFY_IMAGE")
            cat << 'EOF'
FROM almalinux:9
RUN dnf -y install rpm-build wget patch && dnf clean all
EOF
            ;;
        "$BUILD_IMAGE")
            cat << 'EOF'
FROM almalinux:9
RUN dnf -y install epel-release dnf-plugins-core rpm-build wget patch util-linux findutils \
    && dnf config-manager --set-enabled crb
# libc-client-devel (imap, PHP 7.4-8.3) is neither in el9 nor in EPEL; take only that from Remi
RUN dnf -y install https://rpms.remirepo.net/enterprise/remi-release-9.rpm \
    && dnf config-manager --set-disabled "remi*" \
    && dnf config-manager --save --setopt=remi.includepkgs="libc-client*,uw-imap*" --set-enabled remi \
    && dnf clean all
EOF
            ;;
    esac
}

fetch_sources() {
    download "https://www.php.net/distributions/php-$VER.tar.gz" "$CACHE/src/php-$VER.tar.gz"
}

verified_line() {
    echo "- verified: rpmbuild -bp applies cleanly on php-$VER + LSAPI $LSAPI ($VERIFY_IMAGE)"
}

built_line() {
    echo "- built: rpmbuild -bb + phpize + session smoke test on el9/$(docker version --format '{{.Server.Arch}}')"
}

# --- spec handling ---------------------------------------------------------

# spec_scan <spec>: TSV records
#   D num file line ncomment   Patch declaration, ncomment = '#' lines right above it
#   A num line depth args      %patch line in %prep, depth = enclosing %if count
#   E line text                %patch line that could not be parsed
spec_scan() {
    awk '
/^%prep/  { inprep = 1 }
/^%build/ { inprep = 0 }
/^Patch[0-9]+:/ {
    num = $0; sub(/^Patch/, "", num); sub(/:.*/, "", num)
    f = $0; sub(/^Patch[0-9]+:[ \t]*/, "", f); sub(/[ \t].*$/, "", f)
    printf "D\t%s\t%s\t%d\t%d\n", num, f, NR, nc; nc = 0; next
}
/^#/ { nc++; next }
{ nc = 0 }
inprep && /^%if/    { depth++ }
inprep && /^%endif/ { depth-- }
inprep && /^[ \t]*%patch/ {
    l = $0; sub(/^[ \t]*%patch[ \t]*(-P[ \t]*)?/, "", l)
    if (l !~ /^[0-9]+([ \t]|$)/) { printf "E\t%d\t%s\n", NR, $0; next }
    num = l; sub(/[ \t].*/, "", num); args = l; sub(/^[0-9]+[ \t]*/, "", args)
    printf "A\t%s\t%d\t%d\t%s\n", num, NR, depth, args
}
' "$1"
}

scan_ours() { spec_scan "$SPEC" > "$RUN/O.tsv"; }

# decl <tsv> <file> <column>: 2 num, 4 line, 5 ncomment
decl() { awk -F'\t' -v f="$2" -v c="$3" '$1 == "D" && $3 == f { print $c; exit }' "$1"; }
# applied <tsv> <num> <column>: 3 line, 4 depth, 5 args
applied() { awk -F'\t' -v n="$2" -v c="$3" '$1 == "A" && $2 == n { print $c; exit }' "$1"; }

suffix_of() {
    applied "$1" "$(decl "$1" "$2" 2)" 5 | sed -nE 's/^(.*[[:space:]])?-b[[:space:]]*(\.[^[:space:]]+).*$/\2/p'
}

# only_in <a> <b>: lines of a that are not in b, in a's order
only_in() { awk 'NR == FNR { seen[$0]; next } !($0 in seen)' "$2" "$1"; }

write_spec() { cat "$RUN/spec.new" > "$SPEC" && scan_ours; }

# insert_after <line>: insert stdin into our spec
insert_after() {
    cat > "$RUN/insert"
    awk -v ln="$1" -v file="$RUN/insert" '
        { print }
        NR == ln { while ((getline l < file) > 0) print l }' "$SPEC" > "$RUN/spec.new"
    write_spec
}

# delete_lines <line>...
delete_lines() {
    awk -v list="$*" 'BEGIN { n = split(list, a, " "); for (i = 1; i <= n; i++) del[a[i]] } !(NR in del)' \
        "$SPEC" > "$RUN/spec.new"
    write_spec
}

line_of_ours() { sed -n "$1p" "$SPEC"; }

# --- Remi's files ----------------------------------------------------------

remi() { git -C "$REMI" "$@"; }

# place <rev> <file>: write Remi's file to build/SOURCES; returns 1 when only sapi/litespeed was in it
place() {
    remi show "$1:$2" > "$RUN/raw" || { manual "$2: cannot read it from Remi's repo at ${1:0:12}"; return 0; }
    without_litespeed "$RUN/raw" "$RUN/new" "$RUN/stripped/$2.diff" || return 1
    cat "$RUN/new" > "$SOURCES/$2"
    [ "$STRIPPED" = 0 ] || item "strip sapi/litespeed hunks from $2"
}

# changed_locally <file>: does our copy differ from Remi's at the baseline?
changed_locally() {
    [ -f "$SOURCES/$1" ] || return 0
    remi show "$BASE:$1" > "$RUN/raw" || return 0
    without_litespeed "$RUN/raw" "$RUN/old" /dev/null
    ! cmp -s <(LC_ALL=C grep -av '^# NOTE (lsphp)' "$RUN/old") <(LC_ALL=C grep -av '^# NOTE (lsphp)' "$SOURCES/$1")
}

check_conflict() {
    ! changed_locally "$1" || manual "$1: local changes vs upstream change"
}

rename_patch() {
    local old=$1 new=$2 line
    line=$(decl "$RUN/O.tsv" "$old" 4)
    if [ -z "$line" ]; then
        item "skip $old -> $new (predecessor not applied locally)"
        return
    fi
    check_conflict "$old"
    if ! place "$HEAD" "$new"; then
        manual "$old -> $new: only sapi/litespeed hunks are left"
        return
    fi
    awk -v ln="$line" -v a="$old" -v b="$new" '
        NR == ln { i = index($0, a); $0 = substr($0, 1, i - 1) b substr($0, i + length(a)) }
        { print }' "$SPEC" > "$RUN/spec.new"
    write_spec
    rm -f "$SOURCES/$old"
    item "rename $old -> $new"
}

update_patch() {
    if [ -z "$(decl "$RUN/O.tsv" "$1" 4)" ]; then
        item "skip update of $1 (not applied locally)"
        return
    fi
    check_conflict "$1"
    if place "$HEAD" "$1"; then
        item "update $1"
    else
        manual "$1: only sapi/litespeed hunks are left"
    fi
}

remove_patch() {
    local num line nc next l doomed=
    line=$(decl "$RUN/O.tsv" "$1" 4)
    if [ -z "$line" ]; then
        item "skip removal of $1 (not applied locally)"
        return
    fi
    check_conflict "$1"
    num=$(decl "$RUN/O.tsv" "$1" 2)
    nc=$(decl "$RUN/O.tsv" "$1" 5)
    while read -r l; do
        doomed+=" $l"
        if [[ $(line_of_ours $((l - 1))) == %if* && $(line_of_ours $((l + 1))) == %endif* ]]; then
            doomed+=" $((l - 1)) $((l + 1))"
        fi
    done < <(awk -F'\t' -v n="$num" '$1 == "A" && $2 == n { print $3 }' "$RUN/O.tsv")
    doomed+=" $line"
    next=$((line + 1))
    if [[ $(line_of_ours "$next") == "# NOTE"* ]]; then
        doomed+=" $next"
        next=$((next + 1))
    fi
    if [[ ! $(line_of_ours "$next") =~ ^Patch[0-9]+: ]]; then
        for ((l = line - nc; l < line; l++)); do doomed+=" $l"; done
    fi
    # shellcheck disable=SC2086
    delete_lines $doomed
    rm -f "$SOURCES/$1"
    item "drop $1 (removed upstream)"
}

# anchor <file> [applied]: nearest patch before <file> in Remi's order that our spec declares (and applies)
anchor() {
    local f found= num
    while read -r f; do
        [ "$f" != "$1" ] || break
        num=$(decl "$RUN/O.tsv" "$f" 2)
        [ -n "$num" ] || continue
        [ -z "${2:-}" ] || [ -n "$(applied "$RUN/O.tsv" "$num" 3)" ] || continue
        found=$f
    done < "$RUN/H.files"
    echo "$found"
}

add_patch() {
    local f=$1 num rnum hline nc at line depth args
    if [ -n "$(decl "$RUN/O.tsv" "$f" 4)" ]; then
        item "skip $f (already declared)"
        return
    fi
    if ! place "$HEAD" "$f"; then
        item "skip $f (litespeed-only)"
        return
    fi
    rnum=$(decl "$RUN/H.tsv" "$f" 2)
    num=$rnum
    while grep -q "^D$(printf '\t')$num$(printf '\t')" "$RUN/O.tsv"; do num=$((num + 1)); done

    at=$(anchor "$f")
    if [ -z "$at" ]; then
        manual "no anchor for $f; declare and apply it by hand"
        return
    fi
    line=$(decl "$RUN/O.tsv" "$at" 4)
    while [[ $(line_of_ours $((line + 1))) == "# NOTE"* ]]; do line=$((line + 1)); done
    hline=$(decl "$RUN/H.tsv" "$f" 4)
    nc=$(decl "$RUN/H.tsv" "$f" 5)
    {
        [ "$nc" = 0 ] || sed -n "$((hline - nc)),$((hline - 1))p" "$RUN/H.spec"
        echo "Patch$num: $f"
    } | insert_after "$line"
    item "add Patch$num: $f"

    args=$(applied "$RUN/H.tsv" "$rnum" 5)
    depth=$(applied "$RUN/H.tsv" "$rnum" 4)
    if [ -z "$depth" ]; then
        item "$f is declared but not applied, as in Remi's spec"
        return
    fi
    if [ "$depth" != 0 ]; then
        manual "conditional %patch for $f; add it by hand"
        return
    fi
    at=$(anchor "$f" applied)
    if [ -z "$at" ]; then
        manual "no %patch anchor for $f; apply it by hand"
        return
    fi
    at=$(decl "$RUN/O.tsv" "$at" 2)
    line=$(applied "$RUN/O.tsv" "$at" 3)
    depth=$(applied "$RUN/O.tsv" "$at" 4)
    if [ "$depth" != 0 ]; then
        line=$(awk -v ln="$line" -v d="$depth" '
            NR > ln && /^%if/ { d++ }
            NR > ln && /^%endif/ && --d == 0 { print NR; exit }' "$SPEC")
    fi
    if grep -qE '^[[:space:]]*%patch[[:space:]]+-P' "$SPEC"; then
        echo "%patch -P$num $args"
    else
        echo "%patch$num $args"
    fi | insert_after "$line"
}

# Returns 0 when there is something to verify and commit, 1 when the branch is done.
sync_branch() {
    local url=https://git.remirepo.net/rpms/scl-$B/php.git upver rc rel s f g x recorded=0
    SPEC=$WT/specs/lsphp$NN.spec.in
    SOURCES=$WT/build/SOURCES
    REMI=$CACHE/remi/scl-$B

    if [ -d "$REMI" ]; then
        remi fetch --quiet origin || { finish FAILED "cannot fetch $url"; return 1; }
    else
        git clone --quiet "$url" "$REMI" || { finish FAILED "cannot clone $url"; return 1; }
    fi
    HEAD=$(remi rev-parse origin/master)
    if [ -f "$WT/UPSTREAM.txt" ]; then
        recorded=1
        BASE=$(sed -n 's/^remi_commit=//p' "$WT/UPSTREAM.txt" | tr -d '[:space:]')
    elif [ -n "$BASE_REV" ]; then
        BASE=$BASE_REV
    elif [ -n "$BASE_DATE" ]; then
        BASE=$(remi rev-list -1 --before="$BASE_DATE" origin/master)
    else
        finish FAILED "no baseline; pass --base-date or --base-rev"
        return 1
    fi
    BASE=$(remi rev-parse --verify --quiet "$BASE^{commit}") ||
        { finish FAILED "baseline commit not found in Remi's repo"; return 1; }
    say "$B: base=${BASE:0:12} head=${HEAD:0:12}"
    if [ "$recorded" = 1 ] && [ "$BASE" = "$HEAD" ]; then
        finish UP-TO-DATE
        return 1
    fi

    remi show "$BASE:php.spec" > "$RUN/B.spec" && remi show "$HEAD:php.spec" > "$RUN/H.spec" ||
        { finish FAILED "cannot read php.spec from Remi's repo"; return 1; }
    upver=$(sed -nE 's/^%global[[:space:]]+upver[[:space:]]+([^[:space:]]+).*/\1/p' "$RUN/H.spec")
    rc=$(sed -nE 's/^%global[[:space:]]+rcver[[:space:]]+([^[:space:]]+).*/\1/p' "$RUN/H.spec")
    if [ "$upver$rc" != "$VER" ]; then
        finish SKIPPED "upstream is $upver$rc, lsphp_versions is $VER"
        return 1
    fi
    rel=$(sed -nE 's/^Release:[[:space:]]*([^%[:space:]]+).*/\1/p' "$RUN/H.spec")

    spec_scan "$RUN/B.spec" > "$RUN/B.tsv"
    spec_scan "$RUN/H.spec" > "$RUN/H.tsv"
    scan_ours
    for x in B H O; do
        if grep -q '^E' "$RUN/$x.tsv" || ! grep -q '^D' "$RUN/$x.tsv"; then
            finish FAILED "cannot parse the patch lines ($x): $(grep -m1 '^E' "$RUN/$x.tsv" | cut -f2-)"
            return 1
        fi
        awk -F'\t' '$1 == "D" { print $3 }' "$RUN/$x.tsv" > "$RUN/$x.files"
    done

    only_in "$RUN/H.files" "$RUN/B.files" > "$RUN/added"
    only_in "$RUN/B.files" "$RUN/H.files" > "$RUN/removed"
    : > "$RUN/renamed"
    while read -r f; do
        s=$(suffix_of "$RUN/B.tsv" "$f")
        [ -n "$s" ] || continue
        while read -r g; do
            [ "$(suffix_of "$RUN/H.tsv" "$g")" = "$s" ] || continue
            printf '%s %s\n' "$f" "$g" >> "$RUN/renamed"
            break
        done < "$RUN/added"
    done < "$RUN/removed"

    while read -r f g; do rename_patch "$f" "$g"; done < "$RUN/renamed"
    while read -r f; do
        ! grep -qxF "$f" "$RUN/added" || continue
        [ "$(remi rev-parse "$BASE:$f")" != "$(remi rev-parse "$HEAD:$f")" ] || continue
        update_patch "$f"
    done < "$RUN/H.files"
    while read -r f; do
        awk -v f="$f" '$1 == f { x = 1 } END { exit !x }' "$RUN/renamed" || remove_patch "$f"
    done < "$RUN/removed"
    while read -r f; do
        awk -v f="$f" '$2 == f { x = 1 } END { exit !x }' "$RUN/renamed" || add_patch "$f"
    done < "$RUN/added"

    printf 'remi_repo=%s\nremi_commit=%s\n' "$url" "$HEAD" > "$RUN/upstream"
    s="lsphp$NN: sync patches with Remi scl-$B@${HEAD:0:12}"
    if [ -z "$(git -C "$WT" status --porcelain)" ] && [ ! -s "$RUN/manual" ]; then
        if [ "$recorded" = 1 ]; then
            finish UP-TO-DATE "no patch changes up to Remi ${HEAD:0:12}"
            return 1
        fi
        : > "$RUN/baseline-only"
        s="lsphp$NN: record Remi baseline scl-$B@${HEAD:0:12}"
        item "no patch changes"
    fi
    {
        printf '%s\n\n' "$s"
        printf -- '- upstream: %s..%s (php %s-%s)\n' "${BASE:0:12}" "${HEAD:0:12}" "$upver$rc" "$rel"
        cat "$RUN/items"
    } > "$RUN/msg"
}

# --- container scripts -----------------------------------------------------

read -r -d '' VERIFY_SCRIPT << 'EOF'
top=/tmp/top; mkdir -p $top/SOURCES $top/SPECS
cp -a /wt/build/SOURCES/. $top/SOURCES/
cp /src/php-$VER.tar.gz $top/SOURCES/
spec=$top/SPECS/lsphp$NN.spec
sed -e "s:%%VERSION%%:$VER:g" -e "s:%%BUILD%%:1:g" -e "s:%%LSAPIVER%%:$LSAPI:g" /wt/specs/lsphp$NN.spec.in > $spec
rpmbuild -bp --nodeps --define "_topdir $top" --define "dist .el9" $spec
src=$(find $top/BUILD -maxdepth 2 -type d -name "php-$VER" | head -n 1)
tree=/tmp/chk; mkdir -p $tree/sapi/litespeed
cp $src/litespeed-$LSAPI/*.c $src/litespeed-$LSAPI/*.h $tree/sapi/litespeed/
@LSAPI_CHECK@
EOF

read -r -d '' BUILD_SCRIPT << 'EOF'

dnf -y builddep $spec
rpmbuild -bb --define "_topdir $top" --define "dist .el9" $spec
cp -r $src/ext/calendar /tmp/cal
dnf -y install $(ls $top/RPMS/*/*.rpm | grep -vE 'debug(info|source)')
echo "=== smoke test"; set -x
p=/usr/local/lsws/lsphp$NN
$p/bin/lsphp -v
cd /tmp/cal; $p/bin/phpize; ./configure --with-php-config=$p/bin/php-config; make
# sessions: default path, writable by an unprivileged user, cleaned up by the real cron job
cd /
s=/var/lib/lsphp$NN/sessions
[ "$($p/bin/php -n -r 'echo ini_get("session.save_path");')" = $s ]
[ "$($p/bin/php -r 'echo ini_get("session.gc_probability");')" = 0 ]
[ "$(stat -c '%a %U:%G' $s)" = '1733 root:root' ]
runuser -u nobody -- $p/bin/php -n -r 'session_start(); $_SESSION["x"] = 1; session_write_close();'
ls $s/sess_*; $p/bin/sessionclean; ls $s/sess_*
sed -i -E 's/^session\.gc_maxlifetime.*/session.gc_maxlifetime = 1/' $p/etc/php.ini
mkdir -p /srv/alt; touch /srv/alt/sess_x; printf '\nsession.save_path = "/srv/alt"\n' >> $p/etc/php.ini
sed -i 's/^09,39/*/' /etc/cron.d/lsphp$NN-common; crond
sleep 200
[ -z "$(ls $s/sess_* /srv/alt/sess_* 2>/dev/null)" ]
echo "=== smoke test passed"
EOF

# ---------------------------------------------------------------------------
# Shared part: identical in rpm-lsphp and debian-lsphp. Change both together.
# ---------------------------------------------------------------------------

say() { printf '%s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
usage_error() { printf 'ERROR: %s\n\n' "$*" >&2; usage >&2; exit 2; }

item() { printf -- '- %s\n' "$*" >> "$RUN/items"; }
manual() { printf '%s\n' "$*" >> "$RUN/manual"; item "merged by hand: $*"; }

set_status() {
    STATUS[$B]=$1
    DETAIL[$B]=${2:-}
    say "$B: $1${2:+ - $2}"
}

drop_worktree() {
    git -C "$REPO" worktree remove --force "$WT" 2> /dev/null
    rm -rf "$RUN"
}

# Final status for a branch whose worktree holds nothing worth keeping.
finish() {
    drop_worktree
    set_status "$@"
}

pending() {
    set_status PENDING "$1. Worktree: $WT. Fix there, then: ./sync-upstream.sh --continue $B  (or --abort $B)"
}

sha256() {
    if command -v sha256sum > /dev/null; then sha256sum "$1"; else shasum -a 256 "$1"; fi | awk '{ print $1 }'
}

# download <url> <file>: keeps an existing file.
download() {
    [ -s "$2" ] && return 0
    mkdir -p "$(dirname "$2")"
    curl -fsSL -o "$2.tmp" "$1" && mv "$2.tmp" "$2"
}

# strip_litespeed <in> <out> <stripped-out>: drop the file sections under sapi/litespeed.
strip_litespeed() {
    # shellcheck disable=SC2016
    LC_ALL=C awk -v stripped="$3" '
function flush(   i) {
    if (n == 0) return
    if (drop) {
        printf "# NOTE (lsphp): %s hunks dropped - sapi/litespeed is replaced by LSAPI sources before patching\n", path
        for (i = 1; i <= n; i++) print sec[i] >> stripped
        dropped++
    } else { for (i = 1; i <= n; i++) print sec[i]; kept++ }
    n = 0; drop = 0; path = ""
}
function add(l) { sec[++n] = l }
function hdr(l) {
    if (l ~ /^(diff |--- |\+\+\+ )/ && match(l, /sapi\/litespeed\/[^ \t]+/)) {
        drop = 1
        if (path == "" || l ~ /^\+\+\+ /) path = substr(l, RSTART, RLENGTH)
    }
}
BEGIN { state = "OUT"; o = 0; w = 0 }
state == "HUNK" && (o > 0 || w > 0) {
    c = substr($0, 1, 1)
    if (c == "-") o--; else if (c == "+") w--; else if (c != "\\") { o--; w-- }
    add($0); next
}
state == "HUNK" && /^\\/ { add($0); next }
/^@@ -[0-9]+(,[0-9]+)? \+[0-9]+(,[0-9]+)? @@/ && state != "OUT" {
    split($0, f, " ")
    o = (f[2] ~ /,/) ? substr(f[2], index(f[2], ",") + 1) + 0 : 1
    w = (f[3] ~ /,/) ? substr(f[3], index(f[3], ",") + 1) + 0 : 1
    state = "HUNK"; add($0); next
}
/^diff / { flush(); state = "HDR"; add($0); hdr($0); next }
/^--- / && state != "HDR" { flush(); state = "HDR"; add($0); hdr($0); next }
state == "HDR" { add($0); hdr($0); next }
{ flush(); state = "OUT"; print }
END { flush(); printf "kept=%d dropped=%d\n", kept, dropped > "/dev/stderr" }
' "$1" > "$2"
}

# without_litespeed <in> <out> <stripped-out>: byte-for-byte copy unless the patch touches
# sapi/litespeed. Sets STRIPPED=1 when sections were dropped; returns 1 when nothing is left.
without_litespeed() {
    local counts
    STRIPPED=0
    if ! LC_ALL=C grep -aqE '^(diff |--- |\+\+\+ ).*sapi/litespeed/' "$1"; then
        cp "$1" "$2"
        return
    fi
    counts=$(strip_litespeed "$1" "$2" "$3" 2>&1)
    [[ $counts == *dropped=0* ]] || STRIPPED=1
    [[ $counts != *kept=0\ * ]]
}

ensure_image() {
    docker image inspect "$1" > /dev/null 2>&1 && return
    say "building docker image $1"
    dockerfile "$1" | docker build --quiet -t "$1" - > /dev/null
}

# run_container <image> <script> <log>
run_container() {
    ensure_image "$1" || { say "cannot build docker image $1" > "$3"; return 1; }
    docker run --rm -e NN="$NN" -e VER="$VER" -e LSAPI="$LSAPI" \
        -v "$WT:/wt:ro" -v "$CACHE/src:/src:ro" -v "$RUN:/scratch" \
        "$1" bash -euo pipefail -c "$2" > "$3" 2>&1
}

# Runs in the container with $tree = directory holding the LSAPI sapi/litespeed sources.
# shellcheck disable=SC2016
LSAPI_CHECK='
: > /scratch/lsapi-check.txt
for d in /scratch/stripped/*.diff; do
    [ -e "$d" ] || continue
    if patch -p1 -R --dry-run -f -s -d "$tree" < "$d"; then r=OK; else r=MISSING; fi
    echo "LSAPI-$r $(basename "$d" .diff)" >> /scratch/lsapi-check.txt
done
'
VERIFY_SCRIPT=${VERIFY_SCRIPT/@LSAPI_CHECK@/"$LSAPI_CHECK"}

open_worktree() {
    local err
    if [ -e "$WT" ]; then
        set_status FAILED "pending worktree at $WT; fix it and run --continue $B, or --abort $B"
        return 1
    fi
    git -C "$REPO" worktree prune
    if ! git -C "$REPO" show-ref --verify --quiet "refs/remotes/origin/$B"; then
        set_status FAILED "origin has no branch $B"
        return 1
    fi
    rm -rf "$RUN"
    mkdir -p "$RUN/stripped" "$(dirname "$WT")"
    if git -C "$REPO" show-ref --verify --quiet "refs/heads/$B"; then
        err=$(git -C "$REPO" worktree add --quiet "$WT" "$B" 2>&1) || { finish FAILED "$err"; return 1; }
        if ! git -C "$WT" merge --quiet --ff-only "origin/$B" > /dev/null 2>&1; then
            finish FAILED "local $B has diverged from origin/$B"
            return 1
        fi
    else
        err=$(git -C "$REPO" worktree add --quiet --track -b "$B" "$WT" "origin/$B" 2>&1) ||
            { finish FAILED "$err"; return 1; }
    fi
}

commit_branch() {
    cat "$RUN/msg" "$RUN/results" > "$RUN/commit-msg"
    cp "$RUN/upstream" "$WT/UPSTREAM.txt"
    if ! git -C "$WT" add -A -- $(pathspecs) UPSTREAM.txt ||
        ! git -C "$WT" commit --quiet -F "$RUN/commit-msg"; then
        pending "git commit failed"
        return
    fi
    if ! git -C "$REPO" worktree remove "$WT"; then
        set_status SYNCED "committed, but the worktree has other changes: $WT"
        return
    fi
    rm -rf "$RUN"
    set_status SYNCED "$(git -C "$REPO" log -1 --format='%h %s' "$B")${1:+ ($1)}"
}

verify_and_commit() {
    local missing=
    : > "$RUN/results"
    if [ -e "$RUN/baseline-only" ] && [ "$BUILD" = 0 ]; then
        commit_branch
        return
    fi
    if [ "$VERIFY" = 0 ]; then
        say "- verified: NO (--no-verify)" >> "$RUN/results"
        commit_branch
        return
    fi
    fetch_sources || { pending "cannot download the sources"; return; }
    say "$B: verifying in $VERIFY_IMAGE"
    if ! run_container "$VERIFY_IMAGE" "$VERIFY_SCRIPT" "$RUN/verify.log"; then
        tail -n 40 "$RUN/verify.log"
        pending "verification failed, see $RUN/verify.log"
        return
    fi
    verified_line >> "$RUN/results"
    missing=$(sed -n 's/^LSAPI-MISSING //p' "$RUN/lsapi-check.txt" | tr '\n' ' ')
    [ -z "$missing" ] ||
        say "- WARNING: stripped sapi/litespeed hunks not found in LSAPI $LSAPI: ${missing% }" >> "$RUN/results"
    if [ "$BUILD" = 1 ]; then
        say "$B: building in $BUILD_IMAGE"
        if ! run_container "$BUILD_IMAGE" "$VERIFY_SCRIPT"$'\n'"$BUILD_SCRIPT" "$RUN/build.log"; then
            tail -n 40 "$RUN/build.log"
            pending "build failed, see $RUN/build.log"
            return
        fi
        built_line >> "$RUN/results"
        mkdir -p "$CACHE/logs/$NAME"
        cp "$RUN/build.log" "$CACHE/logs/$NAME/$B-build.log"
    fi
    commit_branch "${missing:+LSAPI-MISSING: ${missing% }}"
}

run_branch() {
    B=$1
    NN=${B#php}
    V=${NN:0:1}.${NN:1}
    WT=$CACHE/worktrees/$NAME/$B
    RUN=$CACHE/run/$NAME/$B

    if [ "$MODE" != sync ]; then
        if [ ! -d "$WT" ]; then
            set_status FAILED "no pending worktree at $WT"
        elif [ "$MODE" = abort ]; then
            finish ABORTED
        elif [ ! -f "$RUN/msg" ]; then
            set_status FAILED "$RUN/msg is missing; run --abort $B and sync again"
        else
            VER=$(git -C "$REPO" show origin/main:lsphp_versions | sed -n "s/^$B=//p" | tr -d '[:space:]')
            verify_and_commit
        fi
        return
    fi

    open_worktree || return
    VER=$(git -C "$REPO" show origin/main:lsphp_versions | sed -n "s/^$B=//p" | tr -d '[:space:]')
    : > "$RUN/items"
    : > "$RUN/manual"
    sync_branch || return
    if [ "$DRY" = 1 ]; then
        cat "$RUN/msg"
        sed 's/^/NEEDS MANUAL WORK: /' "$RUN/manual"
        git -C "$WT" status --short
        finish DRY-RUN "$(grep -c . "$RUN/manual" | sed 's/$/ manual item(s)/')"
    elif [ -s "$RUN/manual" ]; then
        pending "$(tr '\n' ';' < "$RUN/manual" | sed 's/;$//; s/;/; /g')"
    else
        verify_and_commit
    fi
}

CACHE=${SYNC_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/lsphp-sync}
REPO=$(git -C "$(dirname "${BASH_SOURCE[0]}")" rev-parse --show-toplevel) || exit 1
NAME=$(basename "$REPO")
MODE=sync DRY=0 VERIFY=1 BUILD=0 ALL=0
BRANCHES=()
declare -A STATUS DETAIL

while [ $# -gt 0 ]; do
    case $1 in
        -h | --help) usage; exit 0 ;;
        --dry-run) DRY=1 ;;
        --no-verify) VERIFY=0 ;;
        --build) BUILD=1 ;;
        --continue | --abort)
            [ "$MODE" = sync ] || usage_error "use only one of --continue and --abort"
            MODE=${1#--}
            ;;
        -*)
            repo_flag "$1" || usage_error "unknown option $1"
            [ $# -ge 2 ] || usage_error "$1 needs a value"
            repo_flag "$1" "$2"
            shift
            ;;
        all) ALL=1 ;;
        php[0-9][0-9]) BRANCHES+=("$1") ;;
        *) usage_error "unknown branch $1" ;;
    esac
    shift
done
if [ "$ALL" = 0 ] && [ ${#BRANCHES[@]} -eq 0 ]; then
    usage
    exit 0
fi
[ "$BUILD" = 0 ] || [ "$DRY$VERIFY" = 01 ] || usage_error "--build cannot be combined with --dry-run or --no-verify"
[ "$MODE" = sync ] || [ "$DRY" = 0 ] || usage_error "--dry-run cannot be combined with --$MODE"
check_repo_flags

for tool in git curl awk tar gunzip; do
    command -v "$tool" > /dev/null || die "$tool is required"
done
if [ "$MODE" != abort ] && [ "$DRY" = 0 ] && [ "$VERIFY" = 1 ]; then
    docker info > /dev/null 2>&1 || die "docker is required for verification (or pass --no-verify)"
fi
if [ "$MODE" = sync ]; then
    git -C "$REPO" fetch --quiet origin '+refs/heads/*:refs/remotes/origin/*' || die "git fetch failed"
fi
LSAPI=$(git -C "$REPO" show origin/main:lsapi_version | tr -d '[:space:]')
[[ $LSAPI =~ ^[0-9]+(\.[0-9]+)*$ ]] || die "cannot read the LSAPI version from origin/main:lsapi_version"

if [ "$ALL" = 1 ]; then
    BRANCHES=()
    while read -r b; do
        [ "$MODE" = sync ] || [ -d "$CACHE/worktrees/$NAME/$b" ] || continue
        BRANCHES+=("$b")
    done < <(git -C "$REPO" for-each-ref --format='%(refname:lstrip=3)' 'refs/remotes/origin/php[0-9][0-9]' | sort)
    [ ${#BRANCHES[@]} -gt 0 ] || die "no matching branches"
fi

for b in "${BRANCHES[@]}"; do
    run_branch "$b"
done

say
rc=0
for b in "${BRANCHES[@]}"; do
    printf '%s  %-10s  %s\n' "$b" "${STATUS[$b]}" "${DETAIL[$b]}"
    case ${STATUS[$b]} in PENDING | FAILED) rc=1 ;; esac
done
exit $rc
