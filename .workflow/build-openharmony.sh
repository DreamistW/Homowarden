#!/usr/bin/env bash
set -euo pipefail

mode="${1:-}"
if [[ "$mode" != test && "$mode" != release ]]; then
  echo "Usage: bash .workflow/build-openharmony.sh test|release" >&2
  exit 2
fi

repo_root="$(pwd -P)"
install_script="$repo_root/.github/scripts/install-openharmony.sh"
package_script="$repo_root/.github/scripts/package-release.py"
test -f "$install_script"
test -f "$package_script"

branch="${GITEE_BRANCH:-}"
if [[ "$mode" == test ]]; then
  if [[ "$branch" != openharmony ]]; then
    echo "Test builds are allowed only for GITEE_BRANCH=openharmony" >&2
    exit 1
  fi
else
  if [[ ! "$branch" =~ ^oh-v[0-9]+\.[0-9]+\.[0-9]+([-+][A-Za-z0-9.-]+)?$ ]]; then
    echo "Release builds require GITEE_BRANCH=oh-v<version>" >&2
    exit 1
  fi
fi

git_dir="$(git -C "$repo_root" rev-parse --absolute-git-dir)"
commit="$(git -C "$repo_root" rev-parse HEAD)"
work_root="$(mktemp -d "${TMPDIR:-/tmp}/homowarden-openharmony.XXXXXXXX")"
trap 'rm -rf -- "$work_root"' EXIT

export GITHUB_ENV="$work_root/github-env"
export GITHUB_PATH="$work_root/github-path"
: > "$GITHUB_ENV"
: > "$GITHUB_PATH"
bash "$install_script" "$work_root/toolchain"
while IFS= read -r assignment || [[ -n "$assignment" ]]; do
  [[ -n "$assignment" ]] || continue
  export "$assignment"
done < "$GITHUB_ENV"
while IFS= read -r path_entry || [[ -n "$path_entry" ]]; do
  [[ -n "$path_entry" ]] || continue
  export PATH="$path_entry:$PATH"
done < "$GITHUB_PATH"

if [[ "$mode" == release ]]; then
  version="$(python3 - "$repo_root/AppScope/app.json5" <<'PY'
import pathlib, re, sys
source = pathlib.Path(sys.argv[1]).read_text(encoding='utf-8')
match = re.search(r'"versionName"\s*:\s*"([^"]+)"', source)
if match is None:
    raise SystemExit('Could not read AppScope/app.json5 versionName')
print(match.group(1))
PY
)"
  if [[ "$branch" != "oh-v$version" ]]; then
    echo "Release branch must match AppScope/app.json5 versionName: oh-v$version" >&2
    exit 1
  fi
  notes_source="$repo_root/.github/release-notes/$version.md"
  if [[ ! -s "$notes_source" ]]; then
    echo "Add non-empty release notes before publishing: $notes_source" >&2
    exit 1
  fi
  mkdir -p "$repo_root/release"
  cp -- "$notes_source" "$repo_root/release/notes.md"
fi

mkdir -p "$repo_root/release"
for architecture in arm64 x64; do
  if [[ "$architecture" == arm64 ]]; then
    abi='arm64-v8a'
    excluded_abi='x86_64'
  else
    abi='x86_64'
    excluded_abi='arm64-v8a'
  fi
  source_dir="$work_root/source-$architecture"
  mkdir -p "$source_dir"
  git -C "$repo_root" archive HEAD | tar -x -C "$source_dir"
  cp -- "$source_dir/build-profile.example.json5" "$source_dir/build-profile.json5"

  python3 - "$source_dir/entry/build-profile.json5" "$abi" "$excluded_abi" <<'PY'
import json, pathlib, re, sys
profile = pathlib.Path(sys.argv[1])
abi, excluded_abi = sys.argv[2:]
source = profile.read_text(encoding='utf-8')
if re.search(r'["\']nativeLib["\']\s*:', source):
    raise SystemExit('Refusing to replace existing nativeLib configuration')
updated, abi_count = re.subn(
    r'("abiFilters"\s*:\s*)\[[^\]]*\]',
    lambda match: match.group(1) + json.dumps([abi]),
    source,
)
native_lib = json.dumps({'filter': {'excludes': [f'**/{excluded_abi}/*.so']}})
updated, build_count = re.subn(
    r'"buildOption"\s*:\s*\{',
    lambda match: match.group(0) + f'\n    "nativeLib": {native_lib},',
    updated,
)
if abi_count != 1 or build_count != 1:
    raise SystemExit('Expected one buildOption and one abiFilters in the entry build profile')
profile.write_text(updated, encoding='utf-8')
print('Building native ABI: ' + abi + ', excluding packaged ABI: ' + excluded_abi)
PY

  (
    cd "$source_dir"
    npm config set registry https://repo.huaweicloud.com/repository/npm/
    npm config set @ohos:registry https://repo.harmonyos.com/npm/
    ohpm config set registry https://ohpm.openharmony.cn/ohpm/
    ohpm install --all
    hvigorw assembleHap --mode module -p product=default -p module=entry@default -p buildMode=release --no-daemon
    package_dir="$work_root/artifacts-$architecture"`n    GIT_DIR="$git_dir" python3 .github/scripts/package-release.py \
      --architecture "$architecture" --output "$package_dir"`n    package_haps=("$package_dir"/*-release-unsigned.hap)`n    if (( ${#package_haps[@]} != 1 )); then`n      echo "Expected one packaged HAP for $architecture" >&2`n      exit 1`n    fi`n    test -f "${package_haps[0]}.sha256"`n    cp -- "${package_haps[0]}" "${package_haps[0]}.sha256" "$repo_root/release/"
  )
done

shopt -s nullglob
arm64_haps=("$repo_root"/release/*-arm64-release-unsigned.hap)
x64_haps=("$repo_root"/release/*-x64-release-unsigned.hap)
if (( ${#arm64_haps[@]} != 1 || ${#x64_haps[@]} != 1 )); then
  echo "Expected one arm64 and one x64 HAP in release assets" >&2
  exit 1
fi
for hap in "${arm64_haps[0]}" "${x64_haps[0]}"; do
  checksum="$hap.sha256"
  test -f "$checksum"
  (cd "$(dirname "$hap")" && sha256sum --check --strict "$(basename "$checksum")")
done
printf 'OpenHarmony %s build complete for %s (%s).\n' "$mode" "$branch" "$commit"
