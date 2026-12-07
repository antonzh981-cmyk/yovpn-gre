#!/usr/bin/env bash
set -euo pipefail
[[ $EUID == 0 ]] || { echo 'Run as root'; exit 1; }
SRC=/usr/local/bin/yovpn-gre
SELF=/usr/local/sbin/yovpn-gre-manager
[[ -f $SRC && -f $SELF ]] || { echo 'Установите и запустите GRE Manager 2.0 сначала'; exit 1; }
command -v python3 >/dev/null
TMP=$(mktemp)
trap 'rm -f "$TMP"' EXIT
python3 - "$SRC" "$TMP" <<'PY'
import sys
from pathlib import Path
s=Path(sys.argv[1]).read_text()
if 'YoVPN GRE Manager 2.1' in s:
    raise SystemExit('Версия 2.1 уже установлена')
def replace(a,b):
    global s
    if s.count(a)!=1: raise SystemExit('Неизвестная версия скрипта; изменений нет: '+a[:70])
    s=s.replace(a,b,1)
replace('  source "$CONF"','  unset VLESS_PORT\n  source "$CONF"\n  VLESS_PORT=${VLESS_PORT:-0}')
replace('start_tunnel() {', '''port_rule() {
  local action=$1
  [[ ${VLESS_PORT:-0} != 0 ]] || return 0
  rule "$action" -i "$DEV" -s "$PEER" -d "$TUN_IP" -p tcp --dport "$VLESS_PORT" -m comment --comment "$SERVICE-vless" -j ACCEPT
}
valid_port() { [[ $1 =~ ^[0-9]{1,5}$ ]] && (( 10#$1 >= 1 && 10#$1 <= 65535 )); }
start_tunnel() {''')
replace("trap 'rule del -p 47", "trap 'port_rule del; rule del -p 47")
replace('  trap - ERR\n}', '  port_rule add\n  trap - ERR\n}')
replace('stop_tunnel() {\n  load "$1"; (( LEGACY == 0 )) || exit 1','stop_tunnel() {\n  load "$1"; (( LEGACY == 0 )) || exit 1\n  port_rule del')
replace('  umask 077\n  printf', '''  VLESS_PORT=0
  if [[ $role == exit ]]; then
    read -rp 'TCP порт существующего VLESS Inbound [0 — пропустить]: ' VLESS_PORT
    VLESS_PORT=${VLESS_PORT:-0}
    if [[ $VLESS_PORT != 0 ]]; then valid_port "$VLESS_PORT" || return 1; VLESS_PORT=$((10#$VLESS_PORT)); fi
  fi
  umask 077
  printf''')
replace('  cat > /etc/systemd/system/$SERVICE.service <<UNIT','  printf "VLESS_PORT=%s\\n" "$VLESS_PORT" >> "$CONF" || return 1\n  cat > /etc/systemd/system/$SERVICE.service <<UNIT')
replace('if [[ $(readlink -f "$0") != "$SELF" ]];', '''configure_port() {
  (( LEGACY == 0 )) || { echo 'Версия 1.0 не поддерживается'; return 1; }
  local new old tmp
  old=$VLESS_PORT
  read -rp "TCP порт Inbound [0 — удалить правило, текущий $old]: " new
  new=${new:-$old}
  if [[ $new != 0 ]]; then valid_port "$new" || return 1; new=$((10#$new)); fi
  [[ $new != "$old" ]] || { echo 'Без изменений'; return 0; }
  ip link show "$DEV" >/dev/null || { echo 'Сначала запустите туннель'; return 1; }
  tmp=$(mktemp "$BASE/.port.XXXXXX") || return 1
  if ! awk '!/^VLESS_PORT=/' "$CONF" > "$tmp" || ! printf 'VLESS_PORT=%s\\n' "$new" >> "$tmp"; then rm -f "$tmp"; return 1; fi
  VLESS_PORT=$new
  if ! port_rule add; then rm -f "$tmp"; VLESS_PORT=$old; return 1; fi
  if ! mv -f "$tmp" "$CONF"; then port_rule del; VLESS_PORT=$old; rm -f "$tmp"; return 1; fi
  VLESS_PORT=$old; port_rule del; VLESS_PORT=$new
  echo "Сохранено. Адрес Inbound на этой стороне: $TUN_IP; TCP порт: $new"
  if [[ $new != 0 ]]; then ss -ltn "sport = :$new"; fi
}
if [[ $(readlink -f "$0") != "$SELF" ]];''')
replace('YoVPN GRE Manager 2.0','YoVPN GRE Manager 2.1')
replace('0. Выход\nMENU','9. Настроить TCP порт VLESS на существующем GRE\n0. Выход\nMENU')
replace('    0) exit 0;;','    9) if choose; then configure_port || echo "Настройка не завершена"; fi;;\n    0) exit 0;;')
Path(sys.argv[2]).write_text(s)
PY
bash -n "$TMP"
STAMP=$(date +%Y%m%d-%H%M%S)
cp -a "$SRC" "$SRC.bak-$STAMP"
cp -a "$SELF" "$SELF.bak-$STAMP"
install -m 700 "$TMP" "$SRC"
install -m 700 "$TMP" "$SELF"
echo 'YoVPN GRE Manager 2.1 установлен. Туннели не перезапускались.'
