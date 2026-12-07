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
  unset VLESS_PORT
  source "$CONF"
  VLESS_PORT=${VLESS_PORT:-0}
  MTU=${MTU:-1476}; SERVICE="yovpn-gre-$NAME"
}
rule() { local action=$1; shift; if [[ $action == add ]]; then iptables -w -C INPUT "$@" 2>/dev/null || iptables -w -I INPUT 1 "$@"; else iptables -w -D INPUT "$@" 2>/dev/null || true; fi; }
port_rule() {
  local action=$1
  [[ ${VLESS_PORT:-0} != 0 ]] || return 0
  rule "$action" -i "$DEV" -s "$PEER" -d "$TUN_IP" -p tcp --dport "$VLESS_PORT" -m comment --comment "$SERVICE-vless" -j ACCEPT
}
valid_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
start_tunnel() {
  load "$1"; (( LEGACY == 0 )) || exit 1
  local_has "$LOCAL" || { echo 'Локальный IP отсутствует'; exit 1; }
  modprobe ip_gre
  if ip link show "$DEV" >/dev/null 2>&1; then echo "Интерфейс $DEV уже существует"; exit 1; fi
  ip tunnel add "$DEV" mode gre local "$LOCAL" remote "$REMOTE" ttl 64
  trap 'port_rule del; rule del -p 47 -s "$REMOTE" -d "$LOCAL" -m comment --comment "$SERVICE" -j ACCEPT; rule del -i "$DEV" -s "$PEER" -d "$TUN_IP" -p icmp -m comment --comment "$SERVICE" -j ACCEPT; ip tunnel del "$DEV" 2>/dev/null || true' ERR
  ip addr add "$TUN_IP/30" dev "$DEV"
  ip link set "$DEV" mtu "$MTU" up
  rule add -p 47 -s "$REMOTE" -d "$LOCAL" -m comment --comment "$SERVICE" -j ACCEPT
  rule add -i "$DEV" -s "$PEER" -d "$TUN_IP" -p icmp -m comment --comment "$SERVICE" -j ACCEPT
  port_rule add
  trap - ERR
}
stop_tunnel() {
  load "$1"; (( LEGACY == 0 )) || exit 1
  port_rule del
  rule del -p 47 -s "$REMOTE" -d "$LOCAL" -m comment --comment "$SERVICE" -j ACCEPT
  rule del -i "$DEV" -s "$PEER" -d "$TUN_IP" -p icmp -m comment --comment "$SERVICE" -j ACCEPT
  ip tunnel del "$DEV" 2>/dev/null || true
}
case ${1:-} in --start) start_tunnel "$2"; exit;; --stop) stop_tunnel "$2"; exit;; esac
auto_net() {
  local hash idx
  hash=$(printf '%s|%s' "$1" "$2" | sha256sum) || return 1
  idx=$((16#${hash:0:8} % 65536))
  printf '10.%d.%d.%d\n' "$((252 + idx / 16384))" "$((idx / 64 % 256))" "$((idx % 64 * 4))"
}
auto_mtu() {
  local route iface linkmtu cap pathmtu low high mid
  route=$(ip -4 route get "$REMOTE" from "$LOCAL") || return 1
  iface=$(awk '{for(i=1;i<NF;i++) if($i=="dev"){print $(i+1);exit}}' <<< "$route")
  [[ -n $iface && -r /sys/class/net/$iface/mtu ]] || return 1
  read -r linkmtu < "/sys/class/net/$iface/mtu"
  cap=$((linkmtu - 24))
  if (( cap > 1476 )); then cap=1476; fi
  pathmtu=$(awk '{for(i=1;i<NF;i++) if($i=="mtu" && $(i+1) ~ /^[0-9]+$/){print $(i+1);exit}}' <<< "$route")
  if [[ -n $pathmtu ]] && (( pathmtu - 24 < cap )); then cap=$((pathmtu - 24)); fi
  (( cap >= 576 )) || return 1
  if ! ping -4 -I "$LOCAL" -M do -s 572 -c 2 -W 1 "$REMOTE" >/dev/null 2>&1; then
    echo 'ICMP недоступен: MTU не подтверждён, используем стартовое значение до 1400' >&2
    if (( cap > 1400 )); then cap=1400; fi
    printf '%s\n' "$cap"
    return 0
  fi
  low=576; high=$cap
  while (( low < high )); do
    mid=$(((low+high+1)/2))
    if ping -4 -I "$LOCAL" -M do -s "$((mid-4))" -c 2 -W 1 "$REMOTE" >/dev/null 2>&1; then low=$mid; else high=$((mid-1)); fi
  done
  printf '%s\n' "$low"
}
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
  net=${YOVPN_GRE_SUBNET:-$(auto_net "$entry" "$exitip")} || return 1
  net=${net%/30}
  echo "Подсеть GRE: $net/30"
  valid_ip "$net" || return 1
  base=${net%.*}; n=${net##*.}; n=$((10#$n)); (( n % 4 == 0 && n <= 252 )) || { echo 'Нужен адрес сети /30'; return 1; }
  [[ $net =~ ^10\. || $net =~ ^192\.168\. || $net =~ ^172\.(1[6-9]|2[0-9]|3[01])\. ]] || { echo 'Используйте частную подсеть RFC1918'; return 1; }
  a=$base.$((n+1)); b=$base.$((n+2))
  local matches roots f reserved
  matches=$(ip -4 route show table all match "$net/30") || return 1
  roots=$(ip -4 route show table all root "$net/30") || return 1
  if grep -qvE '^(default |$)' <<< "$matches" || [[ -n $roots ]]; then
    echo 'Конфликт маршрутов. Укажите одинаковую свободную подсеть на обеих сторонах через YOVPN_GRE_SUBNET.'; return 1
  fi
  for f in "$BASE"/*.conf /etc/yovpn-gre-rus1.conf; do
    [[ -f $f ]] || continue
    reserved=$(awk -F= '$1=="TUN_IP"{print $2;exit}' "$f")
    if [[ $reserved == "$a" || $reserved == "$b" ]]; then
      echo "Подсеть зарезервирована в $f. Используйте одинаковый YOVPN_GRE_SUBNET на обеих сторонах."; return 1
    fi
  done
  if [[ $role == entry ]]; then TUN_IP=$a; PEER=$b; else TUN_IP=$b; PEER=$a; fi
  echo 'Определяем MTU маршрута...'
  MTU=$(auto_mtu) || { echo 'Не удалось определить MTU'; return 1; }
  echo "MTU GRE: $MTU"
  VLESS_PORT=0
  if [[ $role == exit ]]; then
    read -rp 'TCP порт существующего VLESS Inbound [0 — пропустить]: ' VLESS_PORT
    VLESS_PORT=${VLESS_PORT:-0}
    if [[ $VLESS_PORT != 0 ]]; then valid_port "$VLESS_PORT" || return 1; VLESS_PORT=$((10#$VLESS_PORT)); fi
  fi
  umask 077
  printf 'LOCAL=%s\nREMOTE=%s\nTUN_IP=%s\nPEER=%s\nDEV=%s\nMTU=%s\n' "$LOCAL" "$REMOTE" "$TUN_IP" "$PEER" "$DEV" "$MTU" > "$CONF" || return 1
  printf "VLESS_PORT=%s\n" "$VLESS_PORT" >> "$CONF" || return 1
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
  udp_args=(-i "$DEV" -s "$PEER" -d "$TUN_IP" -p udp --dport "$port" -m comment --comment "$tag" -j ACCEPT)
  trap 'rule del "${args[@]}"; rule del "${udp_args[@]}"' EXIT
  trap 'exit 130' INT TERM
  rule add "${args[@]}" || exit 1
  rule add "${udp_args[@]}" || exit 1
  echo 'Запустите тест на втором сервере. Ctrl+C для остановки.'
  timeout 600 iperf3 -s -B "$TUN_IP" -p "$port"
)
speed_client() { ensure_iperf || return 1; local duration streams; read -rp 'Длительность каждого направления, сек [30]: ' duration; duration=${duration:-30}; read -rp 'Количество TCP потоков [4]: ' streams; streams=${streams:-4}; [[ $duration =~ ^[0-9]{1,3}$ && $streams =~ ^[0-9]{1,2}$ ]] && ((10#$duration >= 1 && 10#$duration <= 240 && 10#$streams >= 1 && 10#$streams <= 16)) || return 1; echo 'Локальный → удалённый'; iperf3 -c "$PEER" -B "$TUN_IP" -P "$streams" -t "$duration" || return 1; echo 'Удалённый → локальный'; iperf3 -c "$PEER" -B "$TUN_IP" -P "$streams" -t "$duration" -R; }
remove_tunnel() { read -rp "Удалить $NAME? Введите YES: " ans; [[ $ans == YES ]] || return 0; systemctl disable --now "$SERVICE" || return 1; rm -f "/etc/systemd/system/$SERVICE.service" "$CONF"; if (( LEGACY )); then rm -f /usr/local/sbin/yovpn-gre-rus1; fi; systemctl daemon-reload; }
configure_port() {
  (( LEGACY == 0 )) || { echo 'Версия 1.0 не поддерживается'; return 1; }
  local new old tmp last
  last=${TUN_IP##*.}
  (( 10#$last % 4 == 2 )) || { echo 'Настройка Inbound выполняется только на сервере выхода'; return 1; }
  old=$VLESS_PORT
  read -rp "TCP порт Inbound [0 — удалить правило, текущий $old]: " new
  new=${new:-$old}
  if [[ $new != 0 ]]; then valid_port "$new" || return 1; new=$((10#$new)); fi
  [[ $new != "$old" ]] || { echo 'Без изменений'; return 0; }
  ip link show "$DEV" >/dev/null || { echo 'Сначала запустите туннель'; return 1; }
  tmp=$(mktemp "$BASE/.port.XXXXXX") || return 1
  if ! awk '!/^VLESS_PORT=/' "$CONF" > "$tmp" || ! printf 'VLESS_PORT=%s\n' "$new" >> "$tmp"; then rm -f "$tmp"; return 1; fi
  VLESS_PORT=$new
  if ! port_rule add; then rm -f "$tmp"; VLESS_PORT=$old; return 1; fi
  if ! mv -f "$tmp" "$CONF"; then port_rule del; VLESS_PORT=$old; rm -f "$tmp"; return 1; fi
  VLESS_PORT=$old; port_rule del; VLESS_PORT=$new
  echo "Сохранено. Адрес Inbound на этой стороне: $TUN_IP; TCP порт: $new"
  if [[ $new != 0 ]]; then ss -ltn "sport = :$new"; fi
}
if [[ $(readlink -f "$0") != "$SELF" ]]; then install -m 700 "$0" "$SELF"; fi
while true; do
  cat <<MENU

========== YoVPN GRE Manager 2.2 ==========
1. Установить GRE — вход
2. Установить GRE — выход
3. Проверить туннель
4. Перезапустить туннель
5. Удалить туннель
6. Проверить MTU
7. Запустить сервер теста скорости
8. Проверить скорость в обе стороны
9. Настроить TCP порт VLESS на существующем GRE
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
    9) if choose; then configure_port || echo "Настройка не завершена"; fi;;
    0) exit 0;; *) echo 'Неверный выбор';;
  esac
done
