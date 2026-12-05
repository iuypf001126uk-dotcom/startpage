#!/usr/bin/env bash
# =============================================================================
# DSH 远程主机 · 华为云北京 ECS 一次性 bootstrap（幂等，可重复执行）
#
# 目标机：华为云北京 ECS（Ubuntu 24.04，root，systemd，国内直连网络）
# 作用：把本机（VM）上已跑通的电脑端 DSH 远程主机整套搬过去：
#   Node 24 -> pnpm -> @deepseek-ai/dsh 0.2.2-rc.5 -> web profile
#   -> 插件 ds-harness-remote（npm）+ dsh-purge-community 1.7.26（TGZ 校验后装）
#   -> purge diagnose/apply -> systemd 单元 dsh-web.service（127.0.0.1:3080）
#
# 与本机部署的差异（目标机是直连网络，以下本机专用绕行一律不要）：
#   - 不装 dns-patch / connect-fwd，不注入 NODE_OPTIONS / NODE_USE_ENV_PROXY
#   - npm/pnpm 全部走 npmmirror（目标机海外链路慢）
#   - DSH 以 root 运行：DSH_HOME=/root/.dsh，dsh 入口 /usr/local/bin/dsh
#
# 日志：全程带时间戳写入 /root/dsh-bootstrap.log（同时回显 stdout）
# 幂等：已装好且版本对的步骤自动跳过；失败即停并在日志里标明失败步骤。
# =============================================================================
set -Eeuo pipefail

# --------------------------------------------------------------------------
# 常量（版本与本机部署严格一致，见 ~/workspace/dsh-remote/NOTES.md）
# --------------------------------------------------------------------------
NODE_VERSION="24.22.1"                 # 本机同款，满足 dsh 要求 >=24.9.0
DSH_VERSION="0.2.2-rc.5"               # @deepseek-ai/dsh，与手机端官方版本号一致
PNPM_SPEC="pnpm@10"                    # 本机为 pnpm 10.34.9（dsh plugin 依赖 PATH 里有 pnpm）
REMOTE_SPEC="ds-harness-remote@0.6.9"  # 本机实装版本
REGISTRY="https://registry.npmmirror.com"
NODE_MIRROR_PRIMARY="https://npmmirror.com/mirrors/node"
NODE_MIRROR_FALLBACK="https://registry.npmmirror.com/-/binary/node"

# purge 发行包：由 startpage 仓库 assets/dsh-migration/ 分发（jsDelivr）
PURGE_TGZ_URL="https://cdn.jsdelivr.net/gh/iuypf001126uk-dotcom/startpage@main/assets/dsh-migration/dsh-purge-community-1.7.26.tgz"
PURGE_TGZ_SHA256="a72948e4bec4a8428cc64112bbb82e25c7a6007be06f172d55153284ae9f017d"
PURGE_TGZ_FILE="/root/dsh-bootstrap/dsh-purge-community-1.7.26.tgz"

export HOME="/root"
export DSH_HOME="/root/.dsh"
export PATH="/usr/local/bin:/usr/local/sbin:/usr/sbin:/usr/bin:/sbin:/bin"
WORKDIR="/root/dsh-workspace"
PROFILE_DIR="$DSH_HOME/profiles/web"
LOG_FILE="/root/dsh-bootstrap.log"

# --------------------------------------------------------------------------
# 小工具
# --------------------------------------------------------------------------
log() { echo "[$(date '+%F %T')] $*" | tee -a "$LOG_FILE"; }
step() { log "===== $* ====="; }
die() { log "BOOTSTRAP_FAILED: $*"; exit 1; }
trap 'log "BOOTSTRAP_FAILED: 命令在第 ${LINENO} 行失败（exit=$?），已停止"' ERR

# 命令输出同时进日志；pipefail 保证管道里失败能被 set -e 捕获
run() { log "+ $*"; "$@" 2>&1 | tee -a "$LOG_FILE"; }

node_ok() {
  command -v node >/dev/null 2>&1 || return 1
  node -e 'const [a,b]=process.versions.node.split(".").map(Number); process.exit((a>24||(a===24&&b>=9))?0:1)'
}

pkg_in_profile() { # $1=包名；web profile 的 package.json 里已有该依赖则返回 0
  [ -f "$PROFILE_DIR/package.json" ] && grep -q "\"$1\"" "$PROFILE_DIR/package.json"
}

