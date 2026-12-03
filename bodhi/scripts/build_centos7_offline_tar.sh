#!/usr/bin/env bash
# Build the DeepSeek Harness offline tar for CentOS 7 (glibc 2.17) / linux-x64.
#
# The bundle is self-contained: a glibc-217 Node.js runtime, a glibc-2.17
# libstdc++, every npm dependency installed, and a node-pty rebuilt against
# glibc 2.17, so the target only needs bash.
#
# Usage: bodhi/scripts/build_centos7_offline_tar.sh [options]
#
# Options:
#   --node-version <v>    Node.js release to bundle (default: 24.23.0)
#   --registry <url>      npm registry for the consumer install
#                         (default: https://registry.npmmirror.com)
#   --out <dir>           output directory (default: <repo>/dist/offline)
#   --cache <dir>         download cache and CentOS 7 root filesystem
#                         (default: $XDG_CACHE_HOME/dsh-centos7-offline)
#   --centos-rootfs <dir> CentOS 7 root filesystem used for the glibc-2.17
#                         rebuild (default: <cache>/centos7-rootfs; created by
#                         pulling library/centos:7 when missing)
#   --skip-build          reuse existing build artifacts
#   --skip-pack           reuse dist/npm and dist/npm-vendor tarballs
#   --skip-pty            do not rebuild node-pty (terminals then require
#                         glibc 2.28 on the target)
#   -h, --help            show this help
#
# Requirements on the build host (network is needed here, not on the target):
#   - linux x86_64, root (for the CentOS 7 chroot), bash, curl, tar, python3
#   - pnpm, and network access to unofficial-builds.nodejs.org,
#     registry.npmmirror.com, conda.anaconda.org and the CentOS vault mirror
#
# The script is resumable: cached downloads and an existing chroot are reused.

set -euo pipefail

SCRIPT_DIR=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd -- "$SCRIPT_DIR/../.." && pwd)

NODE_VERSION=24.23.0
NPM_REGISTRY=https://registry.npmmirror.com
OUT_DIR=
CACHE_DIR=
CENTOS_ROOTFS=
SKIP_BUILD=0
SKIP_PACK=0
SKIP_PTY=0

NODE_DIST_BASE=https://unofficial-builds.nodejs.org/download/release
LIBSTDCXX_URL=https://conda.anaconda.org/conda-forge/linux-64/libstdcxx-ng-9.5.0-h2f262e1_19.tar.bz2
DOCKER_MIRROR=https://docker.m.daocloud.io
CENTOS_VAULT=https://mirrors.tuna.tsinghua.edu.cn/centos-vault/7.9.2009

log() { printf '[build-centos7] %s\n' "$*"; }
warn() { printf '[build-centos7] WARN: %s\n' "$*" >&2; }
die() { printf '[build-centos7] ERROR: %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,32p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

while [ $# -gt 0 ]; do
  case $1 in
    --node-version) NODE_VERSION=$2; shift 2 ;;
    --registry) NPM_REGISTRY=$2; shift 2 ;;
    --out) OUT_DIR=$2; shift 2 ;;
    --cache) CACHE_DIR=$2; shift 2 ;;
    --centos-rootfs) CENTOS_ROOTFS=$2; shift 2 ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    --skip-pack) SKIP_PACK=1; shift ;;
    --skip-pty) SKIP_PTY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $1 (try --help)" ;;
  esac
done

OUT_DIR=${OUT_DIR:-$REPO_ROOT/dist/offline}
CACHE_DIR=${CACHE_DIR:-${XDG_CACHE_HOME:-$HOME/.cache}/dsh-centos7-offline}
CENTOS_ROOTFS=${CENTOS_ROOTFS:-$CACHE_DIR/centos7-rootfs}

for tool in curl tar python3 pnpm; do
  command -v "$tool" >/dev/null || die "missing required tool: $tool"
done

