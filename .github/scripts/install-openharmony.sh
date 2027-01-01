#!/usr/bin/env bash
set -euo pipefail

tools_root="${1:?Pass the toolchain cache directory}"
clt_home="$tools_root/command-line-tools"
sdk_home="$tools_root/sdk"
clt_url='https://repo.huaweicloud.com/harmonyos/compiler/hvigor/26.0.0.621/command-line-tools.tar'
clt_sha='83888fb65cb80d40f07af0bd27d76cae005551265a3b0cd437b8a4f0c93d13cc'
sdk_url='https://repo.huaweicloud.com/openharmony/os/7.0-Release/ohos-sdk-windows_linux-public_20260829.tar.gz'
sdk_sha='6bf6ae1efe8de0e8bd15ddbd7fac58bcb54d9620262a541b9b219439317a4c42'

mkdir -p "$tools_root"
if [[ ! -f "$tools_root/.installed" ]]; then
  scratch="$(mktemp -d)"
  trap 'rm -rf -- "$scratch"' EXIT

  curl --fail --location --retry 4 --retry-delay 5 --connect-timeout 30 \
    --output "$scratch/clt.tar" "$clt_url"
  printf '%s  %s\n' "$clt_sha" "$scratch/clt.tar" | sha256sum --check --strict
  mkdir -p "$clt_home"
  tar -xf "$scratch/clt.tar" -C "$clt_home"
  rm -- "$scratch/clt.tar"

  curl --fail --location --retry 4 --retry-delay 5 --connect-timeout 30 \
    --output "$scratch/sdk.tar.gz" "$sdk_url"
  printf '%s  %s\n' "$sdk_sha" "$scratch/sdk.tar.gz" | sha256sum --check --strict
  mkdir -p "$sdk_home/26.0.0"
  python3 - "$scratch/sdk.tar.gz" "$sdk_home/26.0.0" "$scratch" <<'PY'
import pathlib, shutil, subprocess, sys, tarfile

archive, destination, scratch = map(pathlib.Path, sys.argv[1:])
required = {'ets', 'js', 'native', 'toolchains', 'previewer'}
installed = set()
with tarfile.open(archive, 'r:gz') as source:
    for member in source:
        path = pathlib.PurePosixPath(member.name)
        name = path.name
        component = name.split('-linux-x64-', 1)[0]
        if (
            len(path.parts) != 3
            or path.parts[:2] != ('ohos-sdk', 'linux')
            or not member.isfile()
            or not name.endswith('-linux-x64-26.0.0.38-Release.zip')
            or component not in required
            or component in installed
        ):
            continue
        package = scratch / name
        with source.extractfile(member) as incoming, package.open('wb') as output:
            shutil.copyfileobj(incoming, output)
        subprocess.run(['unzip', '-q', str(package), '-d', str(destination)], check=True)
        package.unlink()
        installed.add(component)
if installed != required:
    raise SystemExit('Missing Linux x64 SDK packages: ' + ', '.join(sorted(required - installed)))
PY
  rm -- "$scratch/sdk.tar.gz"
fi

test -x "$clt_home/bin/hvigorw"
test -x "$clt_home/bin/ohpm"
test -x "$clt_home/hvigor/bin/hvigorw"
test -x "$clt_home/ohpm/bin/ohpm"
python3 - "$sdk_home/26.0.0" <<'PY'
import json, pathlib, sys

sdk = pathlib.Path(sys.argv[1])
for component in ['ets', 'js', 'native', 'toolchains', 'previewer']:
    metadata = json.loads((sdk / component / 'oh-uni-package.json').read_text(encoding='utf-8'))
    if str(metadata['apiVersion']) != '26' or metadata.get('platformVersion') != '26.0.0':
        raise SystemExit('Expected OpenHarmony 26.0.0 SDK: ' + component)
    if metadata.get('version') != '26.0.0.38' or metadata.get('releaseType') != 'Release':
        raise SystemExit('Expected OpenHarmony SDK package 26.0.0.38: ' + component)
    print(component + ': ' + metadata['version'])
PY

node_path="$(command -v node)"
node_home="$(dirname "$(dirname "$node_path")")"
test -x "$node_path"
touch "$tools_root/.installed"
printf 'OHOS_CLT_HOME=%s\nOHOS_BASE_SDK_HOME=%s\nOHOS_SDK_HOME=%s\nDEVECO_SDK_HOME=%s\nDEVECO_NODE_HOME=%s\nNODE_HOME=%s\n' \
  "$clt_home" "$sdk_home" "$sdk_home" "$sdk_home" "$node_home" "$node_home" >> "$GITHUB_ENV"
printf '%s\n' "$clt_home/bin" >> "$GITHUB_PATH"