# --------------------------------------------------------------------------
# 0. 前置
# --------------------------------------------------------------------------
[ "$(id -u)" = "0" ] || die "必须以 root 运行"
mkdir -p "$(dirname "$PURGE_TGZ_FILE")" "$WORKDIR" "$DSH_HOME"
step "0. 前置检查"
log "host=$(hostname) os=$(. /etc/os-release; echo "$PRETTY_NAME") arch=$(uname -m)"
command -v curl >/dev/null 2>&1 || die "缺 curl，请先 apt-get install -y curl ca-certificates"
# npm/pnpm 统一走 npmmirror（dsh plugin 内部调 pnpm，靠 ~/.npmrc 读到 registry）
printf 'registry=%s\n' "$REGISTRY" > /root/.npmrc
log "npm registry -> $REGISTRY（/root/.npmrc）"

# --------------------------------------------------------------------------
# 1. Node 24（npmmirror tarball 直下到 /usr/local）
# --------------------------------------------------------------------------
step "1. Node.js $NODE_VERSION"
if node_ok; then
  log "已装 node $(node -v)（>=24.9），跳过"
else
  case "$(uname -m)" in
    x86_64)  NODE_ARCH="x64" ;;
    aarch64) NODE_ARCH="arm64" ;;
    *) die "不支持的架构：$(uname -m)" ;;
  esac
  TARBALL="node-v${NODE_VERSION}-linux-${NODE_ARCH}.tar.gz"
  TMP_TGZ="/tmp/${TARBALL}"
  if ! curl -fL --retry 3 -o "$TMP_TGZ" "${NODE_MIRROR_PRIMARY}/v${NODE_VERSION}/${TARBALL}"; then
    log "主镜像下载失败，试备用镜像路径"
    curl -fL --retry 3 -o "$TMP_TGZ" "${NODE_MIRROR_FALLBACK}/v${NODE_VERSION}/${TARBALL}" \
      || die "Node tarball 下载失败（两个 npmmirror 路径都不通）"
  fi
  tar -xzf "$TMP_TGZ" -C /usr/local --strip-components=1
  rm -f "$TMP_TGZ"
  hash -r
  node_ok || die "Node 装完仍不满足 >=24.9（当前 $(node -v 2>/dev/null || echo 无)）"
  log "node $(node -v)，npm $(npm -v)"
fi

# --------------------------------------------------------------------------
# 2. pnpm（dsh plugin 的前置）
# --------------------------------------------------------------------------
step "2. pnpm"
if command -v pnpm >/dev/null 2>&1; then
  log "已装 pnpm $(pnpm -v)，跳过"
else
  run npm i -g "$PNPM_SPEC" --registry "$REGISTRY"
  hash -r
  command -v pnpm >/dev/null 2>&1 || die "pnpm 安装后仍不在 PATH"
  log "pnpm $(pnpm -v)"
fi

# --------------------------------------------------------------------------
# 3. DSH 本体（全局装到 /usr/local；切勿并发跑两个 npm 写同一 prefix）
# --------------------------------------------------------------------------
step "3. @deepseek-ai/dsh $DSH_VERSION"
if command -v dsh >/dev/null 2>&1 && [ "$(dsh --version 2>/dev/null)" = "$DSH_VERSION" ]; then
  log "已装 dsh $DSH_VERSION，跳过"
else
  run npm i -g "@deepseek-ai/dsh@${DSH_VERSION}" --registry "$REGISTRY"
  hash -r
  [ "$(dsh --version 2>/dev/null)" = "$DSH_VERSION" ] || die "dsh 版本不对：$(dsh --version 2>/dev/null || echo 无)"
  log "dsh $(dsh --version) @ $(command -v dsh)"
fi

# --------------------------------------------------------------------------
# 4. web profile 初始化（plugin add 本身也会在首次使用时初始化，这里先触发一次）
# --------------------------------------------------------------------------
step "4. web profile"
if [ -f "$PROFILE_DIR/package.json" ]; then
  log "profile 已存在，跳过初始化"
else
  dsh --profile web --dump-config >/dev/null 2>&1 || true
  log "已触发 web profile 初始化（若模板未生成，后续 plugin add 会自动初始化）"
fi

# --------------------------------------------------------------------------
# 5. purge 发行 TGZ：下载 + SHA256 校验（校验不过绝不安装）
# --------------------------------------------------------------------------
step "5. dsh-purge-community 1.7.26 TGZ"
if [ -f "$PURGE_TGZ_FILE" ] && echo "$PURGE_TGZ_SHA256  $PURGE_TGZ_FILE" | sha256sum -c - >/dev/null 2>&1; then
  log "本地已有 TGZ 且 SHA256 一致，跳过下载"