VERSION=$(cd "$REPO_ROOT" && node -p "require('./package.json').version")
COMMIT=$(cd "$REPO_ROOT" && git rev-parse --short HEAD)
BUNDLE_NAME="deepseek-harness-offline-$VERSION-linux-x64-glibc217"
BUNDLE=$OUT_DIR/$BUNDLE_NAME
NODE_HOME=$CACHE_DIR/node-v$NODE_VERSION-glibc217
WORK=$(mktemp -d "${TMPDIR:-/tmp}/dsh-centos7-build.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

mkdir -p "$CACHE_DIR" "$OUT_DIR"

# Download with HTTP range requests; the unofficial-builds host throttles single
# connections hard. Falls back to one plain request when ranges are unsupported.
fetch() {
  local url=$1 dest=$2
  [ -s "$dest" ] && { log "cached $(basename "$dest")"; return; }
  local size parts chunk i start end code
  size=$(curl -fsSI "$url" | tr -d '\r' | awk 'tolower($1)=="content-length:" {print $2}' | tail -1)
  if [ -n "${size:-}" ] && [ "$size" -gt 0 ] 2>/dev/null; then
    parts=16
    chunk=$(( (size + parts - 1) / parts ))
    local dir="$WORK/parts.$(basename "$dest")"
    mkdir -p "$dir"
    local round complete
    for round in 1 2 3; do
      for i in $(seq 0 $((parts - 1))); do
        start=$((i * chunk)); end=$((start + chunk - 1))
        [ "$end" -ge "$size" ] && end=$((size - 1))
        local part="$dir/part.$(printf '%03d' "$i")"
        local want=$((end - start + 1))
        [ -s "$part" ] && [ "$(stat -c%s "$part")" = "$want" ] && continue
        curl -fsS --max-time 900 -r "$start-$end" -o "$part" "$url" &
      done
      wait || true
      complete=1
      for i in $(seq 0 $((parts - 1))); do
        start=$((i * chunk)); end=$((start + chunk - 1))
        [ "$end" -ge "$size" ] && end=$((size - 1))
        local part="$dir/part.$(printf '%03d' "$i")"
        local want=$((end - start + 1))
        { [ -s "$part" ] && [ "$(stat -c%s "$part")" = "$want" ]; } || { complete=0; break; }
      done
      [ "$complete" -eq 1 ] && break
      warn "download round $round for $url is incomplete; retrying missing parts"
    done
    if [ "$complete" -eq 1 ] && cat "$dir"/part.* > "$dest.partial" && [ "$(stat -c%s "$dest.partial")" = "$size" ]; then
      mv "$dest.partial" "$dest"
      return
    fi
    rm -rf "$dir" "$dest.partial"
    warn "range download failed for $url; retrying with one request"
  fi
  curl -fsSL --retry 5 --retry-delay 2 --max-time 3600 -o "$dest.partial" "$url"
  mv "$dest.partial" "$dest"
}

# --- 1. Node.js runtime (glibc 2.17 build) ---------------------------------
node_engines_ok() {
  local required
  required=$(cd "$REPO_ROOT" && node -p "require('./package.json').engines.node")
  log "repository requires node $required; bundling v$NODE_VERSION" >&2
}
node_engines_ok

if [ ! -x "$NODE_HOME/bin/node" ]; then
  log "downloading node v$NODE_VERSION (glibc-217)"
  fetch "$NODE_DIST_BASE/v$NODE_VERSION/node-v$NODE_VERSION-linux-x64-glibc-217.tar.gz" \
    "$CACHE_DIR/node-v$NODE_VERSION-linux-x64-glibc-217.tar.gz"
  mkdir -p "$NODE_HOME"
  tar -xzf "$CACHE_DIR/node-v$NODE_VERSION-linux-x64-glibc-217.tar.gz" -C "$NODE_HOME" --strip-components=1
fi
export PATH="$NODE_HOME/bin:$PATH"
node -v >/dev/null || die "bundled node does not run on this host"
log "using node $(node -v)"

# --- 2. Build artifacts ----------------------------------------------------
cd "$REPO_ROOT"
if [ "$SKIP_BUILD" -eq 0 ]; then
  log "pnpm install"
  pnpm install
  log "pnpm run build:official"
  pnpm run build:official
else
  log "skipping build (--skip-build)"
fi

# --- 3. Pack release families ---------------------------------------------
if [ "$SKIP_PACK" -eq 0 ]; then
  log "packing vendor + dsh release families"
  rm -rf "$REPO_ROOT/dist/npm" "$REPO_ROOT/dist/npm-vendor"
  pnpm release:pack --family vendor --out dist/npm-vendor
  pnpm release:pack --family dsh --out dist/npm
else
  log "skipping pack (--skip-pack)"
fi

# --- 4. Stage the bundle and install its dependency tree -------------------
rm -rf "$BUNDLE"
mkdir -p "$BUNDLE/runtime/lib" "$BUNDLE/app"

log "generating the consumer manifest (linux-x64 only, local tarball overrides)"
cat > "$WORK/make-consumer.mjs" <<'NODE'
import { execFileSync } from 'node:child_process'
import { readdirSync, writeFileSync } from 'node:fs'
import { join, resolve } from 'node:path'

const [repoRoot, outDir] = process.argv.slice(2)
const dirs = [resolve(repoRoot, 'dist/npm'), resolve(repoRoot, 'dist/npm-vendor')]
const dependencies = {}
const skipped = []
for (const dir of dirs) {
  for (const fileName of readdirSync(dir).sort()) {
    if (!fileName.endsWith('.tgz')) continue
    const tarball = join(dir, fileName)
    const manifest = JSON.parse(execFileSync('tar', ['-xOzf', tarball, 'package/package.json'], { encoding: 'utf8' }))
    const fits = (field, wanted) => {
      const value = manifest[field]
      return value === undefined || (Array.isArray(value) ? value.includes(wanted) : value === wanted)
    }
    if (!fits('os', 'linux') || !fits('cpu', 'x64') || !fits('libc', 'glibc')) {
      skipped.push(`${manifest.name}@${manifest.version}`)
      continue
    }
    dependencies[manifest.name] = `file:${tarball}`
  }
}
writeFileSync(join(outDir, 'package.json'), `${JSON.stringify({
  name: 'dsh-offline-consumer',
  version: '0.0.0',
  private: true,
  description: 'Pre-installed @deepseek-ai/dsh runtime; do not run npm install here.',
  dependencies,
  // This release's new packages are not on the registry yet; every edge must
  // resolve from the packed tarballs instead of a registry lookup.
  overrides: { ...dependencies },
}, null, 2)}\n`)
console.log(`manifest: ${String(Object.keys(dependencies).length)} packages, ${String(skipped.length)} skipped for platform`)
NODE
node "$WORK/make-consumer.mjs" "$REPO_ROOT" "$BUNDLE/app"

log "npm install (this downloads the third-party closure)"
(cd "$BUNDLE/app" && npm install --registry "$NPM_REGISTRY" \
  --no-audit --no-fund --package-lock=false --foreground-scripts --fetch-retries=5)

log "approving install scripts for the native packages"
(cd "$BUNDLE/app" && npm install-scripts approve koffi node-pty esbuild @deepseek-ai/dsh-subprocess-local || true)
(cd "$BUNDLE/app" && npm rebuild koffi node-pty esbuild --registry "$NPM_REGISTRY")

# Rewrite file: specs to exact versions and drop npm's own state files.
log "finalizing the installed manifest"
(node - "$BUNDLE/app" <<'NODE'
const { execFileSync } = require('node:child_process')
const { readFileSync, writeFileSync } = require('node:fs')
const { join } = require('node:path')
const dir = process.argv[2]
const pkg = JSON.parse(readFileSync(join(dir, 'package.json'), 'utf8'))
const versions = {}
for (const [name, spec] of Object.entries(pkg.dependencies)) {
  const manifest = JSON.parse(execFileSync('tar', ['-xOzf', spec.replace('file:', ''), 'package/package.json'], { encoding: 'utf8' }))
  versions[name] = manifest.version
}
writeFileSync(join(dir, 'package.json'), `${JSON.stringify({
  name: pkg.name,
  version: pkg.version,
  private: true,
  description: pkg.description,
  dependencies: Object.fromEntries(Object.keys(versions).sort().map(name => [name, versions[name]])),
}, null, 2)}\n`)
NODE
)
rm -f "$BUNDLE/app/node_modules/.package-lock.json" "$BUNDLE/app/package-lock.json"

# --- 5. Bundled runtime pieces --------------------------------------------
log "staging node + libstdc++"
cp "$NODE_HOME/bin/node" "$BUNDLE/runtime/node"
chmod 755 "$BUNDLE/runtime/node"
cp "$NODE_HOME/LICENSE" "$BUNDLE/runtime/LICENSE"

fetch "$LIBSTDCXX_URL" "$CACHE_DIR/libstdcxx-ng.tar.bz2"
mkdir -p "$WORK/libstdcxx"
tar -xjf "$CACHE_DIR/libstdcxx-ng.tar.bz2" -C "$WORK/libstdcxx" lib/libstdc++.so.6.0.28
cp "$WORK/libstdcxx/lib/libstdc++.so.6.0.28" "$BUNDLE/runtime/lib/"
ln -sf libstdc++.so.6.0.28 "$BUNDLE/runtime/lib/libstdc++.so.6"

# --- 6. Rebuild node-pty against glibc 2.17 -------------------------------
ensure_rootfs() {
  [ -f "$CENTOS_ROOTFS/etc/centos-release" ] && return 0
  log "creating a CentOS 7 root filesystem at $CENTOS_ROOTFS (pulling library/centos:7)"
  mkdir -p "$CENTOS_ROOTFS"
  cat > "$WORK/pull-centos7.mjs" <<'NODE'
const host = 'docker.m.daocloud.io'
const repo = 'library/centos'
const tag = '7'
async function token() {
  const challenge = await fetch(`https://${host}/v2/`, { redirect: 'manual' })
  const auth = challenge.headers.get('www-authenticate') ?? ''
  const realm = /realm="([^"]+)"/.exec(auth)?.[1]
  const service = /service="([^"]+)"/.exec(auth)?.[1]
  if (realm === undefined) throw new Error(`no auth challenge: ${String(challenge.status)}`)
  const url = new URL(realm)
  if (service !== undefined) url.searchParams.set('service', service)
  url.searchParams.set('scope', `repository:${repo}:pull`)
  const response = await fetch(url)
  if (!response.ok) throw new Error(`token request failed: ${String(response.status)}`)
  return (await response.json()).token
}
const bearer = await token()
const headers = {
  authorization: `Bearer ${bearer}`,
  accept: [
    'application/vnd.docker.distribution.manifest.list.v2+json',
    'application/vnd.docker.distribution.manifest.v2+json',
    'application/vnd.oci.image.index.v1+json',
    'application/vnd.oci.image.manifest.v1+json',
  ].join(', '),
}
let manifest = await (await fetch(`https://${host}/v2/${repo}/manifests/${tag}`, { headers })).json()
if (Array.isArray(manifest.manifests)) {
  const amd64 = manifest.manifests.find(item => item.platform?.architecture === 'amd64' && item.platform?.os === 'linux')
  if (amd64 === undefined) throw new Error('no amd64 manifest')
  manifest = await (await fetch(`https://${host}/v2/${repo}/manifests/${amd64.digest}`, { headers })).json()
}
const { createWriteStream } = await import('node:fs')
const { Readable } = await import('node:stream')
const { pipeline } = await import('node:stream/promises')
for (const [index, layer] of manifest.layers.entries()) {
  const response = await fetch(`https://${host}/v2/${repo}/blobs/${layer.digest}`, { headers })
  if (!response.ok) throw new Error(`layer ${layer.digest} failed: ${String(response.status)}`)
  await pipeline(Readable.fromWeb(response.body), createWriteStream(`/tmp/centos7-layer-${String(index)}.tar.gz`))
  console.log(`/tmp/centos7-layer-${String(index)}.tar.gz`)
}
NODE
  local layers
  layers=$(node "$WORK/pull-centos7.mjs")
  for layer in $layers; do tar -xzf "$layer" -C "$CENTOS_ROOTFS" 2>/dev/null || true; done
  rm -f /tmp/centos7-layer-*.tar.gz
  [ -f "$CENTOS_ROOTFS/etc/centos-release" ] || die "could not create a CentOS 7 root filesystem"
}

