#!/bin/bash
#
# Доступ к Instagram через статические DNS-записи: /etc/hosts и DNS Keenetic (ip host).
#
# Instagram в РФ заблокирован по IP. Скрипт находит крайние узлы Meta, до которых путь ещё открыт,
# и прописывает домены Instagram на них. Адреса собираются через несколько DoH-резолверов (Meta
# отвечает каждому резолверу своим диапазоном), проверяются настоящим запросом с этой машины и
# раскладываются по доменам. Записи снимают блокировку по IP; от блокировки по имени (SNI) нужен
# анти-DPI (zapret2, zapret, byeDPI и подобные) или VPN.
#
# Если DNS устройств перехватывает MagiTrickle, устройства получают ответы из его таблицы
# записей, а не из DNS роутера. С панелью mawg скрипт после применения и удаления сам просит
# её пересобрать эту таблицу; без mawg таблицу нужно обновить в панели MagiTrickle.
#
# Скрипт умеет находить такие записи (-s) и удалять их (-r).
#
# Зависимости: bash, curl и hexdump или od — как у dns-cheker.sh, но без base64.

if [ -t 1 ]; then
  red='\033[0;31m'
  green='\033[0;32m'
  yellow='\033[0;33m'
  plain='\033[0m'
else
  red=''; green=''; yellow=''; plain=''
fi

# Числовой формат всегда с точкой: в локали с запятой (ru_RU, de_DE) printf '%.1f' отвергает
# время как «invalid number», а сортировка чисел идёт по правилам локали
LC_ALL=C
export LC_ALL

# Домены веб-версии и приложения. hosts и ip host не умеют маски, поэтому имена перечислены явно;
# приложение на телефоне обращается и к другим именам (*.fna.fbcdn.net и подобным), заранее
# неизвестным, поэтому надёжнее всего перекрывается веб-версия и основные API.
# Внутренние имена вида instagram.c10r.* не прописываются: сертификат узла — только *.instagram.com
# (один уровень), для них он не совпадает никогда, клиенты их напрямую не запрашивают.
INSTAGRAM_DOMAINS=(
  "www.instagram.com"
  "instagram.com"
  "i.instagram.com"
  "b.i.instagram.com"
  "graph.instagram.com"
  "graphql.instagram.com"
  "gateway.instagram.com"
  "i-fallback.instagram.com"
  "edge-chat.instagram.com"
  "lookaside.instagram.com"
  "l.instagram.com"
  "static.cdninstagram.com"
  "scontent.cdninstagram.com"
  "scontent-arn2-1.cdninstagram.com"
  "scontent-hel3-1.cdninstagram.com"
  "scontent-fra3-1.cdninstagram.com"
  "static.xx.fbcdn.net"
  "scontent.xx.fbcdn.net"
  "scontent-arn2-1.xx.fbcdn.net"
)

# Основные домены: без них записи бессмысленны. Первым из них проверяется каждый адрес-кандидат.
MAIN_DOMAINS="www.instagram.com instagram.com"
MAIN_DOMAIN="www.instagram.com"

# Что считать записью Instagram при поиске и удалении: суффиксы домена (ловят и поддомены)
# и точные имена из старых списков, которые под эти суффиксы не попадают.
INSTAGRAM_SUFFIXES="instagram.com cdninstagram.com fbcdn.net igcdn.com"
INSTAGRAM_LEGACY="instagram.c10r.facebook.com dgw.c10r.facebook.com z-p42-chat-e2ee-ig.facebook.com"

# DoH-резолверы (RFC 8484) — тот же список, что в dns-cheker.sh. Meta отдаёт каждому резолверу
# «свой» диапазон адресов, поэтому опрашиваются все, а чьи ответы брать — можно выбрать.
DOH_SERVERS=(
  "https://dns.google/dns-query|Google"
  "https://cloudflare-dns.com/dns-query|Cloudflare"
  "https://dns.quad9.net/dns-query|Quad9"
  "https://dns.adguard-dns.com/dns-query|AdGuard"
  "https://dns.nextdns.io/dns-query|NextDNS"
  "https://doh.mullvad.net/dns-query|Mullvad"
  "https://common.dot.dns.yandex.net/dns-query|Яндекс"
  "https://dns.comss.one/dns-query|Comss"
  "https://freedns.controld.com/p0|ControlD"
  "https://doh.opendns.com/dns-query|OpenDNS"
  "https://xbox-dns.ru/dns-query|xbox-dns"
)

# Запасной список адресов (декабрь 2026): крайние узлы Meta, подтверждённые настоящими запросами
# из РФ. Первая строка — узлы, отдающие и сайт, и API, и CDN; вторая — узлы под конкретные имена.
# Дополняет ответы DoH, а если DoH молчит (или указан -o) — заменяет их.
FALLBACK_IPS=(
  "57.144.34.34" "57.144.222.34" "157.240.205.63" "31.13.72.172" "57.144.254.34" "57.144.254.192"
  "157.240.225.174" "57.144.110.192" "57.144.110.34" "57.144.244.34" "57.144.154.192" "31.13.72.53"
  "57.144.112.34" "157.240.0.63" "157.240.0.174" "57.144.244.192" "57.144.248.192" "57.144.248.34"
  "31.13.72.6" "31.13.72.12" "157.240.205.11" "157.240.205.21" "57.144.244.128"
)

HOSTS_FILE="/etc/hosts"
PARALLEL=4      # одновременных проверок адресов
CT=6            # таймаут подключения, сек
MAXT=15         # таймаут всего запроса, сек
MAX_TRIES=6     # сколько адресов перепробовать для одного домена

usage() {
  cat <<EOF
Использование: $(basename "$0") [опции]

Восстановление доступа к Instagram через статические DNS-записи: домены
Instagram прописываются в $HOSTS_FILE и в DNS Keenetic (ip host) с указанием
на крайний узел Meta, до которого провайдер ещё не закрыл путь.

Адреса скрипт собирает через несколько DoH-резолверов (Meta отвечает каждому
своим диапазоном), затем каждый проверяет с этой машины настоящим запросом и
раскладывает по доменам. Резолверы и адрес основного сайта выбираются
автоматически; при желании их можно задать флагами -d и -c.

Записи снимают блокировку по IP. От блокировки по имени (SNI) нужен анти-DPI
(zapret2, zapret, byeDPI и подобные) или VPN.

Опции:
  (без опций)          проверить адреса и применить (с подтверждением)
  -s, --status         показать записи Instagram в $HOSTS_FILE и DNS Keenetic,
                       а с MagiTrickle — его таблицу и совпадает ли она с записями роутера
  -r, --remove         удалить эти записи (в Keenetic — с сохранением конфигурации)
  -d, --dns СПИСОК     номера DoH-резолверов через запятую (например: 1,8);
                       по умолчанию используются все
  -c, --choose         выбрать адрес основного сайта вручную из списка рабочих
                       (по умолчанию берётся самый быстрый)
  -o, --offline        не спрашивать DoH, проверить только запасной список адресов
  -p, --parallel N     сколько адресов проверять одновременно (по умолчанию $PARALLEL;
                       на слабом роутере больше 4 не ставьте)
  -y, --yes            не задавать вопросов, применить сразу
  -h, --help           эта справка

Примеры:
  $(basename "$0")              # подобрать и прописать рабочие адреса
  $(basename "$0") -s           # что уже прописано
  $(basename "$0") -r           # убрать всё, что прописано для Instagram
  $(basename "$0") -c           # самому выбрать адрес для основного сайта
  $(basename "$0") -d 1,2,8 -y  # брать ответы Google, Cloudflare и Comss, без вопросов
  $(basename "$0") -o -y        # без DoH, по запасному списку
EOF
}

