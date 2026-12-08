#!/data/data/com.termux/files/usr/bin/bash
set -euo pipefail
umask 077

# 新设备专用：清华主源、已有 FRP 服务端、新设备独占的公网端口。
: "${PREFIX:?请在 Termux 中运行}"
app="$HOME/phone-proxy"
boot="$HOME/.termux/boot/phone-proxy.sh"
source_file="$PREFIX/etc/apt/sources.list"
version='0.68.0'  # 对应现有服务端部署版本；本脚本适用于 ARM64。
frp_sha='ecf99eecdcea216f37dec5726f8020af66468dd4e13516e3b5c7863ea316f031'
commit='96bf8a87408c36951b73b7957687f42904e620f8'

if [[ $(uname -m) != aarch64 ]]; then
    echo '此安装脚本仅适用于 ARM64（aarch64）的新手机。'
    exit 1
fi
if [[ -e "$app" || -L "$app" || -e "$boot" || -L "$boot" ]]; then
    echo '发现已有 phone-proxy 或开机脚本；未覆盖。'
    exit 1
fi

login_profile="$HOME/.profile"
for candidate in "$HOME/.bash_profile" "$HOME/.bash_login"; do
    if [[ -f "$candidate" && -r "$candidate" ]]; then
        login_profile=$candidate
        break
    fi
done
if [[ -L "$login_profile" ]] ||
   [[ -e "$login_profile" && ( ! -f "$login_profile" || ! -r "$login_profile" || ! -w "$login_profile" ) ]]; then
    printf '登录配置不可安全修改：%s\n' "$login_profile" >&2
    exit 1
fi

read_setting() {
    local target=$1 prompt=$2 default=${3-} value
    while true; do
        if ! read -r -p "$prompt: " value; then
            printf '\n输入已结束，未换源或安装。\n' >&2
            return 1
        fi
        if [[ -z "$value" ]]; then
            value=$default
        fi
        if [[ -n "$value" ]]; then
            printf -v "$target" '%s' "$value"
            return 0
        fi
        printf '%s为必填项，请重新输入。\n' "$prompt" >&2
    done
}

read_setting host 'FRP 服务器公网 IP 或域名（不带协议和端口）'
read_setting server_port 'FRP 服务端口 [5443]' 5443
read_setting proxy_port 'SOCKS5 公网端口（不要复用已有设备端口）'
read_setting socks_name 'SOCKS5 段名（必填）'
read_setting token '服务器已有的 FRP 令牌（输入可见）'
read_setting username '新设备的 SOCKS5 用户名'
read_setting password '新设备的 SOCKS5 密码（输入可见）'

valid_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 )); }
if ! valid_port "$server_port" || ! valid_port "$proxy_port" ||
   [[ "$server_port" == "$proxy_port" ]]; then
    echo '端口须在 1–65535 之间，服务端口和 SOCKS5 公网端口须不同。未换源。'
    exit 1
fi
if [[ ! "$socks_name" =~ ^[A-Za-z0-9_-]{1,64}$ || "${socks_name,,}" == common ]]; then
    echo '段名须为 1–64 位，仅允许字母数字、下划线、短横线，且不得使用 common。未换源。'
    exit 1
fi
if [[ ! "$host" =~ ^[A-Za-z0-9.:-]+$ || ! "$token" =~ ^[A-Za-z0-9_.:/+@=~-]+$ ]]; then
    echo '服务器地址或 FRP 令牌格式不符；令牌请填单行且不含空格。未换源。'
    exit 1
fi
if [[ ! "$username" =~ ^[A-Za-z0-9_-]{1,64}$ || ! "$password" =~ ^[A-Za-z0-9_-]{1,64}$ ]]; then
    echo '账号和密码须为 1–64 位，只能用字母数字、下划线、短横线。未换源。'
    exit 1
fi

