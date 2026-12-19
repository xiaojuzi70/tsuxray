#!/usr/bin/env bash
# tsubasa 协议服务端 管理菜单
# https://github.com/xiaojuzi70/tsuxray
set -u

BIN=/usr/local/bin/tsubasa-tun
CONF_DIR=/etc/tsubasa
CONF=$CONF_DIR/config
LOG=/var/log/tsubasa.log
SWAPFILE=/swapfile-tsubasa
PORT=20000
PASSWORD=""
MIGRATED=""
STREAMS=1
PORTS=8
MAXRATE=""
LOOK=""
LOOKSITE=""
HOP=10m
TAILREPAIR=1
FEC=1
OBFS=1
CC=0
IDLE=""
FAKETCP=0
SCRIPT_VERSION=9.3
SCRIPT_URL=https://raw.githubusercontent.com/xiaojuzi70/tsuxray/main/s.sh
# 自更新走 GitHub API (缓存60秒), 不走 raw CDN (缓存300秒, 加时间戳也常拉旧版)
SCRIPT_API_URL="https://api.github.com/repos/xiaojuzi70/tsuxray/contents/s.sh?ref=main"

# ---------- 基础 ----------

die() { echo "错误: $*" >&2; }

# 开关显示: 1=开 其余=关 (菜单/状态不用 1/0)
onoff() { [ "$1" = "1" ] && echo "开" || echo "关"; }
# obfs 有效值: look 开时 obfs 不共用, 有效恒关
obfs_eff() { [ -n "$LOOK" ] && echo "关(look伪装占用,不共用)" || onoff "$OBFS"; }
# hop 显示: off/空=关, 其余为间隔 (默认开 10m, 显式关记 off, 空是旧配置按默认开)
hop_disp() { case "$HOP" in ''|off) echo "关";; *) echo "$HOP";; esac; }

need_root() {
    [ "$(id -u)" = "0" ] || { die "请用 root 运行"; exit 1; }
}

# curl 管道运行时 stdin 是脚本，键盘从 /dev/tty 读
ask() { # ask 提示 默认值 -> REPLY
    local prompt="$1" def="${2:-}"
    if [ -n "$def" ]; then prompt="$prompt [$def]"; fi
    printf '%s: ' "$prompt" > /dev/tty
    IFS= read -r REPLY < /dev/tty || REPLY=""
    [ -n "$REPLY" ] || REPLY="$def"
}

pause() {
    printf '按回车继续...' > /dev/tty
    IFS= read -r _ < /dev/tty || true
}

is_systemd() { [ -d /run/systemd/system ]; }
is_alpine() { [ -f /etc/alpine-release ]; }

load_conf() {
    PORT=20000; PASSWORD=""; MIGRATED=""; STREAMS=1; PORTS=8; MAXRATE=""; LOOK=""; LOOKSITE=""; HOP=10m; TAILREPAIR=1; FEC=1; OBFS=1; CC=0; IDLE=""; FAKETCP=0
    if [ -f "$CONF" ]; then
        # shellcheck disable=SC1090
        . "$CONF"
        # hop 默认开: 旧配置空值按默认 10m; 显式关存 off, 不会被重新打开
        [ -z "$HOP" ] && HOP=10m
    fi
}

save_conf() {
    mkdir -p "$CONF_DIR"
    printf 'PORT=%s\nPASSWORD=%q\nSTREAMS=%s\nPORTS=%s\nMAXRATE=%q\nLOOK=%q\nLOOKSITE=%q\nHOP=%q\nTAILREPAIR=%s\nFEC=%s\nOBFS=%s\nCC=%s\nIDLE=%q\nFAKETCP=%s\n' "$PORT" "$PASSWORD" "$STREAMS" "$PORTS" "$MAXRATE" "$LOOK" "$LOOKSITE" "$HOP" "$TAILREPAIR" "$FEC" "$OBFS" "$CC" "$IDLE" "$FAKETCP" > "$CONF"
    [ -n "$MIGRATED" ] && printf 'MIGRATED=%s\n' "$MIGRATED" >> "$CONF"
    chmod 600 "$CONF"
}

installed() { [ -x "$BIN" ] && [ -f "$CONF" ]; }

