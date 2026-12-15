#!/bin/bash
# Test a fresh installation made by dcache_aio.sh.
#
# Usage: test-installation.sh <password of the test user> [<fake tape directory>]
#
# Run it on the dCache server, as the user who ran dcache_aio.sh with sudo:
# Ada and Rclone are configured for that user. With a fake tape directory (--hsmbase),
# it also checks that a file written to /home/tester/tape arrives there; that needs sudo.
# It uploads a few test files to /home/tester, with a new name on every run.

set -uo pipefail

passwd="$1"
hsmbase="${2:-}"
webdav="https://localhost:2880"
failures=0
# Rclone compares only the size with this remote, so use new names instead of overwriting
run=$(date +%Y%m%d-%H%M%S)

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
head -c 1M /dev/urandom > "$work/test.bin"

# Run a test, and count the failures instead of stopping at the first one
function check {
    local name="$1"
    shift
    echo "--- $name"
    if "$@"; then
        echo "PASS: $name"
    else
        echo "FAIL: $name"
        failures=$((failures + 1))
    fi
}

function curl_tester {
    curl --silent --show-error --fail --insecure --location --user "tester:$passwd" "$@"
}

function test_webdav {
    curl_tester --output /dev/null --upload-file "$work/test.bin" "$webdav/home/tester/ci-webdav-$run.bin" &&
    curl_tester --output "$work/webdav.bin" "$webdav/home/tester/ci-webdav-$run.bin" &&
    cmp "$work/test.bin" "$work/webdav.bin"
}

function test_dcacheview {
    local status
    status=$(curl --silent --insecure --output /dev/null --write-out '%{http_code}' https://localhost:3880/)
    echo "HTTP status: $status"
    [ "$status" = 200 ]
}

function test_ada {
    ada-cli --no-verify whoami | tee "$work/whoami" &&
    grep -q tester "$work/whoami" &&
    ada-cli --no-verify list /home/tester | tee "$work/list" &&
    grep -q "ci-webdav-$run.bin" "$work/list"
}

function test_rclone {
    rclone copy "$work/test.bin" "dcache:/home/tester/ci-rclone-$run" &&
    rclone ls "dcache:/home/tester/ci-rclone-$run" &&
    rclone copyto "dcache:/home/tester/ci-rclone-$run/test.bin" "$work/rclone.bin" &&
    cmp "$work/test.bin" "$work/rclone.bin"
}

# The pool flushes the file to the fake tape directory after a while
function test_tape {
    local file
    local i
    curl_tester --output /dev/null --upload-file "$work/test.bin" "$webdav/home/tester/tape/ci-tape-$run.bin" || return 1
    for ((i = 0; i < 60; i++)); do
        while IFS= read -r file; do
            if sudo cmp --silent "$work/test.bin" "$file"; then
                echo "Found on fake tape after about $((i * 10)) seconds: $file"
                return 0
            fi
        done < <(sudo find "$hsmbase" -type f)
        sleep 10
    done
    echo "The file did not arrive in $hsmbase within 10 minutes. Files there:"
    sudo find "$hsmbase" -type f
    return 1
}

check "Upload and download with WebDAV" test_webdav
check "dCacheView answers" test_dcacheview
check "Ada" test_ada
check "Rclone" test_rclone
if [ -n "$hsmbase" ]; then
    check "Flush to fake tape" test_tape
fi

echo
if [ "$failures" -gt 0 ]; then
    echo "$failures test(s) failed."
    exit 1
fi
echo "All tests passed."
