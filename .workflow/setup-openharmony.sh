#!/usr/bin/env bash
set -euo pipefail
echo "Gitee source build: $(git rev-parse HEAD)"
cat /etc/os-release | head -n 3
df -h .
python3 --version
if command -v apt-get >/dev/null; then
  export DEBIAN_FRONTEND=noninteractive
  if ! command -v unzip >/dev/null || ! command -v curl >/dev/null || ! ldconfig -p | grep 'libGL.so.1' >/dev/null; then
    apt-get -o Acquire::Retries=2 update -qq
    apt-get install -y --no-install-recommends curl unzip libgl1 libx11-6
    if apt-cache show libncurses5 >/dev/null 2>&1; then
      apt-get install -y --no-install-recommends libncurses5
    fi
  fi
fi
for tool in curl unzip sha256sum tar git; do command -v "$tool"; done
tools=$(mktemp -d)
trap 'rm -rf -- "$tools"' EXIT
install_tool() {
  local target=$1 url=$2 checksum=$3
  echo "Installing $target"
  curl -fsSL --retry 3 --connect-timeout 30 "$url" -o "$tools/package.tar.gz"
  echo "$checksum  $tools/package.tar.gz" | sha256sum -c -
  mkdir "$tools/$target"
  tar -xzf "$tools/package.tar.gz" --strip-components=1 -C "$tools/$target"
  rm "$tools/package.tar.gz"
}
install_tool node https://repo.huaweicloud.com/nodejs/v24.14.0/node-v24.14.0-linux-x64.tar.gz dbf5b8665dec15e59e6359a517fefb47b23fdb9152d8def975b9bca3dfc6d355
install_tool java https://repo.huaweicloud.com/openjdk/17.0.2/openjdk-17.0.2_linux-x64_bin.tar.gz 0022753d0cceecacdd3a795dd4cea2bd7ffdf9dc06e22ffd1be98411742fbb44
export JAVA_HOME="$tools/java"
export PATH="$tools/node/bin:$JAVA_HOME/bin:$PATH"
export CMAKE_BUILD_PARALLEL_LEVEL=2
node --version
java -version
bash .workflow/build-openharmony.sh "$@"