# 旧版手动安装：无新配置，但旧服务文件里有密码/端口。解析到密码才算可迁移。
# extract_legacy [文件...] -> LEGACY_PASSWORD / LEGACY_PORT，成功返回 0
extract_legacy() {
    LEGACY_PASSWORD=""; LEGACY_PORT=""
    local files=("$@") f pw port
    [ "${#files[@]}" -gt 0 ] || files=(/etc/init.d/tsubasa /etc/systemd/system/tsubasa.service)
    for f in "${files[@]}"; do
        [ -f "$f" ] || continue
        pw=$(sed -n 's/.*TSUBASA_PASSWORD="\([^"]*\)".*/\1/p' "$f" | head -n1)
        [ -n "$pw" ] || pw=$(sed -n "s/.*TSUBASA_PASSWORD='\([^']*\)'.*/\1/p" "$f" | head -n1)
        [ -n "$pw" ] || pw=$(sed -n 's/.*TSUBASA_PASSWORD=\([^[:space:]"]*\).*/\1/p' "$f" | head -n1)
        [ -n "$pw" ] || continue
        port=$(grep -oE '(^|[[:space:]])-listen[= ][^[:space:]"]+' "$f" | head -n1 | grep -oE '[0-9]+$')
        LEGACY_PASSWORD="$pw"
        LEGACY_PORT="${port:-20000}"
        return 0
    done
    return 1
}

legacy_installed() { [ ! -f "$CONF" ] && extract_legacy; }

public_ip() {
    local ip=""
    for u in https://api.ipify.org https://ifconfig.me/ip https://ip.sb; do
        ip=$(curl -4 -fsS --max-time 4 "$u" 2>/dev/null | tr -d '[:space:]')
        case "$ip" in *.*.*.*) echo "$ip"; return;; esac
    done
    ip=$(ip -4 -o addr show scope global 2>/dev/null | awk '{print $4}' | cut -d/ -f1 | head -n1)
    echo "${ip:-你的服务器IP}"
}

urlencode() {
    local s="$1" out="" c i
    for i in $(seq 1 ${#s}); do
        c=$(printf '%s' "$s" | cut -c"$i")
        case "$c" in
            [a-zA-Z0-9._~-]) out="$out$c";;
            *) out="$out$(printf '%%%02X' "'$c")";;
        esac
    done
    printf '%s' "$out"
}

show_link() {
    load_conf
    local ip; ip=$(public_ip)
    echo "导入链接（复制到 TsuXray 节点页粘贴导入）:"
    local adv="" link
    [ -n "$HOP" ] && [ "$HOP" != "off" ] && adv="\"hop\":\"$HOP\""
    if [ -n "$LOOK" ]; then
        [ -n "$adv" ] && adv="$adv,"
        adv="$adv\"look\":\"$LOOK\",\"look-name\":\"${LOOKSITE%:*} \""
        adv=${adv// /}
    fi
    local obfs_link=$OBFS; [ -n "$LOOK" ] && obfs_link=0
    link="tsubasa://$ip:$PORT?password=$(urlencode "$PASSWORD")&fec=$FEC&obfs=$obfs_link&cc=$CC&streams=$STREAMS&transport=auto"
    [ -n "$adv" ] && link="$link&adv=$(urlencode "{$adv}")"
    echo "$link#tsubasa"
    if [ "$PORTS" -gt 1 ] 2>/dev/null; then
        echo "安全组放行 UDP $PORT-$((PORT+PORTS-1)) + TCP $PORT (多端口 $PORTS 个, 客户端自动试流)"
    else
        echo "安全组放行 UDP + TCP $PORT"
    fi
}

gen_password() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -base64 24 | tr -d '/+=' | cut -c1-32
    else
        head -c 48 /dev/urandom | od -An -tx1 | tr -d ' \n' | cut -c1-32
    fi
}

mem_mb() { awk '/MemTotal/{print int($2/1024)}' /proc/meminfo; }

# ---------- 安装 ----------