stage=$(mktemp -d "$HOME/.phone-proxy.install.XXXXXX")
source_tmp=''
cleanup() {
    if [[ -n "$source_tmp" ]]; then
        rm -f -- "$source_tmp"
    fi
    if [[ "$stage" == "$HOME"/.phone-proxy.install.* && -d "$stage" && ! -L "$stage" ]]; then
        rm -rf -- "$stage"
    fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

printf '\n[1/5] 验证清华镜像，并备份原主源\n'
source_tmp=$(mktemp "$PREFIX/etc/apt/phone-proxy.XXXXXX.list")
printf '%s\n' 'deb https://mirrors.tuna.tsinghua.edu.cn/termux/apt/termux-main stable main' > "$source_tmp"
apt -o "Dir::Etc::sourcelist=$source_tmp" -o 'Dir::Etc::sourceparts=-' \
    -o APT::Update::Error-Mode=any update
if [[ -f "$source_file" ]]; then
    backup=$(mktemp "$source_file.phone-proxy-bak.XXXXXX")
    cp -p -- "$source_file" "$backup"
    printf '原主源备份：%s\n' "$backup"
fi
mv -f -- "$source_tmp" "$source_file"
source_tmp=''

printf '\n[2/5] 安装依赖（编译器下载可能较慢）\n'
# 自动确认安装；遇到已修改的 dpkg 配置文件时保留本机版本。
DEBIAN_FRONTEND=noninteractive apt -o 'Dir::Etc::sourceparts=-' \
    -o 'Dpkg::Options::=--force-confold' \
    install -y ca-certificates curl openssl tar tmux git clang make
if ! curl --version >/dev/null; then
    echo 'curl 自检失败。如果是旧 Termux 软件包版本不一致，先执行 apt full-upgrade，再重跑。'
    exit 1
fi

printf '\n[3/5] 下载并校验 FRP；下载指定 microsocks 源码并编译\n'
mkdir "$stage/src" "$stage/app"
archive="$stage/frp.tar.gz"
repo='https://github.com/rofl0r/microsocks.git'
url="https://github.com/fatedier/frp/releases/download/v$version/frp_${version}_android_arm64.tar.gz"
found=0
for prefix in https://gh-proxy.com/ https://ghfast.top/ ''; do
    echo "FRP：尝试 ${prefix:-GitHub 直连}"
    if curl -q -fL --connect-timeout 10 --max-time 120 -o "$archive" "${prefix}${url}" &&
       printf '%s  %s\n' "$frp_sha" "$archive" | sha256sum -c -; then
        found=1
        break
    fi
done
(( found )) || { echo '两个加速器和 GitHub 直连均未取得校验匹配的 FRP 文件，停止。'; exit 1; }
tar -xzf "$archive" -C "$stage/app" --strip-components=1 --wildcards '*/frpc'
chmod 700 "$stage/app/frpc"
"$stage/app/frpc" --version

git -C "$stage/src" init -q
found=0
for prefix in https://gh-proxy.com/ https://ghfast.top/ ''; do
    echo "microsocks：尝试 ${prefix:-GitHub 直连}"
    if GIT_TERMINAL_PROMPT=0 timeout 120s git -C "$stage/src" \
        -c http.followRedirects=false -c fetch.fsckObjects=true \
        fetch --depth 1 "${prefix}${repo}" "$commit" &&
       [[ $(git -C "$stage/src" rev-parse FETCH_HEAD) == "$commit" ]]; then
        found=1
        break
    fi
done
(( found )) || { echo '两个加速器和 GitHub 直连均未取得指定的 microsocks 提交，停止。'; exit 1; }
git -C "$stage/src" checkout -q --detach "$commit"
make -C "$stage/src" CC=clang LIBS=-pthread
install -m 700 "$stage/src/microsocks" "$stage/app/microsocks"

printf '\n[4/5] 生成并校验配置；设置终端登录启动\n'
cat > "$stage/app/frpc.ini" <<EOF
[common]
server_addr = $host
server_port = $server_port
token = $token
heartbeat_interval = 5
heartbeat_timeout = 30
retry_count = 0
retry_interval = 3
login_fail_exit = false
tcp_keepalive = true

[$socks_name]
type = tcp
local_ip = 127.0.0.1
local_port = 1080
remote_port = $proxy_port
EOF
printf '%s\n%s\n' "$username" "$password" > "$stage/app/socks.credentials"
unset password token
"$stage/app/frpc" verify -c "$stage/app/frpc.ini"

cat > "$stage/app/run.sh" <<'RUNNER'
#!/data/data/com.termux/files/usr/bin/bash
set -eu
cd "$HOME/phone-proxy"
export PATH="${PREFIX:-/data/data/com.termux/files/usr}/bin:$PATH"
session=phone_proxy
case ${1:-start} in
    socks)
        { IFS= read -r user; IFS= read -r pass; } < socks.credentials
        while true; do
            ./microsocks -i 127.0.0.1 -p 1080 -u "$user" -P "$pass" || true
            sleep 5
        done
        ;;
    frp)
        while true; do
            ./frpc -c frpc.ini || true
            sleep 5
        done
        ;;
    start)
        if tmux has-session -t "=$session" 2>/dev/null; then
            echo 'phone_proxy 已启动；不会重复启动。'
            exit 0
        fi
        ./frpc verify -c frpc.ini
        if timeout 2 bash -c 'exec 3<>/dev/tcp/127.0.0.1/1080' 2>/dev/null; then
            echo '本地 1080 已有监听者；没有启动第二套代理。'
            exit 1
        fi
        tmux new-session -d -s "$session" -n socks 'bash "$HOME/phone-proxy/run.sh" socks'
        started=0
        for delay in 1 1 1; do
            sleep "$delay"
            if timeout 2 bash -c 'exec 3<>/dev/tcp/127.0.0.1/1080' 2>/dev/null; then
                started=1
                break
            fi
        done
        if (( ! started )); then
            tmux capture-pane -p -t "=$session:socks" | tail -n 10 || true
            tmux kill-session -t "=$session" 2>/dev/null || true
            echo 'microsocks 未能监听本地 1080，未启动 FRP。'
            exit 1
        fi
        if ! tmux new-window -d -t "=$session:" -n frp 'bash "$HOME/phone-proxy/run.sh" frp'; then
            tmux kill-session -t "=$session" 2>/dev/null || true
            exit 1
        fi
        echo '后台已启动；FRP 是否注册成功，请看 status。'
        ;;
    status)
        tmux list-windows -t "=$session"
        tmux capture-pane -p -t "=$session:frp" | tail -n 15
        ;;
    stop)
        if tmux has-session -t "=$session" 2>/dev/null; then
            tmux kill-session -t "=$session"
        fi
        ;;
    *) echo "用法：bash $HOME/phone-proxy/run.sh start|status|stop"; exit 2 ;;