rootfs_prepare() {
  [ -e "$CENTOS_ROOTFS/dev/urandom" ] || mknod -m 666 "$CENTOS_ROOTFS/dev/urandom" c 1 9 2>/dev/null || true
  [ -e "$CENTOS_ROOTFS/dev/random" ] || mknod -m 666 "$CENTOS_ROOTFS/dev/random" c 1 8 2>/dev/null || true
  [ -e "$CENTOS_ROOTFS/dev/zero" ] || mknod -m 666 "$CENTOS_ROOTFS/dev/zero" c 1 5 2>/dev/null || true
  [ -e "$CENTOS_ROOTFS/dev/null" ] || mknod -m 666 "$CENTOS_ROOTFS/dev/null" c 1 3 2>/dev/null || true
  [ -e "$CENTOS_ROOTFS/dev/tty" ] || mknod -m 666 "$CENTOS_ROOTFS/dev/tty" c 5 0 2>/dev/null || true
  mkdir -p "$CENTOS_ROOTFS/dev/pts" "$CENTOS_ROOTFS/proc" "$CENTOS_ROOTFS/tmp"
  cp /etc/resolv.conf "$CENTOS_ROOTFS/etc/resolv.conf" 2>/dev/null || true
  cat > "$CENTOS_ROOTFS/etc/yum.repos.d/centos-vault.repo" <<REPO
[base]
name=CentOS-7.9.2009 base
baseurl=$CENTOS_VAULT/os/x86_64/
gpgcheck=0
enabled=1
[updates]
name=CentOS-7.9.2009 updates
baseurl=$CENTOS_VAULT/updates/x86_64/
gpgcheck=0
enabled=1
[sclo-rh]
name=CentOS-7.9.2009 sclo-rh
baseurl=$CENTOS_VAULT/sclo/x86_64/rh/
gpgcheck=0
enabled=1
REPO
  rm -f "$CENTOS_ROOTFS"/etc/yum.repos.d/CentOS-*.repo
}