else
  case "$PURGE_TGZ_URL" in
    __*__) die "PURGE_TGZ_URL 还是占位符，未填真实 jsDelivr 地址，停" ;;
  esac
  run curl -fL --retry 3 -o "$PURGE_TGZ_FILE" "$PURGE_TGZ_URL"
fi
if echo "$PURGE_TGZ_SHA256  $PURGE_TGZ_FILE" | sha256sum -c - >>"$LOG_FILE" 2>&1; then
  log "SHA256 校验通过：$PURGE_TGZ_SHA256"
else
  die "SHA256 校验失败，拒绝安装这个 TGZ"
fi

# --------------------------------------------------------------------------
# 6. 装插件（顺序与本机一致：先 purge 后 remote）
# --------------------------------------------------------------------------
step "6. 插件安装"
if pkg_in_profile "dsh-purge-community"; then
  log "dsh-purge-community 已在 profile 里，跳过"
else
  run dsh plugin --profile web add "$PURGE_TGZ_FILE"
fi
if pkg_in_profile "ds-harness-remote"; then
  log "ds-harness-remote 已在 profile 里，跳过"
else
  run dsh plugin --profile web add -w "$REMOTE_SPEC"
fi
log "profile bundles 现状："
grep -A8 '"bundles"' "$PROFILE_DIR/package.json" 2>/dev/null | tee -a "$LOG_FILE" || true

# --------------------------------------------------------------------------
# 7. purge 补丁：diagnose -> apply -> diagnose 复查
#    （apply 前的 diagnose 在未打补丁时可能非零，不让它中断；apply 失败则停）
# --------------------------------------------------------------------------
step "7. purge diagnose / apply"
COMMUNITY_JS="$PROFILE_DIR/node_modules/dsh-purge-community/bin/community.js"
[ -f "$COMMUNITY_JS" ] || die "找不到 community.js：$COMMUNITY_JS"
export PURGE_DSH_CLI="/usr/local/bin/dsh"
export DSH_PROFILE="web"
log "+ community.js diagnose（apply 前）"
node "$COMMUNITY_JS" diagnose 2>&1 | tee -a "$LOG_FILE" || log "（apply 前 diagnose 退出码非零，未打补丁时属预期，继续 apply）"
run node "$COMMUNITY_JS" apply
log "+ community.js diagnose（apply 后复查，期望 drifted 0 / missing 0）"
node "$COMMUNITY_JS" diagnose 2>&1 | tee -a "$LOG_FILE" || log "（apply 后 diagnose 退出码非零，请人工看上面输出）"
log "+ community.js status"
node "$COMMUNITY_JS" status 2>&1 | tee -a "$LOG_FILE" || true

# --------------------------------------------------------------------------
# 8. systemd 单元 dsh-web.service（直连网络：无任何代理/dns 绕行环境变量）
# --------------------------------------------------------------------------
step "8. systemd 单元 dsh-web.service"
cat > /etc/systemd/system/dsh-web.service <<'EOF'
[Unit]
Description=DeepSeek Harness Web (profile web, for DSH Go remote)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
WorkingDirectory=/root/dsh-workspace
ExecStart=/usr/local/bin/dsh web --no-open
Restart=always
RestartSec=5
Environment=HOME=/root
Environment=DSH_HOME=/root/.dsh
Environment=PATH=/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin

[Install]
WantedBy=multi-user.target
EOF
systemctl daemon-reload
systemctl enable dsh-web.service >>"$LOG_FILE" 2>&1
systemctl restart dsh-web.service
sleep 8

# --------------------------------------------------------------------------
# 9. 收尾验收打印（COC 轮询时主要看这里和日志尾部）
# --------------------------------------------------------------------------
step "9. 验收"
IS_ACTIVE="$(systemctl is-active dsh-web || true)"
log "systemctl is-active dsh-web -> $IS_ACTIVE"
log "--- journalctl -u dsh-web -n 20 ---"
journalctl -u dsh-web -n 20 --no-pager 2>&1 | tee -a "$LOG_FILE" || true
if [ "$IS_ACTIVE" = "active" ]; then
  log "BOOTSTRAP_DONE"
else
  die "dsh-web 未能 active（当前 $IS_ACTIVE），看上面日志"
fi