install_deps() {
    if is_alpine; then
        command -v ip >/dev/null 2>&1 && command -v iptables >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 && command -v tar >/dev/null 2>&1 && return
        apk add --no-cache curl tar iproute2 iptables
    elif command -v apt-get >/dev/null 2>&1; then
        command -v ip >/dev/null 2>&1 && command -v iptables >/dev/null 2>&1 && command -v curl >/dev/null 2>&1 && return
        apt-get update -qq && apt-get install -y -qq curl tar iproute2 iptables ca-certificates
    fi
}

download_bin() {
    local arch tag url tmp
    case "$(uname -m)" in
        x86_64|amd64) arch=amd64;;
        aarch64|arm64) arch=arm64;;
        *) die "不支持的架构 $(uname -m)"; return 1;;
    esac
    # 固定版本, 拉本仓库镜像, 不追上游最新 (保稳定)
    tag=tsubasa-v1.0.0-rc.3
    local ver=1.0.0-rc.3 sha
    case "$arch" in
        amd64) sha=805d67fd1a2d832a178c669beaa55552ecd74b44766cb70e099fe1c8d581507c;;
        arm64) sha=5830bc3b0133cf6a37af5fc59203ecd662f327bcab0ce3ed045e2187023a0565;;
    esac
    echo "下载 tsubasa $ver (linux-$arch, 本仓库固定版)..."
    url="https://github.com/xiaojuzi70/tsuxray/releases/download/$tag/tsubasa-$ver-linux-$arch.tar.gz"
    tmp=$(mktemp -d)
    if ! curl -fSL --max-time 120 -o "$tmp/t.tar.gz" "$url" || [ ! -s "$tmp/t.tar.gz" ]; then
        die "下载失败: $url"; rm -rf "$tmp"; return 1
    fi
    echo "$sha  $tmp/t.tar.gz" | sha256sum -c - >/dev/null 2>&1 || { die "SHA256 校验失败"; rm -rf "$tmp"; return 1; }
    tar -xzf "$tmp/t.tar.gz" -C "$tmp" || { die "解压失败"; rm -rf "$tmp"; return 1; }
    local found
    found=$(find "$tmp" -name tsubasa-tun -type f | head -n1)
    [ -n "$found" ] && [ -s "$found" ] || { die "包里没有 tsubasa-tun"; rm -rf "$tmp"; return 1; }
    install -m 755 "$found" "$BIN"
    rm -rf "$tmp"
    echo "二进制已装到 $BIN"
}

setup_swap() {
    local total
    total=$(awk '/SwapTotal/{print $2}' /proc/meminfo)
    [ "${total:-0}" -gt 0 ] && return
    [ -f "$SWAPFILE" ] && return
    echo "无 swap，建 256MB swapfile 兜底..."
    if dd if=/dev/zero of="$SWAPFILE" bs=1M count=256 status=none 2>/dev/null \
        && chmod 600 "$SWAPFILE" && mkswap "$SWAPFILE" >/dev/null 2>&1 \
        && swapon "$SWAPFILE" 2>/dev/null; then
        grep -q "$SWAPFILE" /etc/fstab 2>/dev/null || echo "$SWAPFILE none swap sw 0 0" >> /etc/fstab
        echo "swap 已启用"
    else
        echo "swap 创建失败，继续（不影响安装）"
        rm -f "$SWAPFILE"
    fi
}

enable_bbr() {
    local cur
    cur=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null)
    [ "$cur" = "bbr" ] && { echo "BBR 已开启"; return; }
    grep -q 'tcp_congestion_control' /etc/sysctl.conf 2>/dev/null \
        || printf 'net.core.default_qdisc=fq\nnet.ipv4.tcp_congestion_control=bbr\n' >> /etc/sysctl.conf
    sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1
    if sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1; then
        echo "BBR 已开启"
    else
        echo "BBR 开启失败（内核可能不支持），不影响 UDP 隧道"
    fi
}

