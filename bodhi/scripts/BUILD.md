# 内网离线包的构建说明（CentOS 7 / glibc 2.17）

构建已脚本化：`bodhi/scripts/build_centos7_offline_tar.sh`。

产物（默认输出到 `dist/offline/`）：

- `deepseek-harness-offline-<version>-linux-x64-glibc217.tar.gz`
- `SHA256SUMS.txt`
- 同名解压目录（构建中间产物，可直接用于验证）

当前版本：`0.2.3-alpha.3`（提交 `841f76d3c5`），Node v24.23.0 glibc-217。

## 用法

```sh
# 完整构建（联网构建机，需要 root 以创建 CentOS 7 chroot）
bodhi/scripts/build_centos7_offline_tar.sh

# 复用已完成的构建产物，只重打 tar
bodhi/scripts/build_centos7_offline_tar.sh --skip-build

# 其他选项
--node-version <v>      捆绑的 Node 版本（默认 24.23.0）
--registry <url>        npm 镜像（默认 https://registry.npmmirror.com）
--out <dir>             输出目录（默认 <repo>/dist/offline）
--cache <dir>           下载缓存与 CentOS 7 rootfs（默认 $XDG_CACHE_HOME/dsh-centos7-offline）
--centos-rootfs <dir>   自带 CentOS 7 rootfs，跳过 pull
--skip-pack             复用 dist/npm 与 dist/npm-vendor
--skip-pty              跳过 node-pty 重编（终端在 glibc < 2.28 上不可用）
```

构建机要求：linux x86_64、root、`pnpm`、`curl`、`tar`、`python3`，并能访问
`unofficial-builds.nodejs.org`、`registry.npmmirror.com`、`conda.anaconda.org`、
`docker.m.daocloud.io` 与清华 CentOS vault 镜像。

## 脚本做了什么

1. 下载 Node.js glibc-217 构建（并行分片下载），供构建与随包运行时使用。
2. `pnpm install` + `pnpm run build:official`（official profile、`.dsh-build` 记录）。
3. `pnpm release:pack` 打出 vendor 与 dsh 两个家族的全部 tarball。
4. 生成只含 linux-x64 包的消费端 `package.json`，并用 `overrides` 把每个包指回本地 tarball
   （新版本的部分包还没发布到 registry），`npm install` 后批准并执行 koffi/node-pty/esbuild
   的安装脚本，最后把 `file:` 依赖改写成精确版本。
5. 放入 `runtime/node` 与 conda-forge 的 `libstdc++.so.6.0.28`（`GLIBC_2.6` 兼容）。
6. 拉取 `library/centos:7` 根文件系统，安装 devtoolset-11，重新编译 `node-pty`
   （静态链接 libstdc++，只依赖 `GLIBC_2.14`）。
7. 写入 `dsh` / `start.sh` / README / 许可文件，打包并输出 sha256。

## 验证

```sh
# 真实 CentOS 7.9 用户态（glibc 2.17）
chroot ./c7 /bin/bash -c 'cat /etc/centos-release; /lib64/libc.so.6 | head -1'
chroot ./c7 /bin/bash -c 'cd /opt/dsh && ./runtime/node --version && ./dsh --version'
chroot ./c7 /bin/bash -c 'cd /opt/dsh && ./start.sh --no-open --port 3088'   # 页面 200
```
