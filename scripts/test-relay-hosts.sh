#!/bin/bash
# 用容器驗證 server/setup-relay.sh 在各種 Linux 上真的能用。
#
#   ./scripts/test-relay-hosts.sh            全部
#   ./scripts/test-relay-hosts.sh alpine     只跑名稱含 alpine 的
#
# 每一台都從「只有密碼登入、沒有特地裝 python3」開始,要通過:
#   放金鑰 → 金鑰登入 → 關密碼 → 密碼真的進不去 → 重跑一次不出錯
#   → sshuttle 經過它連到一個「只有它看得到」的網站
# 最後一項是重點:前面都過、sshuttle 卻跑不起來的話,對使用者來說就是壞的。
#
# 需要 Docker。會拉一堆映像檔,跑完用 docker image prune 清。
set -uo pipefail
cd "$(dirname "$0")/.." || exit 1

APT='apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq openssh-server passwd'
# 名稱|映像檔|安裝 SSH 伺服器的指令
HOSTS="
debian-11|debian:11-slim|sed -i /security/d /etc/apt/sources.list; $APT
debian-12|debian:12-slim|$APT
debian-13|debian:13-slim|$APT
ubuntu-20.04|ubuntu:20.04|$APT
ubuntu-22.04|ubuntu:22.04|$APT
ubuntu-24.04|ubuntu:24.04|$APT
kali|kalilinux/kali-rolling|$APT
fedora|fedora:latest|dnf install -y -q openssh-server passwd
rocky-8|rockylinux:8|dnf install -y -q openssh-server passwd
rocky-9|rockylinux:9|dnf install -y -q openssh-server passwd
alma-10|almalinux:10|dnf install -y -q openssh-server passwd
centos-stream-9|quay.io/centos/centos:stream9|dnf install -y -q openssh-server passwd
oracle-9|oraclelinux:9|dnf install -y -q openssh-server passwd
oracle-9-slim|oraclelinux:9-slim|microdnf install -y openssh-server passwd
amazon-2|amazonlinux:2|yum install -y -q openssh-server passwd shadow-utils
amazon-2023|amazonlinux:2023|dnf install -y -q openssh-server passwd shadow-utils
photon-5|photon:5.0|tdnf install -y -q openssh-server shadow
opensuse-leap|opensuse/leap:15|zypper -n -q install openssh-server shadow
opensuse-tumbleweed|opensuse/tumbleweed|zypper -n -q install openssh-server shadow
alpine|alpine:latest|apk add -q openssh
alpine-3.16|alpine:3.16|apk add -q openssh
arch|--platform=linux/amd64 archlinux:latest|sed -i 's/^#*DisableSandbox.*/DisableSandbox/' /etc/pacman.conf; pacman -Syu --noconfirm --needed openssh
void|ghcr.io/void-linux/void-glibc-full:latest|xbps-install -Syu xbps; xbps-install -Sy openssh bash
ubuntu-sudo-user|ubuntu:24.04|$APT sudo; useradd -m -s /bin/bash cloud; echo 'cloud:testpw' | chpasswd; echo 'cloud ALL=(ALL) NOPASSWD:ALL' > /etc/sudoers.d/cloud
debian-dropin|debian:13-slim|$APT; echo 'PasswordAuthentication yes' > /etc/ssh/sshd_config.d/50-cloud-init.conf
"
WORK="$(mktemp -d)"
NET=ns-relay-test
cleanup() {
	docker ps -aq --filter "label=$NET" | xargs docker rm -f >/dev/null 2>&1
	docker network rm $NET-front $NET-back >/dev/null 2>&1
	rm -rf "$WORK"
}
trap cleanup EXIT

docker network create --internal $NET-front >/dev/null 2>&1
docker network create $NET-back >/dev/null 2>&1
# 用戶端只掛在 front,而 front 是 --internal,出不去;網站只掛在 back。用戶端直接連一定不通,連得到就代表是經過跳板。
docker run -d --label $NET --name $NET-target --network $NET-back python:3-alpine \
	sh -c 'mkdir /w && echo REACHED > /w/index.html && cd /w && python3 -m http.server 80' >/dev/null || exit 1
