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

read -r -p 'FRP 服务器公网 IP 或域名（不带协议和端口）: ' host
read -r -p 'FRP 服务端口 [5443]: ' server_port
server_port=${server_port:-5443}
read -r -p '新设备独占的代理公网端口（不要复用已有设备端口）: ' proxy_port
read -r -s -p '服务器已有的 FRP 令牌: ' token
printf '\n'
read -r -p '新设备的 SOCKS5 用户名: ' username
read -r -s -p '新设备的 SOCKS5 密码（至少 16 位）: ' password
printf '\n'

valid_port() { [[ $1 =~ ^[1-9][0-9]{0,4}$ ]] && (( 10#$1 <= 65535 )); }
if [[ ! "$host" =~ ^[A-Za-z0-9.:-]+$ || -z "$token" || "$token" =~ [[:cntrl:]] ||
      ! "$username" =~ ^[A-Za-z0-9_-]{1,64}$ || ! "$password" =~ ^[A-Za-z0-9_-]{16,64}$ ]] ||
   ! valid_port "$server_port" || ! valid_port "$proxy_port" || [[ "$server_port" == "$proxy_port" ]]; then
    echo '输入格式不符，未换源。端口须有效且不同；账号和密码仅允许字母数字、下划线、短横线。'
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
apt -o 'Dir::Etc::sourceparts=-' install -y ca-certificates curl openssl tar tmux git clang make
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
for mirror in gh-proxy.com ghfast.top; do
    echo "FRP：尝试 $mirror"
    if curl -q -fL --connect-timeout 10 --max-time 120 -o "$archive" "https://$mirror/$url" &&
       printf '%s  %s\n' "$frp_sha" "$archive" | sha256sum -c -; then
        found=1
        break
    fi
done
(( found )) || { echo '两个加速器均未取得可校验的 FRP 文件，停止。'; exit 1; }
tar -xzf "$archive" -C "$stage/app" --strip-components=1 --wildcards '*/frpc'
chmod 700 "$stage/app/frpc"
"$stage/app/frpc" --version

git -C "$stage/src" init -q
found=0
for mirror in gh-proxy.com ghfast.top; do
    echo "microsocks：尝试 $mirror"
    if GIT_TERMINAL_PROMPT=0 timeout 120s git -C "$stage/src" \
        -c http.followRedirects=false -c fetch.fsckObjects=true \
        fetch --depth 1 "https://$mirror/$repo" "$commit" &&
       [[ $(git -C "$stage/src" rev-parse FETCH_HEAD) == "$commit" ]]; then
        found=1
        break
    fi
done
(( found )) || { echo '两个加速器均未取得指定的 microsocks 提交，停止。'; exit 1; }
git -C "$stage/src" checkout -q --detach "$commit"
make -C "$stage/src" CC=clang LIBS=-pthread
install -m 700 "$stage/src/microsocks" "$stage/app/microsocks"

printf '\n[4/5] 生成并校验配置；注册 Termux:Boot 脚本\n'
toml_escape() {
    local value=$1
    value=${value//\\/\\\\}
    value=${value//\"/\\\"}
    printf '%s' "$value"
}
cat > "$stage/app/frpc.toml" <<EOF
serverAddr = "$(toml_escape "$host")"
serverPort = $server_port
loginFailExit = false

[auth]
method = "token"
token = "$(toml_escape "$token")"

[[proxies]]
name = "socks5_$proxy_port"
type = "tcp"
localIP = "127.0.0.1"
localPort = 1080
remotePort = $proxy_port
EOF
printf '%s\n%s\n' "$username" "$password" > "$stage/app/socks.credentials"
unset password token
"$stage/app/frpc" verify -c "$stage/app/frpc.toml"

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
            ./frpc -c frpc.toml || true
            sleep 5
        done
        ;;
    start)
        if tmux has-session -t "=$session" 2>/dev/null; then
            echo 'phone_proxy 已启动；不会重复启动。'
            exit 0
        fi
        ./frpc verify -c frpc.toml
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
cat > "$stage/boot.sh" <<'BOOT'
#!/data/data/com.termux/files/usr/bin/bash
exec bash "$HOME/phone-proxy/run.sh" start >> "$HOME/phone-proxy/boot.log" 2>&1
BOOT
bash -n "$stage/app/run.sh"
bash -n "$stage/boot.sh"
chmod 700 "$stage/app/run.sh"
mkdir -p "$HOME/.termux/boot"
mv -T -- "$stage/app" "$app"
(set -C; cat "$stage/boot.sh" > "$boot")
chmod 700 "$boot"

printf '\n[5/5] 启动后台 SOCKS5 + FRP\n'
bash "$app/run.sh" start
printf '代理客户端：SOCKS5，%s:%s\n' "$host" "$proxy_port"
printf '看日志：bash ~/phone-proxy/run.sh status\n'
printf '开机自启还需安装同来源的 Termux:Boot，并打开一次。\n'