write_service() {
    load_conf
    local listen=":$PORT"
    [ "$PORTS" -gt 1 ] 2>/dev/null && listen=":$PORT-$((PORT+PORTS-1))"
    local args="-mode server -listen $listen -tun-addr 10.9.0.1/24 -gateway"
    [ "$FAKETCP" = "1" ] && args="$args -transport faketcp" || args="$args -tcp-listen :$PORT"
    [ "$FEC" = "1" ] && args="$args -fec"
    if [ -n "$LOOK" ]; then
        args="$args -look $LOOK"
        [ -n "$LOOKSITE" ] && args="$args -look-site $LOOKSITE"
    elif [ "$OBFS" = "1" ]; then
        args="$args -obfs"
    fi
    [ "$CC" = "1" ] && args="$args -cc"
    [ "$STREAMS" = "1" ] && args="$args -streams"
    [ "$TAILREPAIR" = "0" ] && args="$args -tail-repair=false"
    [ -n "$MAXRATE" ] && args="$args -max-rate $MAXRATE"
    [ -n "$IDLE" ] && args="$args -idle $IDLE"
    # 旧版密码可能含特殊字符，进双引号前转义
    local pw_esc=${PASSWORD//\\/\\\\}; pw_esc=${pw_esc//\"/\\\"}; pw_esc=${pw_esc//\$/\\$}; pw_esc=${pw_esc//\`/\\\`}
    local memlimit=""
    [ "$(mem_mb)" -lt 256 ] && memlimit=1
    if is_systemd; then
        {
            echo "[Unit]"
            echo "Description=tsubasa"
            echo "After=network.target"
            echo "[Service]"
            echo "Environment=\"TSUBASA_PASSWORD=$pw_esc\""
            [ -n "$memlimit" ] && echo "Environment=GOMEMLIMIT=90MiB" && echo "Environment=GOGC=50"
            echo "ExecStart=$BIN $args"
            echo "Restart=always"
            echo "[Install]"
            echo "WantedBy=multi-user.target"
        } > /etc/systemd/system/tsubasa.service
        chmod 600 /etc/systemd/system/tsubasa.service
        systemctl daemon-reload
        systemctl enable tsubasa >/dev/null 2>&1
    elif is_alpine; then
        # 旧版 command_background 迁移：先停旧服务再换 supervise 托管
        [ -f /etc/init.d/tsubasa ] && rc-service tsubasa stop >/dev/null 2>&1
        {
            echo '#!/sbin/openrc-run'
            echo 'supervisor="supervise-daemon"'
            echo "command=\"$BIN\""
            echo "command_args=\"$args\""
            echo 'respawn_delay=5'
            echo 'respawn_max=0'
            echo 'pidfile="/run/tsubasa.pid"'
            echo "output_log=\"$LOG\""
            echo "error_log=\"$LOG\""
            echo "export TSUBASA_PASSWORD=\"$pw_esc\""
            [ -n "$memlimit" ] && echo 'export GOMEMLIMIT=90MiB GOGC=50'
        } > /etc/init.d/tsubasa
        chmod 700 /etc/init.d/tsubasa
        rc-update add tsubasa default >/dev/null 2>&1
    else
        die "只支持 systemd 或 Alpine OpenRC"
        return 1
    fi
}

svc() { # svc start|stop|restart|status
    if is_systemd; then
        systemctl "$1" tsubasa
    elif is_alpine; then
        rc-service tsubasa "$1"
    fi
}

tun_pid() { # 主进程 pid（busybox pgrep -x 查不到，改全命令行锚定匹配，排除 supervise-daemon 行）
    local pid
    pid=$(pgrep -f '^/usr/local/bin/tsubasa-tun -mode' 2>/dev/null | head -n1)
    [ -z "$pid" ] && pid=$(pidof tsubasa-tun 2>/dev/null | awk '{print $1}')
    echo "$pid"
}

svc_running() { # 优先问服务管理器，兜底查进程
    if is_systemd; then
        systemctl is-active --quiet tsubasa 2>/dev/null && return 0
    elif is_alpine; then
        rc-service tsubasa status >/dev/null 2>&1 && return 0
    fi
    [ -n "$(tun_pid)" ]
}

bin_version() { "$BIN" -version 2>/dev/null | head -n1; }

# 旧版 (rc2.5 及以前/旧手动安装) 迁移提示: 默认新功能全开 (多端口8等)
do_migrate_prompt() {
    local ver; ver=$(bin_version)
    case "$ver" in *rc.3*) return 0;; esac
    echo "检测到旧版服务端: ${ver:-未知版本/旧手动安装}"
    echo "rc3 新功能: streams 条带修复、多端口(默认8)、max-rate、look QUIC伪装、hop(默认10m)、tail-repair"
    echo "注意: 新 streams 须 App 核心同为 rc3; 旧 App 连 rc3 服务端自动退包模式不断连。"
    echo "多端口默认8: 安全组须放行 UDP $PORT-$((PORT+7)) + TCP $PORT, 不放行则只有首端口可用。"
    ask "是否从旧版迁移至 rc3 并启用新功能? (Y/n)" "Y"
    case "$REPLY" in n|N) echo "已取消迁移, 保持旧版"; return 1;; esac
    PORTS=8
    echo "迁移至 rc3, 新功能默认启用 (菜单 [3] 可改)"
    return 0
}

