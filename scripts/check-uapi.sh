#!/usr/bin/env bash
# Execute from the patched kernel tree. HOSTCC checks the exported interface.
set -euo pipefail
out=$(mktemp -d)
trap 'rm -rf -- "$out"' EXIT
make -s -j"${JOBS:-$(nproc)}" headers_install INSTALL_HDR_PATH="$out"
cat > "$out/test.c" <<'EOF'
#include <linux/tcp.h>
_Static_assert(TCPI_OPT2_ECN_LOW == 1, "unexpected ECN bit");
int main(void) { return 0; }
EOF
"${HOSTCC:-cc}" -std=c11 -I"$out/include" -MD -MF "$out/deps" -c "$out/test.c" -o "$out/test.o"
grep -F "$out/include/linux/tcp.h" "$out/deps"
