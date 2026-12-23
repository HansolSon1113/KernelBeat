#!/bin/sh
# 캐글 프록시와 같은 경로 모양으로 로컬 Jupyter를 띄운다: Tests/jupyter.sh <포트> <작업 폴더>
cd "$(dirname "$0")" && here=$PWD
mkdir -p "$2" && cd "$2"
exec "$here/.venv/bin/jupyter-server" --no-browser --ServerApp.ip=127.0.0.1 --ServerApp.port="$1" \
  --ServerApp.port_retries=0 --ServerApp.base_url=/k/1/test/proxy --IdentityProvider.token="${KB_TEST_TOKEN-testtoken}" --ServerApp.disable_check_xsrf="${KB_TEST_OPEN-False}" \
  --ServerApp.root_dir="$2"
