#!/usr/bin/env bash
# Upload one PHP version's packages to the dev repo and update the repo index.
# build-branch.yml runs this only after every build of that version has passed.
#
# Environment:
#   BUILD_KEY  SSH key for the dev server
#   PREFIX     folder name prefix: packages/<PREFIX>-<EL version>-<arch>/*.rpm
#   VERSION    package version
#   TARGETS    "<EL version>:<arch>:<build number> ..."
set -euo pipefail

server=repo-dev.litespeedtech.com
ssh=(ssh -T -o StrictHostKeyChecking=no -o ConnectTimeout=30)

die() { echo "ERROR: $*" >&2; exit 1; }

# Check everything before uploading anything.
[ -n "$TARGETS" ] || die "nothing to upload"
for target in $TARGETS; do
    IFS=: read -r distro arch build <<<"$target"
    compgen -G "packages/$PREFIX-$distro-$arch/*-$VERSION-$build.el*.rpm" >/dev/null ||
        die "no $VERSION-$build packages for EL$distro $arch (build artifacts expire; start a new run)"
done
eval "$(ssh-agent -s)" >/dev/null
trap 'ssh-agent -k >/dev/null' EXIT
ssh-add -q - <<<"$BUILD_KEY"
"${ssh[@]}" "root@$server" 'command -v flock >/dev/null && test -x /var/www/gen_rpm_release.sh' ||
    die "cannot reach $server, or flock or gen_rpm_release.sh is missing there"

folder() { # <EL version> <arch> <build number>
    if [ "$3" -gt 1 ]; then echo "/var/www/html/centos/$1/update/$2/RPMS/"; else echo "/var/www/html/centos/$1/$2/RPMS/"; fi
}

for target in $TARGETS; do
    IFS=: read -r distro arch build <<<"$target"
    echo "== upload EL$distro $arch build $build"
    rsync -av -e "${ssh[*]}" "packages/$PREFIX-$distro-$arch/"*.rpm "root@$server:$(folder "$distro" "$arch" "$build")"
done

# The lock makes all build-all publish jobs, from any run, update the index one at a time.
for target in $TARGETS; do
    IFS=: read -r distro arch build <<<"$target"
    files=("packages/$PREFIX-$distro-$arch/"*.rpm)
    echo "== index EL$distro $arch"
    "${ssh[@]}" "root@$server" "flock /var/lock/lsphp-index.lock /var/www/gen_rpm_release.sh $distro $(folder "$distro" "$arch" "$build") \"${files[*]##*/}\"" </dev/null
done
