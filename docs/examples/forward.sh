#!/bin/bash
# The commands of the forward how-to, in $FORWARD (default
# ~/forward-howto), which it creates and removes. Before each command it
# prints a line "+ COMMAND"; a command that exits other than the guide says,
# or a result that is not the one it shows, stops the script. eb-staged-rebuild
# and a C compiler must be on PATH.
set -euo pipefail

here=$(CDPATH='' cd -- "$(dirname -- "$0")" && pwd)
. "$here/steps.sh"
FORWARD=${FORWARD:-$HOME/forward-howto}

if [ -e "$FORWARD" ]; then
    echo "forward.sh: $FORWARD exists; remove it first" >&2
    exit 2
fi
mkdir -p "$FORWARD/bin"
install -m 755 "$here/eb-forward-standin" "$FORWARD/bin/eb"
cd "$FORWARD"
export PATH=$PWD/bin:$PATH

# The base stack: a read-only tree with a shared library, and its module file.
mkdir -p base/software/demo/1/lib base/software/demo/1/easybuild base/modules/all/demo local/software local/modules
printf 'int demo(void) { return 7; }\n' > demo.c
cc -shared -fPIC -Wl,-soname,libdemo.so.1 -o base/software/demo/1/lib/libdemo.so.1 demo.c
ln -s libdemo.so.1 base/software/demo/1/lib/libdemo.so
printf 'payload-base\n' > base/software/demo/1/PAYLOAD
cat > base/modules/all/demo/1.lua <<LUA
local root = "$PWD/base/software/demo/1"
conflict("demo")
setenv("EBROOTDEMO", root)
setenv("EBVERSIONDEMO", "1")
LUA
export DEMO_LIB=$PWD/base/software/demo/1/lib/libdemo.so.1
export EASYBUILD_INSTALLPATH_SOFTWARE=$PWD/local/software
export EASYBUILD_INSTALLPATH_MODULES=$PWD/local/modules
state=$PWD/local/.eb-staged-rebuild

step 0 eb-staged-rebuild forward --module demo/1 --to "$PWD/base/software/demo/1" \
    --module-file "$PWD/base/modules/all/demo/1.lua" --base-root "$PWD/base" --reason 'use the base demo until the fix is built' --dry-run
step 0 eb-staged-rebuild forward --module demo/1 --to "$PWD/base/software/demo/1" \
    --module-file "$PWD/base/modules/all/demo/1.lua" --base-root "$PWD/base" --reason 'use the base demo until the fix is built' --end-condition 'base 1.1 ships the fix' --run-id adopt
step 0 ls -l local/software/demo
step 0 cat local/modules/all/demo/1.lua
step 0 eb-staged-rebuild forward --check
step 0 eb-staged-rebuild forward --print-rpath-filter

printf 'int main(void) { return 0; }\n' > main.c
step 0 cc -o local/consumer main.c -L local/software/demo/1/lib -ldemo -Wl,--disable-new-dtags,-rpath,"$PWD/local/software/demo/1/lib"
step 0 sh -c 'readelf -d local/consumer | grep -E "RPATH|RUNPATH"'

step 0 eb-staged-rebuild run --backend installpath --run-id fix -- demo-1.eb
step 0 ls -lA local/software/demo
step 0 cat local/software/demo/1/PAYLOAD
step 0 cat local/modules/all/demo/1.lua
step 0 eb-staged-rebuild forward --check
step 0 eb-staged-rebuild forward --module demo/1 --to "$PWD/base/software/demo/1" \
    --module-file "$PWD/base/modules/all/demo/1.lua" --base-root "$PWD/base" --reason 'the fix is upstream' --run-id back
step 0 ls -lA local/software/demo
step 0 eb-staged-rebuild status --state-root "$state"
step 0 eb-staged-rebuild rollback --state-root "$state" back
step 0 ls -lA local/software/demo
step 0 cat local/software/demo/1/PAYLOAD
step 0 eb-staged-rebuild forward --module demo/1 --to "$PWD/base/software/demo/1" \
    --module-file "$PWD/base/modules/all/demo/1.lua" --base-root "$PWD/base" --reason 'the fix is upstream' --run-id back2
step 0 eb-staged-rebuild gc --state-root "$state" --grace-hours 0
step 0 ls -lA local/software/demo

cd
rm -rf "$FORWARD"