do_install() {
    load_conf
    local old_port="$PORT"
    if installed; then
        do_migrate_prompt || return
        echo "已安装，将更新二进制，沿用旧端口 $old_port 和旧密码"
    elif extract_legacy; then
        PORT="$LEGACY_PORT"; PASSWORD="$LEGACY_PASSWORD"; MIGRATED=1
        do_migrate_prompt || return
        save_conf
        echo "检测到旧版安装，沿用旧端口 $PORT 和旧密码，配置已迁移到 $CONF"
    else
        ask "端口" "20000"; PORT="$REPLY"
        case "$PORT" in ''|*[!0-9]*) die "端口无效"; return;; esac
        PASSWORD=$(gen_password)
        PORTS=8
        save_conf
        echo "已生成随机密码并保存到 $CONF"
        echo "默认启用 rc3 新功能: 多端口8 (安全组放行 UDP $PORT-$((PORT+7)) + TCP $PORT)、hop 10m, 菜单 [3] 可改"
    fi
    install_deps || { die "依赖安装失败"; return; }
    download_bin || return
    [ "$(mem_mb)" -lt 256 ] && setup_swap
    enable_bbr
    write_service || return
    svc restart
    sleep 2
    echo
    if svc_running; then
        echo "安装完成，服务运行中"
    else
        echo "服务未起来，看日志菜单 [8]"
    fi
    show_link
}

# ---------- 其他菜单 ----------

do_status() {
    if ! installed && legacy_installed; then
        echo "已安装（旧版，端口 $LEGACY_PORT），选 [1] 迁移配置，密码端口不变"
        return
    fi
    if ! installed; then echo "未安装"; return; fi
    load_conf
    echo "端口: $PORT"
    [ "$STREAMS" = "1" ] && echo "Streams: 开 (TCP 走 streams 条带修复, 须 App 核心同为 rc3)" || echo "Streams: 关 (datagrams 包模式, TCP 进 FEC)"
    echo "多端口: $PORTS 个 (UDP $PORT-$((PORT+PORTS-1)))  max-rate: ${MAXRATE:-不限}  look伪装: $([ -n "$LOOK" ] && echo "开 $LOOK $LOOKSITE" || echo "关")  hop(链接): $(hop_disp)"
    echo "tail-repair: $(onoff "$TAILREPAIR")  fec: $(onoff "$FEC")  obfs: $(obfs_eff)  cc: $(onoff "$CC")  idle: ${IDLE:-官方2m}  faketcp: $(onoff "$FAKETCP")"
    if is_systemd; then
        systemctl --no-pager -l status tsubasa 2>/dev/null | head -n 5
    elif is_alpine; then
        rc-service tsubasa status
    fi
    local pid
    pid=$(tun_pid)
    if [ -n "$pid" ]; then
        echo "进程: pid=$pid 内存 $(awk '/VmRSS/{print int($2/1024)"MB"}' /proc/"$pid"/status 2>/dev/null)"
    else
        echo "进程: 未运行"
    fi
    show_link
}

do_change_password() {
    installed || { echo "未安装，先选 [1]"; return; }
    load_conf
    ask "新密码（回车随机生成）" ""
    if [ -n "$REPLY" ]; then PASSWORD="$REPLY"; else PASSWORD=$(gen_password); fi
    save_conf
    write_service && svc restart
    sleep 1
    echo "密码已更换，App 里同步改"
    show_link
}