esac
RUNNER
cat > "$stage/login-hook.sh" <<'LOGIN_HOOK'

# phone-proxy: start on Termux login
case $- in
    *i*)
        if [ -f "$HOME/phone-proxy/run.sh" ]; then
            bash "$HOME/phone-proxy/run.sh" start >> "$HOME/phone-proxy/login.log" 2>&1 ||
                printf '%s\n' '代理未启动；请查看 ~/phone-proxy/login.log。' >&2
        fi
        ;;
esac
LOGIN_HOOK
bash -n "$stage/app/run.sh"
bash -n "$stage/login-hook.sh"
chmod 700 "$stage/app/run.sh"
if ! grep -Fxq '# phone-proxy: start on Termux login' "$login_profile" 2>/dev/null; then
    if [[ -f "$login_profile" ]]; then
        backup=$(mktemp "$login_profile.phone-proxy-bak.XXXXXX")
        cp -- "$login_profile" "$backup"
        printf '原登录配置备份：%s\n' "$backup"
    fi
    cat "$stage/login-hook.sh" >> "$login_profile"
fi
mv -T -- "$stage/app" "$app"

printf '\n[5/5] 启动后台 SOCKS5 + FRP\n'
bash "$app/run.sh" start
printf '代理客户端：SOCKS5，%s:%s\n' "$host" "$proxy_port"
printf '看日志：bash ~/phone-proxy/run.sh status\n'
printf '下次打开 Termux 的新 Bash 登录会话将自动启动。无需 Termux:Boot。\n'
printf '若系统提供“自启动”或“允许后台活动”开关，请在手机设置中按需开启。\n'
if ! /system/bin/am start -a android.settings.IGNORE_BATTERY_OPTIMIZATION_SETTINGS >/dev/null 2>&1; then
    printf '请手动进入系统设置 → 应用 → Termux → 电池，选择“不受限制”（名称因手机而异）。\n'
else
    printf '已请求打开电池优化设置，请手动允许 Termux 忽略电池优化。\n'
fi