# ---------- Служебное ----------

uniq_lines() { awk '!seen[$0]++'; }
count_lines() { wc -l < "$1" | tr -d ' '; }

# Ответы, которые не могут быть адресом узла: приватные сети и заглушки провайдеров
is_usable_ip() {
  case $1 in
    0.*|10.*|127.*|169.254.*|172.1[6-9].*|172.2[0-9].*|172.3[01].*|192.168.*|195.208.0.1|195.208.1.1|213.87.0.1|198.105.244.228|198.105.254.228)
      return 1 ;;
  esac
  return 0
}

is_ig_domain() {
  local name="${1,,}" s
  for s in $INSTAGRAM_SUFFIXES; do
    if [ "$name" = "$s" ] || [[ "$name" == *."$s" ]]; then return 0; fi
  done
  for s in $INSTAGRAM_LEGACY "${INSTAGRAM_DOMAINS[@]}"; do
    [ "$name" = "$s" ] && return 0
  done
  return 1
}

has_keenetic() { command -v ndmc >/dev/null 2>&1; }

# ---------- Индикатор прогресса ----------
# Одна строка в терминале: «⠋ что делаю 17/39 (0:12)». Перерисовывается на месте, при завершении
# стирается. Показывается, только если stdout — терминал: в лог и пайп попадает чистый вывод.
#
# Каждая стадия получает свой каталог отметок $WORK/ticks-N: рабочие процессы оставляют в нём
# по файлу на выполненный элемент (создание файла атомарно, параллельные проверки не мешают друг
# другу). Индикатор и ожидание считают эти файлы. Старые каталоги не удаляются до конца работы:
# рабочие процессы предыдущей стадии могут ставить отметки ещё какое-то время.
#
# Спиннер останавливается сам, по исчезновению флага «работай». Ни kill, ни wait по фоновым
# заданиям здесь нет: в настоящем терминале bash печатает для них «wait_for: No record of process».

PROGRESS_PID=""
PROGRESS_DIR=""
PROGRESS_TOTAL=0
PROGRESS_SEQ=0

# Число отметок в каталоге текущей стадии
progress_count() {
  ls "$PROGRESS_DIR" 2>/dev/null | grep -v -c '^\.run$'
}

# Готовит новую стадию: свой каталог отметок. Вызывать до старта рабочих процессов.
# $1 — что делаю, $2 — сколько всего
progress_start() {
  PROGRESS_SEQ=$((PROGRESS_SEQ + 1))
  PROGRESS_DIR="$WORK/ticks-$PROGRESS_SEQ"
  rm -rf "$PROGRESS_DIR"; mkdir -p "$PROGRESS_DIR"
  PROGRESS_TOTAL=$2
  progress_resume "$1"
}

# Запускает перерисовку без очистки отметок: после паузы на печать строки или вопрос.
progress_resume() {
  [ -t 1 ] || return 0
  PROGRESS_LABEL=$1
  : > "$PROGRESS_DIR/.run"
  (
    trap - EXIT   # дочерний процесс не должен выполнять обработчик выхода главного
    frames=(⠋ ⠙ ⠹ ⠸ ⠼ ⠴ ⠦⠧⠇ ⠏)   # массив: смещение по символам, не по байтам
    t0=$SECONDS; n=0
    while [ -e "$PROGRESS_DIR/.run" ]; do
      t=$((SECONDS - t0))
      printf '\r\033[K%s %s %s/%s (%d:%02d)' "${frames[n % ${#frames[@]}]}" "$PROGRESS_LABEL" "$(progress_count)" "$PROGRESS_TOTAL" $((t / 60)) $((t % 60))
      n=$((n + 1))
      sleep 0.2
    done
  ) &
  PROGRESS_PID=$!
}

# Останавливает индикатор и стирает строку. Вызывается перед любым выводом, вопросом и при выходе.
progress_stop() {
  [ -n "$PROGRESS_PID" ] || return 0
  rm -f "$PROGRESS_DIR/.run"
  PROGRESS_PID=""
  [ -t 1 ] && printf '\r\033[K'
  return 0
}

# Отмечает один выполненный элемент текущей стадии
progress_tick() {
  : > "$PROGRESS_DIR/$1.$$"
}

# Запускает функцию $1 для каждой непустой строки stdin, не более $PARALLEL процессов сразу.
# Готовность узнаю по отметкам (рабочая функция ставит отметку через progress_tick), а не через
# wait. Функция ждёт, пока не будут отмечены все запущенные элементы; предел — время без единой
# новой отметки, с запасом больше таймаутов curl.
run_parallel() {
  local fn=$1 item started=0 base done_n idle=0
  base=$(progress_count)
  while read -r item; do
    [ -n "$item" ] || continue
    while [ $((started - ($(progress_count) - base))) -ge "$PARALLEL" ]; do
      sleep 0.2
    done
    "$fn" "$item" &
    started=$((started + 1))
  done
  while [ "$(($(progress_count) - base))" -lt "$started" ]; do
    idle=$((idle + 1))
    [ "$idle" -gt $((MAXT * 10 + CT * 10 + 100)) ] && break   # 0.2 с на шаг: тишина дольше таймаутов
    sleep 0.2
  done
  return 0
}

# ---------- DNS поверх HTTPS (RFC 8484, бинарный wireformat) ----------
# Тот же способ, что в dns-cheker.sh: запрос кодируется в base64url, ответ разбирается
# по байтам через hexdump или od.

# busybox od не знает GNU-флагов -An/-v/-tu1, поэтому при старте выбирается
# рабочий вариант из трёх (hexdump есть почти везде, классический od — фолбэк)
dump_hexdump() { hexdump -ve '1/1 "%u "'; }
dump_od_gnu()  { od -An -v -tu1 | tr -s ' \n' ' '; }
dump_od_classic() {
  # классический od -b: восьмеричные байты, колонка смещения и строки-повторы '*'
  od -b | awk '
    function oct(s,  i, v) { v = 0; for (i = 1; i <= length(s); i++) v = v * 8 + substr(s, i, 1); return v }
    $1 == "*" { for (i = 0; i < pn; i++) printf "%d ", prev[i]; next }
    NF >= 2   { pn = 0; for (i = 2; i <= NF; i++) { v = oct($i); printf "%d ", v; prev[pn++] = v } }
  '
}

