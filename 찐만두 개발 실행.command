#!/bin/bash
set -e
here="$(cd -- "$(dirname -- "$0")" && pwd)"
exec "$here/dev" "${1:-start}"