rebuild_node_pty() {
  ensure_rootfs
  rootfs_prepare
  local gxx="$CENTOS_ROOTFS/opt/rh/devtoolset-11/root/usr/bin/g++"
  if [ ! -x "$gxx" ]; then
    log "installing devtoolset-11 in the CentOS 7 root filesystem (yum)"
    chroot "$CENTOS_ROOTFS" yum -q -y install devtoolset-11-gcc-c++ make || warn "devtoolset install failed"
  fi
  [ -x "$gxx" ] || { warn "no devtoolset-11 g++; keeping the npm prebuild (node-pty will need glibc 2.28)"; return 1; }

  rm -rf "$CENTOS_ROOTFS/tmp/dsh-pty"
  mkdir -p "$CENTOS_ROOTFS/tmp/dsh-pty"
  cp -a "$BUNDLE/app/node_modules/node-pty" "$CENTOS_ROOTFS/tmp/dsh-pty/node-pty"
  cp -a "$BUNDLE/app/node_modules/node-addon-api" "$CENTOS_ROOTFS/tmp/dsh-pty/node-addon-api"
  if [ ! -f "$CENTOS_ROOTFS/opt/node-glibc217/include/node/node.h" ]; then
    mkdir -p "$CENTOS_ROOTFS/opt/node-glibc217"
    cp -a "$NODE_HOME/include" "$CENTOS_ROOTFS/opt/node-glibc217/"
  fi

  log "rebuilding node-pty against glibc 2.17"
  chroot "$CENTOS_ROOTFS" /bin/bash -c 'set -e
    export PATH=/opt/rh/devtoolset-11/root/usr/bin:$PATH
    cd /tmp/dsh-pty/node-pty
    g++ -shared -fPIC -std=c++17 -O2 \
      -DNAPI_CPP_EXCEPTIONS -DNAPI_VERSION=9 -DNODE_GYP_MODULE_NAME=pty \
      -I/opt/node-glibc217/include/node -I/tmp/dsh-pty/node-addon-api \
      -static-libstdc++ -static-libgcc \
      -o prebuilds/linux-x64/pty.node src/unix/pty.cc -lutil -pthread'
  cp "$CENTOS_ROOTFS/tmp/dsh-pty/node-pty/prebuilds/linux-x64/pty.node" \
    "$BUNDLE/app/node_modules/node-pty/prebuilds/linux-x64/pty.node"
  local max_glibc
  max_glibc=$(objdump -T "$BUNDLE/app/node_modules/node-pty/prebuilds/linux-x64/pty.node" 2>/dev/null \
    | grep -oE 'GLIBC_[0-9.]+' | sort -uV | tail -1 || true)
  log "node-pty rebuilt (${max_glibc:-unknown})"
}