DUMPER=""
detect_dumper() {
  local t
  t=$(printf '\200\377\001' | dump_hexdump 2>/dev/null)
  [ "$(echo $t)" = "128 255 1" ] && { DUMPER=dump_hexdump; return; }
  t=$(printf '\200\377\001' | dump_od_gnu 2>/dev/null)
  [ "$(echo $t)" = "128 255 1" ] && { DUMPER=dump_od_gnu; return; }
  t=$(printf '\200\377\001' | dump_od_classic 2>/dev/null)
  [ "$(echo $t)" = "128 255 1" ] && { DUMPER=dump_od_classic; return; }
}

# Сборка DNS-запроса (RFC 8484): домен -> base64url. Кодирование средствами bash, без утилиты
# base64: на стоковом OpenWrt её нет.
B64URL_ALPHABET="ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

domain_to_b64url() {
  local domain=$1 label j c i n a b d e out=""
  local -a codes=(18 52 1 0 0 1 0 0 0 0 0 0)   # заголовок: ID, RD=1, QDCOUNT=1
  local IFS='.'
  for label in $domain; do
    [ -n "$label" ] || continue
    codes+=("${#label}")
    for ((j = 0; j < ${#label}; j++)); do
      printf -v c '%d' "'${label:j:1}"   # ASCII-код символа метки
      codes+=("$c")
    done
  done
  codes+=(0 0 1 0 1)   # корень, QTYPE=A, QCLASS=IN
  # тройки байтов -> четвёрки символов; у неполной тройки четвёрка короче, наполнение '=' не нужно
  for ((i = 0; i < ${#codes[@]}; i += 3)); do
    n=$(( (codes[i] << 16) | (${codes[i + 1]:-0} << 8) | ${codes[i + 2]:-0} ))
    a=$(( n >> 18 )); b=$(( (n >> 12) & 63 )); d=$(( (n >> 6) & 63 )); e=$(( n & 63 ))
    out+="${B64URL_ALPHABET:a:1}${B64URL_ALPHABET:b:1}"
    [ $((i + 1)) -lt ${#codes[@]} ] && out+="${B64URL_ALPHABET:d:1}"
    [ $((i + 2)) -lt ${#codes[@]} ] && out+="${B64URL_ALPHABET:e:1}"
  done
  printf '%s' "$out"
}

# Разбор DNS-ответа из файла: выставляет P_RCODE, P_ANCOUNT, P_IPS (IP через пробел)
parse_response() {
  local bytes arr n pos a len type rdlen
  P_RCODE=""; P_ANCOUNT=0; P_IPS=""
  # при полной неудаче curl может вообще не создать файл с телом ответа
  [ -f "$1" ] || return
  bytes=$($DUMPER < "$1")
  [ -z "$(echo $bytes)" ] && return
  arr=($bytes)
  n=${#arr[@]}
  [ "$n" -lt 12 ] && return
  P_RCODE=$(( arr[3] % 16 ))
  P_ANCOUNT=$(( arr[6] * 256 + arr[7] ))
  # пропуск секции Question: QNAME (метки до нуля) + QTYPE + QCLASS
  pos=12
  while [ "$pos" -lt "$n" ]; do
    len=${arr[pos]}
    [ "$len" = "0" ] && { pos=$((pos + 1)); break; }
    [ "$len" -ge 192 ] && { pos=$((pos + 2)); break; }   # указатель сжатия
    pos=$((pos + len + 1))
  done
  pos=$((pos + 4))
  # обход Answer-записей: имя (возможно указатель), TYPE, CLASS, TTL, RDLENGTH, RDATA
  a=0
  while [ "$a" -lt "$P_ANCOUNT" ] && [ $((pos + 10)) -le "$n" ]; do
    if [ "${arr[pos]}" -ge 192 ]; then
      pos=$((pos + 2))
    else
      while [ "$pos" -lt "$n" ] && [ "${arr[pos]}" != "0" ]; do
        pos=$((pos + ${arr[pos]} + 1))
      done
      [ "$pos" -lt "$n" ] && pos=$((pos + 1))
    fi
    [ $((pos + 10)) -gt "$n" ] && break
    type=$(( arr[pos] * 256 + arr[pos + 1] ))
    rdlen=$(( arr[pos + 8] * 256 + arr[pos + 9] ))
    pos=$((pos + 10))
    if [ "$type" = "1" ] && [ "$rdlen" = "4" ] && [ $((pos + 4)) -le "$n" ]; then
      P_IPS+="${arr[pos]}.${arr[pos + 1]}.${arr[pos + 2]}.${arr[pos + 3]} "
    fi
    pos=$((pos + rdlen))
    a=$((a + 1))
  done
}

# ---------- Проверка адресов ----------

# Один настоящий запрос: SNI с именем домена, проверка сертификата, HTTP-ответ.
# Печатает: «код_завершения_curl http-код время_TCP полное_время»
check_ip() {
  local out rc
  out=$(curl -s $INSECURE -o /dev/null -w '%{http_code} %{time_connect} %{time_total}' \
        --connect-timeout "$CT" -m "$MAXT" --resolve "$1:443:$2" "https://$1/" 2>/dev/null); rc=$?
  # 77 — в системе нет корневых сертификатов; дальше проверяем без проверки сертификата
  if [ "$rc" -eq 77 ]; then
    INSECURE="-k"
    if [ ! -e "$WORK/insecure" ]; then
      touch "$WORK/insecure"
      echo -e "${yellow}В системе нет корневых сертификатов (ca-bundle): проверка сертификата отключена.${plain}" >&2
    fi
    check_ip "$1" "$2"
    return
  fi
  echo "$rc ${out%% *} ${out#* }"
}

# Рабочий ответ для домена: получен любой HTTP-ответ (CDN-узлы на «/» отдают 404);
# для основного сайта нужен настоящий ответ сервера
result_ok() {  # $1=домен $2=код_curl $3=http-код
  [ "$2" -eq 0 ] || return 1
  case $1 in
    www.instagram.com|instagram.com)
      case $3 in 2??|3??) return 0 ;; *) return 1 ;; esac ;;
  esac
  return 0
}

sni_probe() {  # $1=ip → в $RESULT_FILE «ip код_curl http-код время_TCP полное_время»
  echo "$1 $(check_ip "$MAIN_DOMAIN" "$1")" >> "$RESULT_FILE"
  progress_tick "$1"
}

# $1 — номер резолвера. Сначала один запрос по основному домену: не ответил — резолвер недоступен,
# остальные вопросы не задаются. Остальные домены идут пачкой по одному соединению.
# Результат: в $DOH_FILE строки «номер домен ip», в $DOH_STAT —
# «номер ok|silent число_адресов_основного первый_адрес»
doh_job() {
  local i=$1 url name srv d n=0 rc ip
  srv="${DOH_SERVERS[i]}"; url="${srv%|*}"; name="${srv#*|}"
  local -a args=()
  curl -s --connect-timeout "$CT" -m "$MAXT" -H "accept: application/dns-message" \
       -o "$WORK/dns_${i}_0" "$url?dns=$(domain_to_b64url "$MAIN_DOMAIN")" 2>/dev/null; rc=$?
  parse_response "$WORK/dns_${i}_0"
  if [ -z "$P_RCODE" ]; then
    echo "$i silent 0 -" >> "$DOH_STAT"
    : > "$WORK/doh_done_$i"; progress_tick "doh$i"
    : > "$WORK/doh_bulk_$i"   # второго запроса не будет: отметка о завершении нужна сразу
    return
  fi
  echo "$i ok $(for ip in $P_IPS; do echo "$ip"; done | sort -u | wc -l | tr -d ' ') ${P_IPS%% *}" >> "$DOH_STAT"
  # строку сводки можно печатать уже сейчас: ответ по основному домену получен. Остальные имена
  # резолвер доносит вторым запросом, на сводку они не влияют
  : > "$WORK/doh_done_$i"; progress_tick "doh$i"
  for ip in $P_IPS; do
    is_usable_ip "$ip" && echo "$i $MAIN_DOMAIN $ip" >> "$DOH_FILE"
  done
  for d in "${INSTAGRAM_DOMAINS[@]}"; do
    [ "$d" = "$MAIN_DOMAIN" ] && continue
    n=$((n + 1))
    args+=(-o "$WORK/dns_${i}_$n" "$url?dns=$(domain_to_b64url "$d")")
  done
  # Все имена спрашиваются параллельно: пачка занимает время самого медленного запроса, а не сумму.
  # Последовательно 18 запросов к подтормаживающему резолверу шли больше минуты.
  curl -s -Z --parallel-max 18 --connect-timeout "$CT" -m "$MAXT" -H "accept: application/dns-message" "${args[@]}" 2>/dev/null
  n=0
  for d in "${INSTAGRAM_DOMAINS[@]}"; do
    [ "$d" = "$MAIN_DOMAIN" ] && continue
    n=$((n + 1))
    parse_response "$WORK/dns_${i}_$n"
    for ip in $P_IPS; do
      is_usable_ip "$ip" && echo "$i $d $ip" >> "$DOH_FILE"
    done
  done
  : > "$WORK/doh_bulk_$i"   # все имена спрослены
}

# Строка сводки для резолвера $1 — по данным из $DOH_STAT и $DOH_FILE
doh_summary_line() {
  local i=$1 name state n first
  name="${DOH_SERVERS[i]#*|}"
  read -r _ state n first _ < <(awk -v i="$i" '$1 == i' "$DOH_STAT")
  case $state in
    ok)
      if [ "${n:-0}" -eq 0 ]; then
        printf '  [%d] %-10s    нет A-записей
' "$((i + 1))" "$name"
      else
        printf '  [%d] %-10s %3d адресов   %s → %s
' "$((i + 1))" "$name" "$n" "$MAIN_DOMAIN" "$first"
      fi ;;
    silent)
      printf '  [%d] %-10s    не ответил
' "$((i + 1))" "$name" ;;
    *)
      printf '  [%d] %-10s    не ответил
' "$((i + 1))" "$name" ;;
  esac
}

# Адреса домена из ответов выбранных резолверов, в порядке списка резолверов
# (в $DOH_SELECT по одному номеру в строке)
doh_ips() {
  awk -v d="$1" 'NR == FNR { sel[$1] = 1; next } ($1 in sel) && $2 == d { print $1, $3 }' "$DOH_SELECT" "$DOH_FILE" \
    | sort -n | awk '{ print $2 }' | uniq_lines
}

# Имена резолверов, отдавших адрес (через запятую)
ip_sources() {
  local i out="" name
  for i in $(awk -v ip="$1" '$3 == ip { print $1 }' "$DOH_FILE" | uniq_lines); do
    name="${DOH_SERVERS[i]#*|}"
    out="${out:+$out, }$name"
  done
  echo "$out"
}

# Подбирает рабочий адрес для домена: сначала ответы DoH для него (только те адреса, что уже
# откликнулись), затем выбранный для основного сайта узел, затем остальные откликнувшиеся.
# Первый прошедший проверку адрес выигрывает. У чужого узла сертификат может не совпасть с именем,
# поэтому каждая пара «домен адрес» проверяется настоящим запросом.
pick_ip() {
  local domain=$1 ip tried=0 rc code seen=" "
  if [ "$domain" = "$MAIN_DOMAIN" ]; then
    echo "$MAIN_IP"
    return 0
  fi
  for ip in $(doh_ips "$domain" | awk 'NR == FNR { ok[$1] = 1; next } ($0 in ok)' "$ALIVE_FILE" -) $MAIN_IP $(cat "$FULL_FILE") $(cat "$EDGE_FILE"); do
    case $seen in *" $ip "*) continue ;; esac
    seen="$seen$ip "
    tried=$((tried + 1))
    [ "$tried" -gt "$MAX_TRIES" ] && break
    read -r rc code _ < <(check_ip "$domain" "$ip")
    result_ok "$domain" "$rc" "$code" && { echo "$ip"; return 0; }
  done
  return 1
}

# ---------- /etc/hosts ----------

# Строки hosts с записями Instagram: «номер_строки ip имена…»
hosts_find() {
  [ -r "$HOSTS_FILE" ] || return 0
  local n=0 line ip name
  local -a F
  while IFS= read -r line || [ -n "$line" ]; do
    n=$((n + 1))
    line=${line%$'\r'}
    case "$line" in \#*) continue ;; esac
    read -r -a F <<< "$line"
    [ ${#F[@]} -ge 2 ] || continue
    ip=${F[0]}
    for name in "${F[@]:1}"; do
      is_ig_domain "$name" && { echo "$n $ip ${F[*]:1}"; break; }
    done
  done < "$HOSTS_FILE"
}

# Перезаписывает hosts без строк с доменами Instagram и добавляет в конец переданные строки «ip домен».
# Вызов без аргументов просто удаляет записи.
hosts_apply() {
  local tmp="$WORK/hosts" numbers=() entry
  while read -r n _; do numbers+=("$n"); done < <(hosts_find)
  [ ${#numbers[@]} -gt 0 ] || numbers=(0)
  awk -v del="${numbers[*]}" 'BEGIN { n = split(del, a, " "); for (i = 1; i <= n; i++) d[a[i]] = 1 } !(NR in d)' \
      "$HOSTS_FILE" > "$tmp" 2>/dev/null || true
  for entry in "$@"; do
    echo "$entry" >> "$tmp"
  done
  cat "$tmp" > "$HOSTS_FILE" || { echo -e "${red}Не удалось записать $HOSTS_FILE (файловая система только для чтения?).${plain}"; return 1; }
}

# ---------- DNS Keenetic ----------

# Статические DNS-записи Instagram: по одной паре «домен ip» в строке.
# Команды show ip host в CLI Keenetic нет, записи берутся из show running-config.
keenetic_find() {
  has_keenetic || return 0
  local name ip
  while read -r name ip; do
    is_ig_domain "$name" && echo "$name $ip"
  done < <(ndmc -c "show running-config" 2>/dev/null | awk '$1 == "ip" && $2 == "host" && NF >= 4 {print $3, $4}')
}

# Снимает записи Instagram: по найденным парам «домен ip» и по всем известным именам —
# вдруг в конфиге есть запись, которую не удалось распознать. Конфигурацию не сохраняет.
keenetic_forget() {
  local entry name ip
  for entry in "$@"; do
    name=${entry% *}; ip=${entry#* }
    ndmc -c "no ip host $name $ip" >/dev/null 2>&1
  done
  for name in $INSTAGRAM_LEGACY "${INSTAGRAM_DOMAINS[@]}"; do
    ndmc -c "no ip host $name" >/dev/null 2>&1
  done
}

# Аргументы — пары «домен ip». Сохраняет конфигурацию, только если Keenetic принял все записи.
keenetic_apply() {
  local entry name ip out fail=0
  for entry in "$@"; do
    name=${entry% *}; ip=${entry#* }
    out=$(ndmc -c "ip host $name $ip" 2>&1)
    case $out in
      *error*|*Error*)
        echo -e "${red}Keenetic отклонил запись $name: $out${plain}"
        fail=$((fail + 1)) ;;
    esac
  done
  if [ "$fail" -eq 0 ]; then
    ndmc -c "system configuration save" >/dev/null 2>&1
    echo -e "${green}Готово! Записи Instagram добавлены в DNS Keenetic и конфигурация сохранена.${plain}"
  else
    echo -e "${red}Keenetic отклонил $fail записей из $#, конфигурацию не сохраняю.${plain}"
  fi
}

# ---------- MagiTrickle ----------
# Если на роутере стоит MagiTrickle, DNS-запросы устройств перенаправляются на его dns-proxy
# (NAT: порт 53 -> другой порт), и он отвечает из собственной таблицы hosts раньше, чем резолвер
# роутера. Записи роутера до устройств в этом случае не доходят, пока таблица не обновлена.
# С панелью mawg (v0.9.5 и новее) таблицу ведёт она: достаточно попросить — флаг-файл, и mawg
# пересоберёт таблицу из записей роутера (без просьбы она делает это раз в 5 минут).
# Без mawg таблицу придётся обновить руками в панели MagiTrickle.

MAWG_FLAG="/tmp/mawg-dns-resync"   # флаг-файл mawg: увидев его, панель пересобирает таблицу
MT_WAIT=50                         # сколько секунд ждать обновления таблицы после просьбы

# Порт, на который перенаправлен 53; пусто, если перенаправления нет
mt_port() {
  iptables -t nat -S 2>/dev/null | grep -E -- "--dport 53 -j DNAT" | grep -oE "to-destination :[0-9]+" \
    | awk '{ print $2 }' | tr -d ':' | head -n 1
}

# Записи Instagram из таблицы MagiTrickle: по паре «домен ip» в строке.
# Код возврата 2 — таблица недоступна (MagiTrickle без веб-сервера или с авторизацией);
# статус передаётся кодом, потому что функцию вызывают через $(...) — переменную не вернуть
mt_find() {
  local body name ip port
  # порт веб-сервера MagiTrickle — из его конфига, если читается; иначе стандартный 8080
  port=$(grep -A8 "^  httpWeb:" /opt/var/lib/magitrickle/config.yaml 2>/dev/null | grep -m1 "port:" | awk '{print $2}')
  body=$(curl -s --max-time 4 "http://127.0.0.1:${port:-8080}/api/v1/dns/hosts" 2>/dev/null) || return 2
  case $body in *'"hosts"'*) ;; *) return 2 ;; esac
  printf '%s' "$body" | grep -oE '\{"name":"[^"]+","address":"[^"]+"\}' \
    | sed -E 's/^.*"name":"([^"]+)","address":"([^"]+)".*/\1 \2/' \
    | while read -r name ip; do
        is_ig_domain "$name" && echo "$name $ip"
      done
  return 0
}

has_mawg() { command -v mawg >/dev/null 2>&1 || [ -x /usr/bin/mawg ] || [ -x /opt/bin/mawg ]; }

# Какие пары «домен ip» записей Instagram должны быть в таблице MagiTrickle: mawg переносит
# в неё записи Keenetic, а без Keenetic — строки hosts
mt_expected() {
  local line name ip
  if has_keenetic; then
    keenetic_find
    return
  fi
  while read -r _ line; do
    ip=${line%% *}
    for name in ${line#* }; do is_ig_domain "$name" && echo "$name $ip"; done
  done < <(hosts_find)
}

# Сверка таблицы MagiTrickle с записями роутера. Код возврата: 0 — совпадает, 1 — расходится,
# 2 — таблица недоступна
mt_state() {
  local mt
  mt=$(mt_find) || return 2
  [ "$(echo "$mt" | grep . | sort)" = "$(mt_expected | grep . | sort)" ]
}

# Просит mawg пересобрать таблицу MagiTrickle и ждёт результата. Вызывается после изменения
# записей: без этого устройства получают старые адреса из таблицы до следующей пересборки.
mt_resync() {
  local port waited=0 mt
  port=$(mt_port)
  [ -n "$port" ] || return 0   # MagiTrickle не перехватывает DNS — устройства и так получают записи роутера
  if ! has_mawg; then
    echo -e "${yellow}DNS устройств отвечает MagiTrickle (dns-proxy :$port), а mawg не установлен: его таблицу нужно обновить вручную в панели MagiTrickle.${plain}"
    return 0
  fi
  if ! mt=$(mt_find); then
    echo -e "${yellow}DNS устройств отвечает MagiTrickle (dns-proxy :$port); его таблица недоступна (включена авторизация?) — проверьте её в панели MagiTrickle.${plain}"
    return 0
  fi
  : > "$MAWG_FLAG"
  progress_start "жду, пока mawg пересоберёт таблицу MagiTrickle" "$MT_WAIT"
  while [ "$waited" -lt "$MT_WAIT" ]; do
    if mt_state; then
      progress_stop
      echo -e "${green}Таблица MagiTrickle обновлена: устройства получают новые адреса (кэш DNS на самих устройствах живёт до 5 минут).${plain}"
      return 0
    fi
    sleep 3; waited=$((waited + 3))
    for _ in 1 2 3; do progress_tick "$waited.$_"; done
  done
  progress_stop
  echo
  echo -e "${yellow}Таблица MagiTrickle за $MT_WAIT с не обновилась. mawg пересоберёт её сам в течение 5 минут; сразу — кнопка «Синхронизировать MT» в «Локальных записях» mawg (нужен mawg v0.9.5 или новее).${plain}"
  echo "  сейчас в таблице:"
  echo "$mt" | sed 's/^/    /'
}

# ---------- Поиск записей ----------

# Заполняет FOUND_HOSTS («ip имена…»), FOUND_KEENETIC («домен ip») и FOUND_COUNT. Вызывать прямо,
# не через $(...): массивы, заполненные в подпроцессе, обратно не возвращаются.
find_entries() {
  FOUND_HOSTS=(); FOUND_KEENETIC=()
  local line
  while read -r _ line; do [ -n "$line" ] && FOUND_HOSTS+=("$line"); done < <(hosts_find)
  while read -r line; do [ -n "$line" ] && FOUND_KEENETIC+=("$line"); done < <(keenetic_find)
  FOUND_COUNT=$(( ${#FOUND_HOSTS[@]} + ${#FOUND_KEENETIC[@]} ))
}

print_found() {
  local line
  if [ ${#FOUND_HOSTS[@]} -gt 0 ]; then
    echo -e "${yellow}$HOSTS_FILE:${plain}"
    for line in "${FOUND_HOSTS[@]}"; do echo -e "  ${yellow}$line${plain}"; done
  fi
  if [ ${#FOUND_KEENETIC[@]} -gt 0 ]; then
    echo -e "${yellow}DNS Keenetic (ip host):${plain}"
    for line in "${FOUND_KEENETIC[@]}"; do echo -e "  ${yellow}$line${plain}"; done
  fi
}

show_status() {
  local mt rc port
  find_entries
  echo -e "${green}Записи Instagram:${plain}"
  if [ "$FOUND_COUNT" -eq 0 ]; then
    echo "  в $HOSTS_FILE$(has_keenetic && echo ' и DNS Keenetic') записей не найдено"
  else
    print_found
    echo "  всего: $FOUND_COUNT"
  fi
  port=$(mt_port)
  if [ -z "$port" ]; then
    return 0
  fi
  # устройства получают то, что в таблице MagiTrickle: показывается она и её сверка с записями роутера
  mt=$(mt_find); rc=$?
  if [ "$rc" -ne 0 ]; then
    echo -e "${yellow}DNS устройств отвечает MagiTrickle (dns-proxy :$port); его таблица недоступна (включена авторизация?).${plain}"
  elif [ -n "$mt" ]; then
    echo -e "${yellow}Таблица MagiTrickle (dns-proxy :$port) — её получают устройства:${plain}"
    echo "$mt" | sed 's/^/  /'
  else
    echo -e "${yellow}Таблица MagiTrickle (dns-proxy :$port): записей Instagram в ней нет${plain}"
  fi
  [ "$rc" -eq 0 ] || return 0
  if mt_state; then
    echo -e "${green}Таблица MagiTrickle совпадает с записями роутера.${plain}"
  else
    echo -e "${yellow}Таблица MagiTrickle расходится с записями роутера — устройства получают её. С mawg она пересобирается сама (раз в 5 минут); без mawg обновите её в панели MagiTrickle.${plain}"
  fi
}

# ---------- Применение ----------

# Опрашивает все DoH-резолверы, печатает сводку и заполняет $DOH_SELECT — номера резолверов,
# чьи ответы использовать. Строки печатаются по мере готовности резолверов, строго в порядке
# списка, чтобы параллельные ответы не смешивались; пока кто-то не ответил, виден счётчик.
collect_doh() {
  local i name answer idx raw n printed=0
  local -a numbers=()
  doh_pids=()
  : > "$DOH_FILE"; : > "$DOH_STAT"
  rm -f "$WORK"/doh_done_* "$WORK"/doh_bulk_*
  # индикатор (и каталог отметок) запускается до рабочих процессов: иначе резолверы,
  # ответившие мгновенно, ставят отметку в ещё не существующий каталог
  progress_start "спрашиваю DoH-резолверы" "${#DOH_SERVERS[@]}"
  for i in "${!DOH_SERVERS[@]}"; do
    doh_job "$i" &
    doh_pids+=("$!")
  done
  printed=0
  while [ "$printed" -lt "${#DOH_SERVERS[@]}" ]; do
    # печатаю подряд готовые строки с начала списка; на первом ещё не готовом останавливаюсь,
    # чтобы параллельные ответы не опережали друг друга
    while [ "$printed" -lt "${#DOH_SERVERS[@]}" ] && [ -e "$WORK/doh_done_$printed" ]; do
      progress_stop
      doh_summary_line "$printed"
      printed=$((printed + 1))
      [ "$printed" -lt "${#DOH_SERVERS[@]}" ] && progress_resume "спрашиваю DoH-резолверы"
    done
    [ "$printed" -ge "${#DOH_SERVERS[@]}" ] && break
    sleep 1
  done
  progress_stop
  # рабочие процессы резолверов здесь не ждутся: ответы по основному домену к этому моменту
  # получены и напечатаны, а вторые запросы (остальные имена) нужны только для подбора адресов

  # по умолчанию используются все резолверы; ограничить можно флагом -d
  # в $DOH_SELECT номера с нуля — как в $DOH_FILE
  : > "$DOH_SELECT"
  if [ -z "${DNS_LIST// /}" ]; then
    for i in "${!DOH_SERVERS[@]}"; do echo "$i"; done > "$DOH_SELECT"
    return
  fi
  # проверка введённых номеров: каждый должен быть в списке
  raw="$DNS_LIST"
  for idx in ${DNS_LIST//,/ }; do
    case $idx in ''|*[!0-9]*) DNS_LIST=""; break ;; esac
    [ "$idx" -ge 1 ] && [ "$idx" -le "${#DOH_SERVERS[@]}" ] || { DNS_LIST=""; break; }
    numbers+=($((idx - 1)))
  done
  if [ ${#numbers[@]} -eq 0 ]; then
    echo -e "${red}Неверный список резолверов: «$raw», используются все.${plain}"
    for i in "${!DOH_SERVERS[@]}"; do echo "$i"; done > "$DOH_SELECT"
    return
  fi
  printf '%s\n' "${numbers[@]}" | uniq_lines > "$DOH_SELECT"
}

# Раскладывает все домены без проверки: ответ DoH, иначе первый откликнувшийся узел
force_map() {
  local domain ip
  : > "$MAP_FILE"
  for domain in "${INSTAGRAM_DOMAINS[@]}"; do
    ip=$(doh_ips "$domain" | head -n 1)
    [ -n "$ip" ] || ip=$(head -n 1 "$FULL_FILE")
    [ -n "$ip" ] || ip=$(head -n 1 "$EDGE_FILE")
    echo "$ip $domain" >> "$MAP_FILE"
  done
}

heal() {
  local domain ip n answer i src mt
  local -a ENTRIES KEENETIC_ENTRIES CHOICES

  find_entries
  [ "$FOUND_COUNT" -eq 0 ] || echo -e "${yellow}Найдены старые записи Instagram ($FOUND_COUNT шт.), они будут заменены. Посмотреть: bash $0 -s${plain}"

  echo -e "${green}Шаг 1 из 3. Спрашиваю адреса у DoH-резолверов...${plain}"
  : > "$DOH_FILE"; : > "$DOH_SELECT"
  if [ "$OFFLINE" -eq 0 ]; then
    collect_doh
    [ -s "$DOH_FILE" ] || echo -e "${yellow}  DoH не дал адресов — остаётся запасной список (${#FALLBACK_IPS[@]} адресов).${plain}"
  else
    echo "  пропуск (−o): работаю по запасному списку (${#FALLBACK_IPS[@]} адресов)"
  fi

  # дожидаюсь вторых запросов резолверов (остальные имена): их ответы нужны для пула и подбора.
  # Жду не процессы, а файлы-отметки doh_bulk_N: рабочий процесс создаёт такой файл своим
  # последним действием. wait по уже завершённому заданию в настоящем терминале печатает
  # «wait_for: No record of process». Предел времени — с запасом больше таймаута curl.
  if [ "$OFFLINE" -eq 0 ] && [ "${#doh_pids[@]}" -gt 0 ]; then
    progress_start "дожидаюсь ответов DoH-резолверов" "${#doh_pids[@]}"
    waited=0
    while [ "$waited" -lt $((MAXT * 4 + 10)) ]; do
      left=0
      for i in "${!DOH_SERVERS[@]}"; do
        if [ -e "$WORK/doh_bulk_$i" ]; then
          [ -e "$PROGRESS_DIR/b$i" ] || progress_tick "b$i"
        else
          left=$((left + 1))
        fi
      done
      [ "$left" -eq 0 ] && break
      sleep 1; waited=$((waited + 1))
    done
    progress_stop
  fi

  # пул проверки — ответы только выбранных резолверов плюс запасной список
  awk 'NR == FNR { sel[$1] = 1; next } $1 in sel { print $3 }' "$DOH_SELECT" "$DOH_FILE" | uniq_lines > "$POOL_FILE"
  printf '%s\n' "${FALLBACK_IPS[@]}" >> "$POOL_FILE"
  uniq_lines < "$POOL_FILE" > "$POOL_FILE.u"; mv "$POOL_FILE.u" "$POOL_FILE"

  echo -e "${green}Шаг 2 из 3. Проверяю $(count_lines "$POOL_FILE") адресов настоящим запросом к $MAIN_DOMAIN...${plain}"
  : > "$RESULT_FILE"
  progress_start "проверяю адреса" "$(count_lines "$POOL_FILE")"
  run_parallel sni_probe < "$POOL_FILE"
  progress_stop
  # Адреса, установившие TCP, но не успевшие по времени, повторяю по одному: при параллельных
  # проверках на слабом роутере ответ может не успеть. Адрес без ответа на SYN — мёртвый, его не трогаю.
  if [ "$PARALLEL" -gt 1 ]; then
    awk '$2 == 28 && $4 + 0 > 0 { print $1 }' "$RESULT_FILE" > "$RETRY_FILE"
    if [ -s "$RETRY_FILE" ]; then
      echo -e "${yellow}  $(count_lines "$RETRY_FILE") адресов не успели ответить при параллельной проверке, перепроверяю по одному...${plain}"
      progress_start "перепроверяю" "$(count_lines "$RETRY_FILE")"
      n=$PARALLEL; PARALLEL=1; run_parallel sni_probe < "$RETRY_FILE"; PARALLEL=$n
      progress_stop
    fi
  fi
  # остаётся последний результат по каждому адресу
  awk '{ r[$1] = $0 } END { for (i in r) print r[i] }' "$RESULT_FILE" > "$LAST_FILE"
  awk '$2 == 0 { print $1 }' "$LAST_FILE" > "$ALIVE_FILE"
  awk '$2 == 0 && $3 ~ /^[23][0-9][0-9]$/ { print $5, $1 }' "$LAST_FILE" | sort -n | awk '{ print $2 }' > "$FULL_FILE"
  awk '$2 == 0 && $3 !~ /^[23][0-9][0-9]$/ { print $5, $1 }' "$LAST_FILE" | sort -n | awk '{ print $2 }' > "$EDGE_FILE"

  if [ ! -s "$FULL_FILE" ] && [ ! -s "$EDGE_FILE" ]; then
    n=$(awk '$4 + 0 == 0' "$LAST_FILE" | wc -l | tr -d ' ')
    if [ "$n" -eq "$(count_lines "$LAST_FILE")" ]; then
      echo -e "${red}Ни один из $(count_lines "$POOL_FILE") адресов не отвечает. Либо нет интернета, либо провайдер блокирует узлы Meta по IP — записями hosts это не обойти, нужен VPN или прокси.${plain}"
    else
      echo -e "${red}Узлы отвечают, но запрос к $MAIN_DOMAIN не проходит ни к одному: похоже, провайдер режет по имени (DPI по SNI).${plain}"
      echo -e "${yellow}Записями hosts это не лечится: нужен анти-DPI (zapret2, zapret, byeDPI и подобные — на роутере или на самом устройстве) либо VPN. Если анти-DPI уже работает, для Instagram не подобрана стратегия.${plain}"
    fi
    exit 1
  fi
  n=$(( $(count_lines "$FULL_FILE") + $(count_lines "$EDGE_FILE") ))
  echo "  живых адресов: $n из $(count_lines "$POOL_FILE") — открывают сайт: $(count_lines "$FULL_FILE"), годятся только для API и CDN: $(count_lines "$EDGE_FILE")"

  # Адрес основного сайта — самый быстрый из открывающих сайт; с флагом -c его выбирает пользователь
  MAIN_IP=$(head -n 1 "$FULL_FILE")
  if [ "$CHOOSE" -eq 1 ] && [ "$(count_lines "$FULL_FILE")" -gt 1 ]; then
    echo ""
    echo "Адреса, открывающие $MAIN_DOMAIN:"
    i=0; CHOICES=()
    while read -r ip tt; do
      i=$((i + 1)); CHOICES+=("$ip")
      src=$(ip_sources "$ip"); [ -n "$src" ] && src="   ($src)"
      printf '  [%d] %-16s %4.1f с%s\n' "$i" "$ip" "$tt" "$src"
    done < <(awk '$2 == 0 && $3 ~ /^[23][0-9][0-9]$/ { print $1, $5 }' "$LAST_FILE" | sort -k2,2n)
    while :; do
      progress_stop
      read -p "Какой взять для основного сайта? (Enter = самый быстрый): " answer
      [ -z "$answer" ] && break
      case $answer in *[!0-9]*) echo -e "${yellow}Введите номер от 1 до $i${plain}"; continue ;; esac
      [ "$answer" -ge 1 ] && [ "$answer" -le "$i" ] && { MAIN_IP=${CHOICES[answer - 1]}; break; }
      echo -e "${yellow}Введите номер от 1 до $i${plain}"
    done
  else
    printf '  для основного сайта взят самый быстрый: %s (%.1f с)\n' "$MAIN_IP" "$(awk -v ip="$MAIN_IP" '$1 == ip { print $5 }' "$LAST_FILE")"
  fi

  progress_start "подбираю адреса для доменов" "${#INSTAGRAM_DOMAINS[@]}"
  : > "$MAP_FILE"
  : > "$STEP3_LOG"
  for domain in "${INSTAGRAM_DOMAINS[@]}"; do
    ip=$(pick_ip "$domain")
    progress_tick "$domain"
    if [ -n "$ip" ]; then
      echo "$ip $domain" >> "$MAP_FILE"
      echo -e "  ${green}+${plain} $domain → $ip" >> "$STEP3_LOG"
    else
      echo -e "  ${red}-${plain} $domain: рабочий адрес не найден" >> "$STEP3_LOG"
    fi
  done
  progress_stop
  echo -e "${green}Шаг 3 из 3. Адрес для каждого домена:${plain}"
  cat "$STEP3_LOG"

  KEY_COVERED=1
  for domain in $MAIN_DOMAINS; do
    grep -q " $domain\$" "$MAP_FILE" || KEY_COVERED=0
  done

  if [ "$KEY_COVERED" -eq 0 ]; then
    echo ""
    echo -e "${yellow}Внимание! Основные домены $MAIN_DOMAINS не прошли проверку curl.${plain}"
    echo -e "${yellow}Эти записи всё равно могут быть рабочими: curl может дать ложный результат, или у вас не подобрана стратегия обхода DPI.${plain}"
    if [ "$YES" -eq 1 ]; then
      answer=y
    else
      read -p "Внести все адреса без проверки? (y/n): " answer
    fi
    case $answer in
      y|Y) force_map ;;
      *) echo "Отменено."; exit 1 ;;
    esac
  fi

  echo ""
  if [ "$YES" -ne 1 ]; then
    read -p "Применить эти настройки? (y/n): " answer
    case $answer in
      y|Y) ;;
      *) echo "Отменено."; exit 0 ;;
    esac
  fi

  mapfile -t ENTRIES < "$MAP_FILE"
  if has_keenetic; then
    echo -e "${yellow}Обнаружен Keenetic (ndmc). Применяю настройки через CLI...${plain}"
    KEENETIC_ENTRIES=()
    for entry in "${ENTRIES[@]}"; do
      KEENETIC_ENTRIES+=("${entry#* } ${entry% *}")
    done
    # старые записи снимаются целиком, включая имена, которых уже нет в списке
    keenetic_forget "${FOUND_KEENETIC[@]}"
    keenetic_apply "${KEENETIC_ENTRIES[@]}"
  fi

  echo -e "${yellow}Прописываю записи в $HOSTS_FILE...${plain}"
  hosts_apply "${ENTRIES[@]}"
  echo -e "${green}Готово! Рабочие домены Instagram прописаны в $HOSTS_FILE.${plain}"

  echo ""
  if has_keenetic; then
    echo -e "${yellow}Клиенты сети должны пользоваться DNS роутера: если на устройстве задан свой DNS (8.8.8.8, DoH в браузере), записи Keenetic на него не подействуют.${plain}"
  else
    echo -e "${yellow}Записи в $HOSTS_FILE действуют только на эту машину.${plain}"
  fi
  # если DNS устройств перехватывает MagiTrickle, новые записи дойдут до устройств только
  # после пересборки его таблицы
  mt_resync
  echo -e "${yellow}Удалить записи: bash $0 -r${plain}"
}

# ---------- Разбор аргументов ----------

MODE=apply; OFFLINE=0; YES=0; CHOOSE=0; DNS_LIST=""
while [ "$#" -gt 0 ]; do
  case $1 in
    -s|--status) MODE=status; shift ;;
    -r|--remove) MODE=remove; shift ;;
    -o|--offline) OFFLINE=1; shift ;;
    -c|--choose) CHOOSE=1; shift ;;
    -d|--dns)
      [ -n "${2:-}" ] || { echo "${red}Не указаны номера резолверов для $1${plain}"; exit 1; }
      DNS_LIST=$2; shift 2 ;;
    -p|--parallel)
      [ -n "${2:-}" ] || { echo "${red}Не указано число для $1${plain}"; exit 1; }
      PARALLEL=$2; shift 2 ;;
    -y|--yes) YES=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "${red}Неизвестный параметр: $1${plain}"; echo; usage; exit 1 ;;
  esac
done
case $PARALLEL in
  ''|*[!0-9]*) echo "${red}Число параллельных проверок должно быть целым: $PARALLEL${plain}"; exit 1 ;;
esac
[ "$PARALLEL" -gt 0 ] || { echo "${red}Число параллельных проверок должно быть больше нуля${plain}"; exit 1; }

command -v curl >/dev/null 2>&1 || { echo -e "${red}Ошибка: curl не найден. Установите: opkg install curl${plain}"; exit 1; }

if [ "$(id -u)" -ne 0 ]; then
  echo -e "${red}Скрипт должен запускаться от имени root (или sudo)!${plain}"
  exit 1
fi

WORK=$(mktemp -d /tmp/insta_healer.XXXXXX) || { echo -e "${red}Не удалось создать рабочий каталог в /tmp${plain}"; exit 1; }
# Обработчик выхода действует только в главном процессе: в подоболочках $$ и BASHPID различаются,
# а наследованный обработчик в дочернем процессе удалил бы рабочий каталог под работающим скриптом
cleanup() {
  [ "$BASHPID" = "$$" ] || return 0
  progress_stop
  rm -rf "$WORK"
}
PROGRESS_DIR="$WORK/progress"
trap cleanup EXIT
INSECURE=""
DOH_FILE="$WORK/doh"; DOH_STAT="$WORK/doh_stat"; DOH_SELECT="$WORK/doh_select"; POOL_FILE="$WORK/pool"
RESULT_FILE="$WORK/result"; RETRY_FILE="$WORK/retry"; LAST_FILE="$WORK/last"
FULL_FILE="$WORK/full"; EDGE_FILE="$WORK/edge"; MAP_FILE="$WORK/map"; ALIVE_FILE="$WORK/alive"
STEP3_LOG="$WORK/step3"
detect_dumper
if [ -z "$DUMPER" ] && [ "$MODE" = apply ] && [ "$OFFLINE" -eq 0 ]; then
  echo -e "${red}Ошибка: не найден ни hexdump, ни od (даже busybox).${plain}"
  exit 1
fi

case $MODE in
  status)
    show_status
    ;;
  remove)
    find_entries
    found=$FOUND_COUNT
    if [ "$found" -eq 0 ] && ! has_keenetic; then
      echo -e "${green}Записей Instagram в $HOSTS_FILE не найдено — удалять нечего.${plain}"
      exit 0
    fi
    if [ "$found" -eq 0 ]; then
      echo "Записей Instagram не найдено."
    else
      print_found
      echo "Найдено записей: $found"
    fi
    if [ "$YES" -ne 1 ]; then
      read -p "Удалить записи Instagram? (y/n): " answer
      case $answer in
        y|Y) ;;
        *) echo "Отменено."; exit 0 ;;
      esac
    fi
    if has_keenetic; then
      echo -e "${yellow}Удаляю записи из DNS Keenetic и сохраняю конфигурацию...${plain}"
      keenetic_forget "${FOUND_KEENETIC[@]}"
      ndmc -c "system configuration save" >/dev/null 2>&1
    fi
    if [ ${#FOUND_HOSTS[@]} -gt 0 ]; then
      echo -e "${yellow}Удаляю записи из $HOSTS_FILE...${plain}"
      hosts_apply
    fi
    find_entries
    found=$FOUND_COUNT
    if [ "$found" -eq 0 ]; then
      echo -e "${green}Готово! Все записи Instagram удалены.${plain}"
      # из таблицы MagiTrickle записи тоже должны уйти
      mt_resync
    else
      echo -e "${red}Удалить не получилось, осталось записей: $found${plain}"
      print_found
      exit 1
    fi
    ;;
  *)
    heal
    ;;
esac

exit 0
