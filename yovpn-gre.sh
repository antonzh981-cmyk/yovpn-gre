#!/usr/bin/env bash
set -Eeuo pipefail
[[ $EUID == 0 ]] || { echo 'Запустите через sudo'; exit 1; }
BASE=/etc/yovpn-gre
mkdir -p "$BASE"; chmod 700 "$BASE"
SELF=/usr/local/sbin/yovpn-gre-manager
valid_ip() { local a b c d extra x; IFS=. read -r a b c d extra <<< "$1"; [[ $1 =~ ^[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}$ ]] || return 1; for x in "$a" "$b" "$c" "$d"; do (( 10#$x <= 255 )) || return 1; done; }
valid_name() { [[ $1 =~ ^[a-zA-Z0-9][a-zA-Z0-9_-]{0,10}$ ]]; }
local_has() { ip -o -4 addr show | awk '{print $4}' | cut -d/ -f1 | grep -Fxq "$1"; }
load() {
  valid_name "$1" || return 1
  NAME=$1; CONF="$BASE/$NAME.conf"; LEGACY=0
  if [[ ! -f $CONF && $NAME == rus1 && -f /etc/yovpn-gre-rus1.conf ]]; then CONF=/etc/yovpn-gre-rus1.conf; LEGACY=1; fi
  [[ -f $CONF ]] || { echo 'Туннель не найден'; return 1; }
  source "$CONF"
  MTU=${MTU:-1476}; SERVICE="yovpn-gre-$NAME"
}
rule() { local action=$1; shift; if [[ $action == add ]]; then iptables -w -C INPUT "$@" 2>/dev/null || iptables -w -I INPUT 1 "$@"; else iptables -w -D INPUT "$@" 2>/dev/null || true; fi; }
start_tunnel() {
  load "$1"; (( LEGACY == 0 )) || exit 1
  local_has "$LOCAL" || { echo 'Локальный IP отсутствует'; exit 1; }
  modprobe ip_gre
  if ip link show "$DEV" >/dev/null 2>&1; then echo "Интерфейс $DEV уже существует"; exit 1; fi
  ip tunnel add "$DEV" mode gre local "$LOCAL" remote "$REMOTE" ttl 64
  trap 'rule del -p 47 -s "$REMOTE" -d "$LOCAL" -m comment --comment "$SERVICE" -j ACCEPT; rule del -i "$DEV" -s "$PEER" -d "$TUN_IP" -p icmp -m comment --comment "$SERVICE" -j ACCEPT; ip tunnel del "$DEV" 2>/dev/null || true' ERR
  ip addr add "$TUN_IP/30" dev "$DEV"
  ip link set "$DEV" mtu "$MTU" up
  rule add -p 47 -s "$REMOTE" -d "$LOCAL" -m comment --comment "$SERVICE" -j ACCEPT
  rule add -i "$DEV" -s "$PEER" -d "$TUN_IP" -p icmp -m comment --comment "$SERVICE" -j ACCEPT
  trap - ERR
}
stop_tunnel() {
  load "$1"; (( LEGACY == 0 )) || exit 1
  rule del -p 47 -s "$REMOTE" -d "$LOCAL" -m comment --comment "$SERVICE" -j ACCEPT
  rule del -i "$DEV" -s "$PEER" -d "$TUN_IP" -p icmp -m comment --comment "$SERVICE" -j ACCEPT
  ip tunnel del "$DEV" 2>/dev/null || true
}
case ${1:-} in --start) start_tunnel "$2"; exit;; --stop) stop_tunnel "$2"; exit;; esac
install_tunnel() {
  local role=$1 entry exitip net a b n base guess
  read -rp 'Имя туннеля (например nl1): ' NAME
  valid_name "$NAME" || { echo 'Имя: до 11 символов, латиница, цифры, _ и -'; return 1; }
  DEV=gre-$NAME; SERVICE=yovpn-gre-$NAME; CONF=$BASE/$NAME.conf
  if [[ -e $CONF || -e /etc/systemd/system/$SERVICE.service ]] || ip link show "$DEV" >/dev/null 2>&1; then echo 'Имя занято. Используйте существующий туннель через меню.'; return 1; fi
  read -rp 'Публичный IPv4 входа: ' entry; read -rp 'Публичный IPv4 выхода: ' exitip
  valid_ip "$entry" && valid_ip "$exitip" && [[ $entry != "$exitip" ]] || { echo 'Некорректные IP'; return 1; }
  if [[ $role == entry ]]; then LOCAL=$entry; REMOTE=$exitip; else LOCAL=$exitip; REMOTE=$entry; fi
  local_has "$LOCAL" || { echo 'Локальный IP не назначен интерфейсу. NAT-схема не поддерживается.'; return 1; }
  read -rp 'Подсеть GRE /30 (одинаковая на обоих серверах) [10.250.101.0]: ' net; net=${net:-10.250.101.0}; net=${net%/30}
  valid_ip "$net" || return 1
  base=${net%.*}; n=${net##*.}; n=$((10#$n)); (( n % 4 == 0 && n <= 252 )) || { echo 'Нужен адрес сети /30'; return 1; }
  [[ $net =~ ^10\. || $net =~ ^192\.168\. || $net =~ ^172\.(1[6-9]|2[0-9]|3[01])\. ]] || { echo 'Используйте частную подсеть RFC1918'; return 1; }
  a=$base.$((n+1)); b=$base.$((n+2))
  if ip -4 route show match "$net/30" | grep -v '^default ' | grep -q .; then echo 'Подсеть пересекается с существующим маршрутом'; return 1; fi
  if ip -4 route show root "$net/30" | grep -q .; then echo 'Подсеть уже используется'; return 1; fi
  if [[ $role == entry ]]; then TUN_IP=$a; PEER=$b; else TUN_IP=$b; PEER=$a; fi
  read -rp 'MTU [1476]: ' MTU; MTU=${MTU:-1476}; [[ $MTU =~ ^[0-9]{3,4}$ ]] && (( 10#$MTU >= 576 && 10#$MTU <= 1476 )) || return 1
  umask 077
  printf 'LOCAL=%s\nREMOTE=%s\nTUN_IP=%s\nPEER=%s\nDEV=%s\nMTU=%s\n' "$LOCAL" "$REMOTE" "$TUN_IP" "$PEER" "$DEV" "$MTU" > "$CONF" || return 1
  cat > /etc/systemd/system/$SERVICE.service <<UNIT
[Unit]
Description=YoVPN GRE $NAME
Wants=network-online.target
After=network-online.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$SELF --start $NAME
ExecStop=$SELF --stop $NAME
[Install]
WantedBy=multi-user.target
UNIT
  [[ -s /etc/systemd/system/$SERVICE.service ]] || return 1
  chmod 644 /etc/systemd/system/$SERVICE.service || return 1
  systemctl daemon-reload || return 1
  systemctl enable --now "$SERVICE" || { echo "Ошибка запуска; journalctl -u $SERVICE -n 40"; return 1; }
  ip -br addr show "$DEV"
}
choose() { local f; echo 'Доступные туннели:'; for f in "$BASE"/*.conf; do [[ -f $f ]] && basename "$f" .conf; done; if [[ -f /etc/yovpn-gre-rus1.conf && ! -f $BASE/rus1.conf ]]; then echo 'rus1 (версия 1.0)'; fi; read -rp 'Имя туннеля: ' NAME; load "$NAME"; }
check() { systemctl status "$SERVICE" --no-pager || true; ip -s link show "$DEV"; ping -I "$DEV" -c 10 -W 2 "$PEER" || true; }
mtu_test() { local size=$((MTU-28)); echo "Проверка IPv4 MTU $MTU, ICMP payload $size"; ping -I "$DEV" -M do -s "$size" -c 10 -W 2 "$PEER" || true; }
ensure_iperf() { command -v iperf3 >/dev/null && return 0; read -rp 'Установить iperf3? [y/N]: ' ans; [[ $ans == y || $ans == Y ]] || return 1; apt-get update && DEBIAN_FRONTEND=noninteractive apt-get install -y iperf3; }
speed_server() (
  ensure_iperf || exit 1
  local port=5201 tag="yovpn-test-$NAME-$$"
  if ss -H -ltn 'sport = :5201' | grep -q .; then echo 'TCP 5201 занят. Остановите существующий тестовый сервер или службу самостоятельно.'; exit 1; fi
  args=(-i "$DEV" -s "$PEER" -d "$TUN_IP" -p tcp --dport "$port" -m comment --comment "$tag" -j ACCEPT)
  trap 'rule del "${args[@]}"' EXIT
  trap 'exit 130' INT TERM
  rule add "${args[@]}" || exit 1
  echo 'Запустите тест на втором сервере. Ctrl+C для остановки.'
  timeout 600 iperf3 -s -B "$TUN_IP" -p "$port"
)
speed_client() { ensure_iperf || return 1; local duration streams; read -rp 'Длительность каждого направления, сек [30]: ' duration; duration=${duration:-30}; read -rp 'Количество TCP потоков [4]: ' streams; streams=${streams:-4}; [[ $duration =~ ^[0-9]{1,3}$ && $streams =~ ^[0-9]{1,2}$ ]] && ((10#$duration >= 1 && 10#$duration <= 240 && 10#$streams >= 1 && 10#$streams <= 16)) || return 1; echo 'Локальный → удалённый'; iperf3 -c "$PEER" -B "$TUN_IP" -P "$streams" -t "$duration" || return 1; echo 'Удалённый → локальный'; iperf3 -c "$PEER" -B "$TUN_IP" -P "$streams" -t "$duration" -R; }
remove_tunnel() { read -rp "Удалить $NAME? Введите YES: " ans; [[ $ans == YES ]] || return 0; systemctl disable --now "$SERVICE" || return 1; rm -f "/etc/systemd/system/$SERVICE.service" "$CONF"; if (( LEGACY )); then rm -f /usr/local/sbin/yovpn-gre-rus1; fi; systemctl daemon-reload; }
if [[ $(readlink -f "$0") != "$SELF" ]]; then install -m 700 "$0" "$SELF"; fi
while true; do
  cat <<MENU

========== YoVPN GRE Manager 2.0 ==========
1. Установить GRE — вход
2. Установить GRE — выход
3. Проверить туннель
4. Перезапустить туннель
5. Удалить туннель
6. Проверить MTU
7. Запустить сервер теста скорости
8. Проверить скорость в обе стороны
0. Выход
MENU
  read -rp 'Выберите действие: ' choice || exit 0
  case $choice in
    1) install_tunnel entry || echo 'Установка не завершена';;
    2) install_tunnel exit || echo 'Установка не завершена';;
    3) if choose; then check || true; fi;;
    4) if choose; then systemctl restart "$SERVICE" || true; fi;;
    5) if choose; then remove_tunnel || true; fi;;
    6) if choose; then mtu_test; fi;;
    7) if choose; then speed_server || true; fi;;
    8) if choose; then speed_client || true; fi;;
    0) exit 0;; *) echo 'Неверный выбор';;
  esac
done