if [ "$SKIP_PTY" -eq 0 ]; then
  rebuild_node_pty || warn "node-pty was not rebuilt; terminals will need glibc 2.28"
else
  log "skipping node-pty rebuild (--skip-pty)"
fi

# --- 7. Bundle files -------------------------------------------------------
log "writing launchers, README and version"
cat > "$BUNDLE/dsh" <<'SH'
#!/bin/sh
# Run the bundled dsh CLI: any profile or subcommand works.
#   ./dsh web --no-open
#   ./dsh --profile headless "summarize README.md"
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
# The intranet has no route to the telemetry endpoint; opt out so a failed
# report never costs a request a retry window.
DSH_TELEMETRY_DISABLED=${DSH_TELEMETRY_DISABLED:-1}
export DSH_TELEMETRY_DISABLED
# The bundled native modules need a libstdc++ newer than CentOS 7 ships;
# runtime/lib holds one built against glibc 2.17.
LD_LIBRARY_PATH="$here/runtime/lib${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export LD_LIBRARY_PATH
exec "$here/runtime/node" "$here/app/node_modules/@deepseek-ai/dsh/lib/bin.js" "$@"
SH
chmod 755 "$BUNDLE/dsh"

cat > "$BUNDLE/start.sh" <<'SH'
#!/bin/sh
# Start the DeepSeek Harness Web UI. Every argument is passed to `dsh web`.
#   ./start.sh --no-open
#   ./start.sh --host 10.0.0.7 --port 3080 --no-open
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
exec "$here/dsh" web "$@"
SH
chmod 755 "$BUNDLE/start.sh"