do_change_port() {
    installed || { echo "未安装，先选 [1]"; return; }
    load_conf
    ask "新端口" "$PORT"
    case "$REPLY" in ''|*[!0-9]*) die "端口无效"; return;; esac
    PORT="$REPLY"
    save_conf
    write_service && svc restart
    sleep 1
    echo "端口已更换，多端口范围随之变为 $PORT-$((PORT+PORTS-1))，安全组放行 UDP 范围 + TCP $PORT"
    show_link
}

do_toggle_streams() {
    installed || { echo "未安装，先选 [1]"; return; }
    load_conf
    if [ "$STREAMS" = "1" ]; then STREAMS=0; else STREAMS=1; fi
    save_conf
    write_service && svc restart
    sleep 1
    if [ "$STREAMS" = "1" ]; then
        echo "Streams 已开: TCP 走 streams 条带修复，App 节点开关须同步开、核心须同为 rc3 (旧核心自动退包模式)"
    else
        echo "Streams 已关: datagrams 包模式 TCP 进 FEC 一起补偿，App 节点开关须同步关"
    fi
    show_link
}

apply_rc3() { save_conf; write_service && svc restart; sleep 1; svc_running && echo "已生效, 运行中" || echo "未运行, 看日志 [8]"; show_link; }

do_rc3_menu() {
    installed || { echo "未安装，先选 [1]"; return; }
    while true; do
        load_conf
        echo
        echo "----- rc3 新功能 (服务端) -----"
        echo " 1. 多端口范围 (当前 $PORT-$((PORT+PORTS-1)), 手动输入如 20000-20007, 最多64个; 首端口为主端口, 安全组放行 UDP 范围 + TCP 首端口)"
        echo " 2. max-rate 限速 (当前 ${MAXRATE:-不限}, 如 100M, 空=不限)"
        echo " 3. look QUIC伪装 (当前 $([ -n "$LOOK" ] && echo "开 $LOOK $LOOKSITE" || echo "关"), 与 obfs 不共用, 须 App 同开 look+look-name)"
        echo " 4. hop 换会话 (当前 $(hop_disp), 默认开10m, 客户端功能经链接下发, off=关)"
        echo " 5. tail-repair 尾修补 (当前 $(onoff "$TAILREPAIR"), 官方默认开)"
        echo " 6. FEC (当前 $(onoff "$FEC"))"
        echo " 7. obfs (当前 $(obfs_eff))"
        echo " 8. cc Copa (当前 $(onoff "$CC"))"
        echo " 9. idle 空闲断开 (当前 ${IDLE:-官方2m}, 如 5m, 空=官方)"
        echo "10. fake-TCP (当前 $(onoff "$FAKETCP"), 开则无 TCP/TLS 回退监听)"
        echo " 0. 返回"
        ask "选择" "0"
        case "$REPLY" in
            1) ask "多端口范围 如 20000-20007 (单个端口只填一个数)" "$PORT-$((PORT+PORTS-1))"
               case "$REPLY" in
                   *-*) _lo=${REPLY%%-*}; _hi=${REPLY##*-};;
                   *) _lo=$REPLY; _hi=$REPLY;;
               esac
               case "$_lo" in ''|*[!0-9]*) die "范围无效, 如 20000-20007"; continue;; esac
               case "$_hi" in ''|*[!0-9]*) die "范围无效, 如 20000-20007"; continue;; esac
               if [ "$_lo" -lt 1 ] || [ "$_hi" -gt 65535 ] || [ "$_hi" -lt "$_lo" ] || [ $((_hi-_lo+1)) -gt 64 ]; then
                   die "范围无效: 起<=止, 1-65535, 最多64个"; continue
               fi
               PORT="$_lo"; PORTS=$((_hi-_lo+1))
               echo "多端口已设 $PORT-$((PORT+PORTS-1)) (共 $PORTS 个, 首端口 $PORT 为主端口/链接端口)"
               apply_rc3;;
            2) ask "max-rate 如 100M (空=不限)" "$MAXRATE"
               case "$REPLY" in ''|[0-9]*[kMG]|[0-9]*) MAXRATE="$REPLY";; *) die "格式无效"; continue;; esac
               apply_rc3;;
            3) if [ -n "$LOOK" ]; then LOOK=""; LOOKSITE=""; echo "look 已关 (obfs 保持关, 要开选 7)"
               else ask "look-site 真站点 host:port (如 example.com:443)" ""
                    case "$REPLY" in *:*) LOOK=quic; LOOKSITE="$REPLY"; OBFS=0; echo "look 已开, obfs 已自动关 (不共用)";; *) die "须 host:port"; continue;; esac
               fi; apply_rc3;;
            4) ask "hop 如 10m (off=关)" "$(hop_disp | sed 's/^关$/off/')"
               case "$REPLY" in off|0) HOP=off;; [0-9]*[smh]) HOP="$REPLY";; *) die "格式无效, 如 10m 或 off"; continue;; esac
               apply_rc3;;
            5) [ "$TAILREPAIR" = "1" ] && TAILREPAIR=0 || TAILREPAIR=1; apply_rc3;;
            6) [ "$FEC" = "1" ] && FEC=0 || FEC=1; apply_rc3;;
            7) if [ -n "$LOOK" ]; then echo "look 伪装开着, obfs 不共用不能开; 先选 3 关 look"; continue; fi
               [ "$OBFS" = "1" ] && OBFS=0 || OBFS=1; echo "obfs 已$(onoff "$OBFS")"; apply_rc3;;
            8) [ "$CC" = "1" ] && CC=0 || CC=1; apply_rc3;;
            9) ask "idle 如 5m (空=官方)" "$IDLE"
               case "$REPLY" in ''|[0-9]*[smh]) IDLE="$REPLY";; *) die "格式无效"; continue;; esac
               apply_rc3;;
            10) [ "$FAKETCP" = "1" ] && FAKETCP=0 || FAKETCP=1; apply_rc3;;
            0) return;;
            *) echo "无效选择";;
        esac
    done
}

