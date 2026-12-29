#!/usr/bin/env bash
# Run on the target architecture in a disposable builder or test VM.
set -euo pipefail
headers=$(realpath "${1:?expected extracted linux-headers directory}")
release=${headers##*/linux-headers-}
[[ "$release" =~ ^[0-9]+\.[0-9]+\.[0-9]+-bbrv3$ && -s "$headers/.config" ]] || exit 1
work=$(mktemp -d)
trap 'rm -rf -- "$work"' EXIT
module="$work/src/bbr_probe-1"
mkdir -p "$module" "$work/dkms" "$work/modules"
echo "Kernel: $release"
getconf GNU_LIBC_VERSION
gcc --version | head -n 1
result=0
find "$headers" -type f -perm /111 -print0 >"$work/tools"
while IFS= read -r -d '' tool; do
    if readelf -h "$tool" >/dev/null 2>&1; then
        symbols=$(readelf --version-info "$tool" | sed -nE 's/.*Name: (GLIBC_[0-9.]+).*/\1/p' | sort -V | tail -n1)
        printf '%s %s\n' "${tool#"$headers"/}" "${symbols:-static}"
        if [[ -n "$symbols" ]]; then
            if ! libs=$(LC_ALL=C ldd "$tool" 2>&1) || [[ "$libs" == *"not found"* ]]; then
                printf 'FAIL loading %s\n%s\n' "${tool#"$headers"/}" "$libs" >&2
                result=1
            fi
        fi
    fi
done <"$work/tools"
if (( result == 0 )); then echo 'PASS headers tools'; fi
cat >"$module/bbr_probe.c" <<'EOF'
#include <linux/module.h>
MODULE_LICENSE("GPL");
MODULE_DESCRIPTION("Header compatibility build probe");
EOF
echo 'obj-m := bbr_probe.o' > "$module/Makefile"
cat > "$module/dkms.conf" <<'EOF'
PACKAGE_NAME="bbr_probe"
PACKAGE_VERSION="1"
BUILT_MODULE_NAME[0]="bbr_probe"
DEST_MODULE_LOCATION[0]="/extra"
AUTOINSTALL="no"
EOF
if make -C "$headers" M="$module" modules && [[ -s "$module/bbr_probe.ko" ]]; then
    echo 'PASS external module'
else
    echo 'FAIL external module' >&2
    result=1
fi
make -C "$headers" M="$module" clean || result=1
args=(-m bbr_probe -v 1 --sourcetree "$work/src" --dkmstree "$work/dkms" --installtree "$work/modules")
dkms add "${args[@]}"
if ! dkms build "${args[@]}" -k "$release" --kernelsourcedir "$headers"; then
    echo 'FAIL DKMS build' >&2
    find "$work/dkms" -name make.log -exec tail -40 {} \;
    exit 1
fi
test -n "$(find "$work/dkms" -name 'bbr_probe.ko*' -size +0c -print -quit)"
echo 'PASS DKMS build'
exit "$result"
