#!/usr/bin/env bash
# Builds the Angular client bundles into <client>/dist: English (production) and German
# (production-de). Needs Node.js >= 20 and writes node_modules into the client directory.
#
# Called by run_deploy.py and by the client stage of the Dockerfile, so that both produce the
# same bundles - the Dockerfile builds them separately to keep Node.js and node_modules out of
# the runtime image, and run_deploy.py then runs with --skip-client-build.
#
#   build_client.sh [<client directory>]      (default: the current directory)
set -euo pipefail

cd "${1:-.}"

# The deployed app links to the university's imprint instead of the in-app page.
sed -i -e 's#routerLink="/imprint"#href="https://www.uni-wuerzburg.de/en/sonstiges/imprint-privacy-policy/"#g' \
    src/app/app.component.html

echo "==> npm install ($(pwd))"
npm install

for config in production production-de; do
    echo "==> ng build --configuration $config"
    node_modules/.bin/ng build --configuration "$config"
done