do_restart() {
    installed || { echo "未安装，先选 [1]"; return; }
    svc restart
    sleep 1
    svc_running && echo "已重启，运行中" || echo "重启后未运行，看日志 [8]"
}

do_log() {
    if is_systemd; then
        journalctl -u tsubasa --no-pager -n 50
    elif [ -f "$LOG" ]; then
        tail -n 50 "$LOG"
    else
        echo "无日志"
    fi
}

do_uninstall() {
    ask "确认卸载？删服务/二进制/配置，不动系统包 (y/N)" "N"
    case "$REPLY" in y|Y) ;; *) echo "已取消"; return;; esac
    svc stop 2>/dev/null
    if is_systemd; then
        systemctl disable tsubasa >/dev/null 2>&1
        rm -f /etc/systemd/system/tsubasa.service
        systemctl daemon-reload
    elif is_alpine; then
        rc-update del tsubasa default >/dev/null 2>&1
        rm -f /etc/init.d/tsubasa /run/tsubasa.pid
    fi
    rm -f "$BIN"
    rm -rf "$CONF_DIR"
    if [ -f "$SWAPFILE" ]; then
        swapoff "$SWAPFILE" 2>/dev/null
        rm -f "$SWAPFILE"
        sed -i "\#$SWAPFILE#d" /etc/fstab 2>/dev/null
    fi
    echo "已卸载（快捷命令 ts 保留）"
}

install_shortcut() {
    # 自更新拉不到时的兜底：把当前脚本装成 /usr/local/bin/ts
    if [ -f "$0" ] && [ "$0" != "/usr/local/bin/ts" ]; then
        cp "$0" /usr/local/bin/ts 2>/dev/null && chmod +x /usr/local/bin/ts
    fi
    rm -f /usr/local/bin/tsu 2>/dev/null
}