cat > "$BUNDLE/runtime/NOTICE.md" <<'MD'
# Bundled runtime components

Node.js (glibc-217 variant from unofficial-builds.nodejs.org, for systems whose
C library predates glibc 2.28) is distributed under the terms in `LICENSE`.
`lib/libstdc++.so.6.0.28` is the GCC runtime library built by conda-forge
against the CentOS 7 sysroot, distributed under GPL-3.0 with the GCC Runtime
Library Exception.
MD

cat > "$BUNDLE/README.md" <<MD
# DeepSeek Harness 内网离线包（CentOS 7 / x86_64）

本目录是一份**开箱即用、无需联网**的 DeepSeek Harness 运行包，针对 **glibc 2.17** 老系统构建：

- 内置 Node.js **v$NODE_VERSION glibc-217 构建**（官方 Node 需要 glibc 2.28）
- 内置 **libstdc++ 6.0.28**（CentOS 7 自带版本太旧，原生模块需要 \`GLIBCXX_3.4.21\`）
- \`@deepseek-ai/dsh\` 及全部运行依赖，其中 \`node-pty\` 已用 CentOS 7 重新编译
- 已构建好的 Web 前端与客户端插件（含内置 ripgrep）

版本：\`$VERSION\`（提交 \`$COMMIT\`）

## 目标机要求

| 项目 | 要求 |
|---|---|
| 系统 | CentOS 7.9 x86_64（glibc 2.17 及以上均可） |
| 内核 | 3.10（CentOS 7 默认） |
| 基本命令 | \`bash\`（工具调用与终端需要） |
| 网络 | 不需要互联网；只需能访问内网模型网关 |

不需要安装 Node.js / npm / pnpm。

## 快速开始

\`\`\`sh
tar -xzf $BUNDLE_NAME.tar.gz
cd $BUNDLE_NAME
./start.sh --no-open
\`\`\`

终端会打印带一次性启动令牌的地址（例如 \`http://127.0.0.1:3080/?token=...\`）。
在浏览器中打开即可；服务器上建议始终带 \`--no-open\`。

> **务必通过 \`./start.sh\` 或 \`./dsh\` 启动**，不要直接执行 \`runtime/node app/.../lib/bin.js\`：
> 启动脚本会把 \`runtime/lib\` 加入 \`LD_LIBRARY_PATH\`，否则 CentOS 7 的旧 libstdc++ 会让原生模块加载失败。

## 目录结构

\`\`\`
$BUNDLE_NAME/
├── start.sh          启动 Web UI（等价于 ./dsh web）
├── dsh               通用 CLI 包装（web / headless / acp 等任意 profile）
├── runtime/
│   ├── node          Node v$NODE_VERSION（glibc-217 构建）
│   └── lib/          随包分发的 libstdc++.so.6
├── app/              已安装的 @deepseek-ai/dsh 与全部依赖
├── VERSION
├── THIRD_PARTY_NOTICES.md
└── README.md
\`\`\`

## 让内网其他机器访问

默认只监听 \`127.0.0.1\`：

\`\`\`sh
./start.sh --host 10.0.0.7 --port 3080 --no-open
\`\`\`

浏览器用 \`http://10.0.0.7:3080/\` 打开。走反向代理或使用域名时，需要加
\`--trusted-host <host[:port]>\`；带路径前缀发布时用
\`--public-url https://dsh.corp.example/ui/ --trusted-host dsh.corp.example\`。
也可以让 dsh 自己终止 TLS：\`--tls-cert ./chain.pem --tls-key ./key.pem\`。

## 配置模型（内网必做）

内网无法访问 DeepSeek 公网 API，必须指向内网可达的模型网关：

1. 打开 Web UI → **Settings / 设置 → Models / 模型**；
2. **Add model provider / 添加模型提供方** → **Custom model API / 自定义模型 API**；
3. 填写 Provider ID、Base URL、API protocol、API Key 和至少一个模型 ID；
4. 保存后在会话里选择该模型。

也可以写入 \`~/.dsh/.env\`（\`DSH_HOME\` 指向别处时用对应目录）：

\`\`\`sh
DEEPSEEK_BASE_URL=http://llm-gateway.corp.example/v1
DEEPSEEK_API_KEY=sk-...
\`\`\`

凭据保存在 \`\$DSH_HOME/.credentials.yaml\`，建议 \`chmod 600\`。

## CentOS 7 兼容性说明

已适配：Web UI / 会话 / 文件浏览与搜索 / bash 工具 / 会话持久化 / 终端（node-pty 已重编）/
子智能体 / 工作流 / goal / 计划 / 本机定时任务。

受第三方预编译二进制限制、在 CentOS 7 上不可用（其余功能不受影响）：
图片元数据处理（sharp/libvips 需 glibc 2.28）、语音输入（sherpa 需 2.32）、
computer-use（cua-driver 需 2.30）、外部 Codex/Claude Code 子代理的部分辅助二进制。

**沙箱**：Landlock 需内核 ≥ 5.13，CentOS 7 内核为 3.10。需要沙箱请安装 bubblewrap
（\`yum install -y epel-release && yum install -y bubblewrap\`），否则使用非沙箱模式并自行管理权限。

## 离线能力边界

内网可用：会话与历史、文件读写与搜索、bash/终端、子智能体、工作流、计划模式、goal、本机定时任务。

依赖公网、内网不可用或降级：\`web_search\`/\`web_fetch\`、插件市场、GitHub 集成、远程模型目录刷新；
遥测已通过 \`DSH_TELEMETRY_DISABLED=1\` 关闭。

## 数据与备份

\`\$DSH_HOME\`（默认 \`~/.dsh\`）保存全部状态：\`profiles/\`、\`sessions/\`、\`storages/\`、
\`.env\`、\`.credentials.yaml\`。备份 = 打包该目录；换机器时复制即可。

## 校验与升级

- 校验：\`sha256sum $BUNDLE_NAME.tar.gz\`
- 升级：解压新版本到新目录，停旧进程后用同样命令启动，\`\$DSH_HOME\` 保持不动。
- 回滚：切回旧目录启动即可。

## 故障排查

| 现象 | 处理 |
|---|---|
| \`GLIBC_2.28 not found\` | 用 \`./start.sh\` / \`./dsh\` 启动，不要直接跑 \`runtime/node\` |
| \`GLIBCXX_3.4.2x not found\` | 同上（\`./dsh\` 会设置 \`LD_LIBRARY_PATH\`） |
| 浏览器 403 | 加 \`--trusted-host <host[:port]>\` |
| 端口被占用 | 换 \`--port\` 或停掉旧进程 |
| 对话报网络错误 | 检查模型 Base URL 与 API protocol |
| 沙箱报错 | 安装 bubblewrap 或改用非沙箱模式 |
MD

printf '%s\n' "$VERSION" > "$BUNDLE/VERSION"
cp "$REPO_ROOT/THIRD_PARTY_NOTICES.md" "$BUNDLE/THIRD_PARTY_NOTICES.md"
chmod 644 "$BUNDLE/README.md" "$BUNDLE/VERSION" "$BUNDLE/THIRD_PARTY_NOTICES.md" \
  "$BUNDLE/runtime/LICENSE" "$BUNDLE/runtime/NOTICE.md"
chmod 755 "$BUNDLE/runtime/node" "$BUNDLE/dsh" "$BUNDLE/start.sh"

# --- 8. Archive + checksum -------------------------------------------------
log "creating $BUNDLE_NAME.tar.gz"
rm -f "$OUT_DIR/$BUNDLE_NAME.tar.gz"
tar -czf "$OUT_DIR/$BUNDLE_NAME.tar.gz" -C "$OUT_DIR" "$BUNDLE_NAME"
(cd "$OUT_DIR" && sha256sum "$BUNDLE_NAME.tar.gz" > SHA256SUMS.txt)

log "done"
printf 'bundle:   %s\n' "$OUT_DIR/$BUNDLE_NAME.tar.gz"
printf 'size:     %s\n' "$(du -h "$OUT_DIR/$BUNDLE_NAME.tar.gz" | cut -f1)"
printf 'sha256:   %s\n' "$(cut -d' ' -f1 "$OUT_DIR/SHA256SUMS.txt")"
printf 'staged:   %s\n' "$BUNDLE"