TARGET="$(docker inspect -f "{{(index .NetworkSettings.Networks \"$NET-back\").IPAddress}}" $NET-target)"

printf 'FROM debian:13-slim\nRUN apt-get update -qq && apt-get install -y -qq openssh-client sshpass iptables iproute2 python3-pip curl >/dev/null && pip install -q --break-system-packages sshuttle==1.3.2\n' |
	docker build -q -t $NET-client - >/dev/null || exit 1
ssh-keygen -q -t ed25519 -N "" -C "test key" -f "$WORK/key"
cp server/setup-relay.sh "$WORK/"

cat > "$WORK/client.sh" <<'CLIENT'
#!/bin/bash
# $1=使用者@主機  $2=目標網站的 IP
O="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=8"
KEYED="ssh -i /key $O -o BatchMode=yes -o IdentitiesOnly=yes"
# 隔離的網路沒有預設路由,不補一條的話 connect() 在碰到 sshuttle 的規則之前就失敗了。
ip route add default dev eth0
cp /w/key /key; chmod 600 /key; PUB="$(cat /w/key.pub)"
fail() { echo "FAIL $1"; echo "$2" | tail -6; exit 1; }
through() { # 真的經過它連到只有它看得到的網站
	curl -s -m 3 "http://$2/" && fail "測試環境不對:不經跳板也連得到" ""
	sshuttle -r "$1" "$2/32" -e "$KEYED" > /tmp/s.log 2>&1 &
	for _ in $(seq 20); do sleep 1; [ "$(curl -s -m 3 "http://$2/")" = REACHED ] && return 0; done
	fail "sshuttle" "$(cat /tmp/s.log)"
}
if [ "${3:-}" = container ]; then
	for _ in $(seq 40); do $KEYED "$1" true 2>/dev/null && break; sleep 1; done
	$KEYED "$1" true || fail "金鑰登入" ""
	ssh $O -o BatchMode=yes "$1" true 2>/dev/null && fail "沒有金鑰也進得去" ""
	$KEYED "root@${1#*@}" true 2>/dev/null && fail "root 登得進去" ""
	through "$1" "$2"
	echo "OK $($KEYED "$1" python3 -V) · 現成的容器"; exit 0
fi
for _ in $(seq 40); do sshpass -p testpw ssh $O "$1" true 2>/dev/null && break; sleep 1; done
out="$(sshpass -p testpw ssh $O "$1" sh -s -- --keep-password "$PUB" < /w/setup-relay.sh 2>&1)" || fail "設定" "$out"
$KEYED "$1" true || fail "金鑰登入" "$out"
out="$($KEYED "$1" sh -s -- "$PUB" < /w/setup-relay.sh 2>&1)" || fail "關密碼" "$out"
sleep 1
$KEYED "$1" true || fail "關密碼之後金鑰登不進去" "$out"
sshpass -p testpw ssh $O -o PubkeyAuthentication=no "$1" true 2>/dev/null && fail "密碼還登得進去" "$out"
again="$($KEYED "$1" sh -s -- "$PUB" < /w/setup-relay.sh 2>&1)" || fail "重跑" "$again"
sleep 1
[ "$($KEYED "$1" 'cat ~/.ssh/authorized_keys' | grep -c "test key")" = 1 ] || fail "重跑之後金鑰重複" "$again"
through "$1" "$2"
echo "OK $(echo "$out" | grep -oE 'python3 [0-9.]+' | head -1) · $($KEYED "$1" 'sshd -V 2>&1 || ssh -V 2>&1' | grep -oE 'OpenSSH_[0-9.p]+' | head -1)"
CLIENT

one() { # $1=名稱 $2=映像檔 $3=安裝指令
	local name="$1" user=root started=$SECONDS out
	case "$name" in *-sudo-user) user=cloud ;; esac
	mkdir -p "$WORK/$name"
	cat > "$WORK/$name/Dockerfile" <<DOCKER
FROM $2
RUN $3
RUN mkdir -p /run/sshd /var/empty && ssh-keygen -A && (echo 'root:testpw' | chpasswd -c SHA512 2>/dev/null || echo 'root:testpw' | chpasswd) && \\
	(grep -v -iE '^(PermitRootLogin|PasswordAuthentication)' /etc/ssh/sshd_config; echo 'PermitRootLogin yes'; echo 'PasswordAuthentication yes') > /tmp/c && cat /tmp/c > /etc/ssh/sshd_config
CMD ["/bin/sh", "-c", "exec \$(command -v sshd || echo /usr/sbin/sshd) -D -e"]
DOCKER
	if ! docker build -q -t "$NET-$name" "$WORK/$name" > "$WORK/$name/build.log" 2>&1; then
		printf '  \033[0;33m[!]\033[0m %-22s 測試環境建不起來:%s\n' "$name" "$(grep -iE 'error|not found|no match' "$WORK/$name/build.log" | tail -1 | cut -c1-110)"
		echo skip > "$WORK/$name/result"; return
	fi
	docker run -d --label $NET --name "$NET-$name" --network $NET-back "$NET-$name" >/dev/null
	docker network connect $NET-front "$NET-$name"
	out="$(docker run --rm --label $NET --network $NET-front --cap-add NET_ADMIN -v "$WORK:/w:ro" $NET-client \
		bash /w/client.sh "$user@$NET-$name" "$TARGET" 2>&1)"
	if [[ "$out" == OK* ]]; then
		printf '  \033[0;32m[✓]\033[0m %-22s %s (%ss)\n' "$name" "${out#OK }" $((SECONDS - started))
		echo pass > "$WORK/$name/result"
	else
		printf '  \033[0;31m[✗]\033[0m %-22s %s\n' "$name" "$out"
		echo fail > "$WORK/$name/result"
	fi
	docker rm -f "$NET-$name" >/dev/null 2>&1
	docker rmi "$NET-$name" >/dev/null 2>&1
}

container() { # server/relay-image:Windows、NAS 用的那一份
	local name=container out
	mkdir -p "$WORK/$name"
	docker build -q -t $NET-$name server/relay-image >/dev/null &&
		docker run -d --label $NET --name $NET-$name --network $NET-back -e PUBLIC_KEY="$(cat "$WORK/key.pub")" $NET-$name >/dev/null &&
		docker network connect $NET-front $NET-$name
	out="$(docker run --rm --label $NET --network $NET-front --cap-add NET_ADMIN -v "$WORK:/w:ro" $NET-client \
		bash /w/client.sh "relay@$NET-$name" "$TARGET" container 2>&1)"
	if [[ "$out" == OK* ]]; then
		printf '  \033[0;32m[✓]\033[0m %-22s %s\n' "$name" "${out#OK }"; echo pass > "$WORK/$name/result"
	else
		printf '  \033[0;31m[✗]\033[0m %-22s %s\n' "$name" "$out"; echo fail > "$WORK/$name/result"
	fi
	docker rmi -f $NET-$name >/dev/null 2>&1
}
[[ container == *"${1:-}"* ]] && container

running=0
while IFS='|' read -r name image install; do
	[ -n "$name" ] || continue
	[[ "$name" == *"${1:-}"* ]] || continue
	one "$name" "$image" "$install" < /dev/null &
	running=$((running + 1))
	[ $((running % 6)) = 0 ] && wait     # 一次六台,免得 Docker 被塞爆
done <<< "$HOSTS"
wait
echo ""
echo "  通過 $(cat "$WORK"/*/result | grep -c pass) · 失敗 $(cat "$WORK"/*/result | grep -c fail) · 沒測到 $(cat "$WORK"/*/result | grep -c skip)"
! grep -qs fail "$WORK"/*/result