self_update() {
    # 打开菜单前拉最新版：有新版替换 ts 快捷命令并 exec 新版；失败不影响菜单
    [ "$0" = "/usr/local/bin/ts" ] && rm -f /usr/local/bin/tsu 2>/dev/null
    [ -n "${TSU_SELF_UPDATED:-}${TS_SELF_UPDATED:-}" ] && return
    command -v curl >/dev/null 2>&1 || { install_shortcut; return; }
    local tmp; tmp=$(mktemp) || { install_shortcut; return; }
    # 先走 GitHub API (缓存60秒), 失败再退 raw CDN (缓存300秒, 时间戳也常拉旧版)
    if ! { curl -fsSL -H 'Accept: application/vnd.github.raw+json' -H 'Cache-Control: no-cache' \
            --connect-timeout 3 --max-time 8 "$SCRIPT_API_URL" -o "$tmp" 2>/dev/null \
        || curl -fsSL -H 'Cache-Control: no-cache' \
            --connect-timeout 3 --max-time 8 "$SCRIPT_URL?$(date +%s)" -o "$tmp" 2>/dev/null; } \
        || [ "$(head -n1 "$tmp")" != '#!/usr/bin/env bash' ] \
        || ! bash -n "$tmp" 2>/dev/null; then
        rm -f "$tmp"; install_shortcut; return
    fi
    # 只认版本号: 远端更高才替换+exec; 等于当前只同步快捷命令不冒充更新;
    # 低于当前是缓存旧版, 绝不替换、不 exec、不提示已更新 (无版本号按 0 算)
    local remote_ver
    remote_ver=$(sed -n 's/^SCRIPT_VERSION=\([0-9][0-9.]*\).*/\1/p' "$tmp" | head -n1)
    if awk -v a="${remote_ver:-0}" -v b="$SCRIPT_VERSION" 'BEGIN{exit !(a+0 < b+0)}'; then
        echo "远端拉到旧版 v${remote_ver:-?} (缓存未刷新), 当前 v$SCRIPT_VERSION 继续"
        rm -f "$tmp"; install_shortcut; return
    fi
    if awk -v a="${remote_ver:-0}" -v b="$SCRIPT_VERSION" 'BEGIN{exit !(a+0 == b+0)}'; then
        cmp -s "$tmp" /usr/local/bin/ts 2>/dev/null || install -m 755 "$tmp" /usr/local/bin/ts 2>/dev/null
        rm -f /usr/local/bin/tsu 2>/dev/null
        rm -f "$tmp"; return
    fi
    # 远端版本更高: 装为 ts 并 exec 新版
    if install -m 755 "$tmp" /usr/local/bin/ts 2>/dev/null; then
        rm -f "$tmp"
        echo "脚本已自更新到 v$remote_ver"
        TSU_SELF_UPDATED=1 TS_SELF_UPDATED=1 exec /usr/local/bin/ts "$@"
    fi
    rm -f "$tmp"; install_shortcut
}

menu() {
    while true; do
        echo
        echo "===== tsubasa 协议服务端 管理菜单 v$SCRIPT_VERSION ====="
        echo "https://github.com/xiaojuzi70/tsuxray"
        if installed; then
            load_conf
            if [ -n "$MIGRATED" ]; then echo "状态: 已安装（旧版迁移），端口 $PORT"; else echo "状态: 已安装，端口 $PORT"; fi
        elif legacy_installed; then echo "状态: 已安装（旧版迁移待确认，选 [1] 沿用旧密码端口）"
        else echo "状态: 未安装"; fi
        echo " 1. 安装/更新"
        echo " 2. 查看状态与导入链接"
        echo " 3. rc3 新功能 (多端口/max-rate/look/hop 等)"
        load_conf
        [ "$STREAMS" = "1" ] && echo " 4. Streams 切换 (当前开, TCP 走 streams)" || echo " 4. Streams 切换 (当前关, TCP 进 FEC)"
        echo " 5. 换密码"
        echo " 6. 换端口"
        echo " 7. 重启"
        echo " 8. 日志"
        echo " 9. 卸载"
        echo " 0. 退出"
        ask "选择" "0"
        case "$REPLY" in
            1) do_install; pause;;
            2) do_status; pause;;
            3) do_rc3_menu;;
            4) do_toggle_streams; pause;;
            5) do_change_password; pause;;
            6) do_change_port; pause;;
            7) do_restart; pause;;
            8) do_log; pause;;
            9) do_uninstall; pause;;
            0) exit 0;;
            *) echo "无效选择";;
        esac
    done
}

if [ "${TSU_SOURCE_ONLY:-}" != "1" ]; then
    need_root
    self_update "$@"
    menu
fi
