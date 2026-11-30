#!/bin/sh
set -eu

CDPATH='' cd -- "$(dirname -- "$0")"
set -- /bin/sh -c '
    export MOJO_LISTEN="${MOJO_LISTEN:-http://127.0.0.1:3000}"
    exec perl -S morbo script/compute_hub
'

if [ -f .env ]; then
    if ! command -v dotenv >/dev/null 2>&1; then
        printf '%s\n' 'The dotenv CLI is required to load .env. Install python-dotenv[cli].' >&2
        exit 1
    fi
    exec dotenv -f .env run --override -- "$@"
fi

exec "$@"
