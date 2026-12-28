#!/bin/bash
#
# load_watcher.sh — слежение за нагрузкой Linux-сервера: пишет в лог общую
# загрузку CPU/памяти/диска и ловит, какой именно процесс её создаёт.
#
# Зависимости: bash и стандартные утилиты (awk, sort, sed, head). Всё считается
# по /proc, ничего ставить не нужно. top/iostat/vmstat/dmesg необязательны —
# если есть, попадают в отчёты о пиках.
#
# Нагрузка процессов считается по дельтам счётчиков /proc/<pid>/stat за окно
# измерения, поэтому показывается мгновенный процент (как в top), а не
# «пожизненный средний» из ps — именно так ловится процесс, который
# периодически выедает CPU до 100%.
#
# Режимы:
#   now                 моментальный снимок: кто жрёт CPU прямо сейчас
#   watch               непрерывная запись нагрузки в лог (для systemd)
#   once                одна выборка в лог (для cron: раз в минуту)
#   report [дни|all]    сводка по логу: топ пожирателей CPU, пики, iowait
#   events [N]          список записанных пиков; events show N — открыть
#   install|uninstall   поставить слежение в systemd (или cron) и убрать
#   status              работает ли слежение, где логи
#
# Примеры:
#   ./load_watcher.sh now
#   ./load_watcher.sh watch --interval 60
#   ./load_watcher.sh install --interval 60
#   ./load_watcher.sh report 3
#

export LC_ALL=C

# ---------- Цвета (отключаются при выводе не в терминал) ----------
if [ -t 1 ]; then
  red=$'\033[31m'; green=$'\033[32m'; yellow=$'\033[33m'; cyan=$'\033[36m'; bold=$'\033[1m'; plain=$'\033[0m'
else
  red=''; green=''; yellow=''; cyan=''; bold=''; plain=''
fi

# ---------- Дефолты ----------
INTERVAL=60        # период выборки в watch-режиме, сек
WINDOW=""          # окно измерения; дефолт выставляется по команде
THRESH=85          # порог CPU (%) для фиксации пика
CONSEC=2           # сколько выборок подряд выше порога считаем событием
TOPN=12            # строк в таблице процессов
KEEP_DAYS=14       # сколько дней хранить файлы событий
LOGDIR_ARG=""
CMD="help"

HZ=$(getconf CLK_TCK 2>/dev/null); [ -n "$HZ" ] || HZ=100
PAGE=$(getconf PAGESIZE 2>/dev/null); [ -n "$PAGE" ] || PAGE=4096
NCPU=$(getconf _NPROCESSORS_ONLN 2>/dev/null)
if [ -z "$NCPU" ]; then
  NCPU=$(grep -c '^processor' /proc/cpuinfo 2>/dev/null)
fi
case "$NCPU" in ''|*[!0-9]*) NCPU=1;; esac
[ "$NCPU" -ge 1 ] || NCPU=1

HOSTN=$(hostname 2>/dev/null || echo "?")
LOGDIR=""; WORK=""; TMP_WORK=0
MODE="pretty"
ABOVE_CNT_FILE=""; EPISODE_FILE=""

exists() { command -v "$1" >/dev/null 2>&1; }
hr()     { printf '%s\n' "============================================================"; }
die()    { printf '%s\n' "${red}Ошибка:${plain} $1" >&2; exit 1; }

num_or_die() { # $1 значение, $2 имя параметра
  case "$1" in ''|*[!0-9.]*) die "параметру $2 нужно число, получено: '$1'";; esac
}

usage() {
  cat <<EOF
load_watcher.sh — слежение за нагрузкой Linux-сервера

Использование:
  load_watcher.sh now                кто жрёт CPU прямо сейчас (окно 3 сек)
  load_watcher.sh watch              писать нагрузку в лог бесконечно
  load_watcher.sh once               одна выборка в лог (для cron)
  load_watcher.sh report [дни|all]   сводка по логу (по умолчанию 7 дней)
  load_watcher.sh events [N]         последние N пиков; events show N — открыть
  load_watcher.sh install            поставить в systemd (или cron) и запустить
  load_watcher.sh uninstall          убрать из systemd/cron
  load_watcher.sh status             состояние слежения

Опции:
  --interval СЕК     период выборки в watch-режиме (по умолчанию 60)
  --window СЕК       окно измерения для now/once (по умолчанию 3 / 20)
  --threshold %      порог CPU для записи события (по умолчанию 85)
  --consecutive N    выборок подряд выше порога = событие (по умолчанию 2)
  --topn N           строк в таблице процессов (по умолчанию 12)
  --keep-days N      сколько дней хранить события (по умолчанию 14)
  --logdir ПУТЬ      каталог для логов (по умолчанию /var/log/load_watcher,
                     без прав записи — ~/.load_watcher)

Логи: samples.log (по строке на выборку), events/ (подробный дамп каждого пика),
last.sample (последняя выборка).
EOF
}

# ---------- Каталоги ----------
resolve_logdir() {
  if [ -n "$LOGDIR_ARG" ]; then
    LOGDIR=$LOGDIR_ARG
  elif [ -d /var/log ] && [ -w /var/log ]; then
    LOGDIR=/var/log/load_watcher
  else
    LOGDIR=$HOME/.load_watcher
  fi
  mkdir -p "$LOGDIR/events" "$LOGDIR/.work" 2>/dev/null
  [ -w "$LOGDIR" ] || die "нет прав на запись в $LOGDIR — укажите --logdir"
  LOGDIR=$(cd "$LOGDIR" && pwd)
  WORK=$LOGDIR/.work
}

ensure_work() {
  if [ "$MODE" = pretty ]; then
    WORK=$(mktemp -d 2>/dev/null) || WORK=/tmp/load_watcher.$$
    mkdir -p "$WORK" 2>/dev/null
    TMP_WORK=1
  else
    [ -n "$LOGDIR" ] || resolve_logdir
    WORK=$LOGDIR/.work
    mkdir -p "$WORK" 2>/dev/null
  fi
  ABOVE_CNT_FILE=$WORK/above_cnt
  EPISODE_FILE=$WORK/episode
}

cleanup() { [ "$TMP_WORK" = 1 ] && rm -rf "$WORK"; return 0; }

# ---------- Снимки /proc ----------
snap_procs() { # $1 = файл: строка 1 — epoch, дальше pid|comm|ticks|потоки|starttime|rss_kb|state
  date +%s > "$1"
  cat /proc/[0-9]*/stat 2>/dev/null | awk -v pg="$PAGE" '
    {
      pid = $1; if (pid !~ /^[0-9]+$/) next;
      fp = index($0, "("); if (fp == 0) next;
      lp = length($0); while (lp > 0 && substr($0, lp, 1) != ")") lp--;
      if (lp <= fp) next;
      comm = substr($0, fp + 1, lp - fp - 1); gsub(/[|,]/, "_", comm);
      n = split(substr($0, lp + 2), f, " ");
      if (n < 22) next;
      # f: 1 state, 12 utime, 13 stime, 18 threads, 20 starttime, 22 rss (страницы)
      printf "%s|%s|%d|%d|%d|%.0f|%s\n", pid, comm, f[12] + f[13], f[18], f[20], f[22] * pg / 1024, f[1];
    }' >> "$1"
}

read_total() { # строка счётчиков CPU из /proc/stat: user nice system idle iowait irq softirq steal
  set -- $(head -n 1 /proc/stat 2>/dev/null)
  TOTAL_RAW="${2:-0} ${3:-0} ${4:-0} ${5:-0} ${6:-0} ${7:-0} ${8:-0} ${9:-0}"
}

stat_delta() { # $1 предыдущая строка, $2 текущая → "cpu% user% sys% iowait%"
  awk -v a="$1" -v b="$2" 'BEGIN{
    split(a, A, " "); split(b, B, " ");
    dt = 0; db = 0;
    for (i = 1; i <= 8; i++) { d = B[i] - A[i]; if (d < 0) d = 0; T[i] = d; dt += d }
    for (i = 1; i <= 8; i++) { if (i == 4 || i == 5) continue; db += T[i] } # без idle и iowait
    if (dt <= 0) { printf "0.0 0.0 0.0 0.0"; exit }
    printf "%.1f %.1f %.1f %.1f", db * 100 / dt, T[1] * 100 / dt, T[3] * 100 / dt, T[5] * 100 / dt
  }'
}

proc_deltas() { # $1 prev $2 cur → строки "pct10|pid|comm|rss_kb|threads|state"
  awk -v hz="$HZ" -v ncpu="$NCPU" '
    NR == FNR { if (FNR == 1) { e1 = $1; next } split($0, a, "|"); t[a[1]] = a[3] + 0; next }
    FNR == 1  { win = $1 - (e1 + 0); if (win < 1) win = 1; next }
    {
      split($0, b, "|"); d = b[3] - t[b[1]]; if (d < 0) d = 0;
      pct = d * 100 / (hz * ncpu * win); if (pct > 100) pct = 100;
      # pct10|pid|comm|rss|threads|state
      printf "%d|%s|%s|%s|%s|%s\n", pct * 10 + 0.5, b[1], b[2], b[6], b[4], b[7];
    }' "$1" "$2"
}

read_meminfo() {
  MEM_TOTAL=0; MEM_AVAIL=0; MEM_FREE=0; BUFFERS=0; CACHED=0; SWAP_TOTAL=0; SWAP_FREE=0
  local k v
  while read -r k v _; do
    case $k in
      MemTotal:)     MEM_TOTAL=$v ;;
      MemAvailable:) MEM_AVAIL=$v ;;
      MemFree:)      MEM_FREE=$v ;;
      Buffers:)      BUFFERS=$v ;;
      Cached:)       CACHED=$v ;;
      SwapTotal:)    SWAP_TOTAL=$v ;;
      SwapFree:)     SWAP_FREE=$v ;;
    esac
  done < /proc/meminfo 2>/dev/null
  # старые ядра без MemAvailable
  if [ "$MEM_AVAIL" -le 0 ] 2>/dev/null; then
    MEM_AVAIL=$((MEM_FREE + BUFFERS + CACHED))
    [ "$MEM_AVAIL" -gt "$MEM_TOTAL" ] && MEM_AVAIL=$MEM_TOTAL
  fi
}

mem_pct() { awk -v t="$1" -v a="$2" 'BEGIN{ if (t<=0){print "0.0"; exit} p=(t-a)*100/t; if(p<0)p=0; printf "%.1f", p }'; }

# ---------- Информация о процессе ----------
cmdline_of() {
  local c
  c=$(tr '\0' ' ' < "/proc/$1/cmdline" 2>/dev/null | sed 's/  */ /g; s/^ //; s/ $//')
  [ -n "$c" ] || c="[поток ядра]"
  printf '%s' "$c"
}

is_suspicious() { # экзешник из /tmp, /dev/shm, /var/tmp, /run или удалённый — признак заразы
  local e
  e=$(readlink "/proc/$1/exe" 2>/dev/null) || return 1
  [ -n "$e" ] || return 1
  case "$e" in
    *" (deleted)"*|/tmp/*|/dev/shm/*|/var/tmp/*|/run/*) return 0 ;;
  esac
  return 1
}

print_top_table() { # $1 = строк, вход: $WORK/top
  local limit=${1:-$TOPN} i=0 p10 pid comm rss thr st cmd mark
  printf '%s\n' "${bold}  #   CPU%  Процесс         PID       RSS,МБ Пот.  Команда${plain}"
  while IFS='|' read -r p10 pid comm rss thr st; do
    [ -n "$p10" ] || continue
    i=$((i + 1))
    mark=""
    if is_suspicious "$pid"; then
      mark=" ${yellow}<< подозрительный путь: $(readlink "/proc/$pid/exe" 2>/dev/null)${plain}"
    fi
    cmd=$(cmdline_of "$pid")
    printf '%3d %6s  %-15s %-8s %8s %5s  %s%s\n' \
      "$i" "$(( (10#$p10 + 5) / 10 ))" "$comm" "$pid" "$(( ${rss:-0} / 1024 ))" "${thr:-0}" \
      "$(printf '%s' "$cmd" | cut -c1-90)" "$mark"
    [ "$i" -ge "$limit" ] && break
  done < "$WORK/top"
  [ "$i" -eq 0 ] && printf '%s\n' "  (процессов не видно — проверьте права, нужны права на /proc)"
}

print_mem_top() { # топ-5 по RSS из текущего снимка (в снимке поле 6 — rss_kb)
  printf '%s\n' "${bold}  #    RSS,МБ  Процесс         PID${plain}"
  tail -n +2 "$WORK/snapB" 2>/dev/null | sort -t'|' -k6,6nr | head -5 | \
  awk -F'|' '{ printf "%3d %8d  %-15s %-8s\n", NR, $6 / 1024, $2, $1 }'
}

print_hints() {
  local top1 top1name top1pid p10
  top1=$(head -n 1 "$WORK/top" 2>/dev/null)
  top1name="?"; top1pid="?"
  if [ -n "$top1" ]; then
    p10=${top1%%|*}; rest=${top1#*|}
    top1pid=${rest%%|*}; rest=${rest#*|}
    top1name=${rest%%|*}
  fi
  echo
  echo "${bold}Что дальше:${plain}"
  if [ -n "$top1pid" ] && [ "$top1pid" != "?" ]; then
    echo "  кто это:        cat /proc/$top1pid/cmdline ; ps -o lstart=,user= -p $top1pid"
    echo "  его сервис:     systemctl status $top1name 2>/dev/null | head -5"
    echo "  динамика:       pidstat -p $top1pid 1 10   (если установлен sysstat)"
    echo "  что делает:     strace -p $top1pid -c -f   (Ctrl+C через 10-20 сек)"
  fi
  if awk -v v="$IOW" 'BEGIN{exit !(v >= 20)}'; then
    echo "  ${yellow}iowait ${IOW}% — CPU ждёт диск: iostat -x 1, iotop -o, и посмотрите, что пишется${plain}"
  fi
  if [ "${DSTATE:-0}" -gt 0 ] 2>/dev/null; then
    echo "  ${yellow}процессов в D-состоянии: $DSTATE — ps -eo pid,state,wchan,comm | awk '\$2==\"D\"'${plain}"
  fi
  if awk -v l="$L1" -v n="$NCPU" 'BEGIN{exit !(l > n*2)}'; then
    echo "  ${yellow}load1=${L1} при ${NCPU} ядрах — очереди из процессов, смотрите D/R-состояния${plain}"
  fi
}

# ---------- Обработка пары снимков ----------
process_pair() {
  local prev_raw
  proc_deltas "$WORK/snapA" "$WORK/snapB" | sort -t'|' -k1,1nr > "$WORK/top"

  read_total
  prev_raw=$(cat "$WORK/statA" 2>/dev/null || echo "0 0 0 0 0 0 0 0")
  set -- $(stat_delta "$prev_raw" "$TOTAL_RAW")
  CPU=$1; USER=$2; SYS=$3; IOW=$4
  printf '%s\n' "$TOTAL_RAW" > "$WORK/statA"

  read_meminfo
  MEM_PCT=$(mem_pct "$MEM_TOTAL" "$MEM_AVAIL")
  SWAP_PCT=$(mem_pct "$SWAP_TOTAL" "$SWAP_FREE")

  L1=0; L5=0; L15=0
  read -r L1 L5 L15 _ < /proc/loadavg 2>/dev/null

  DSTATE=$(awk -F'|' 'FNR>1 && $7=="D" {c++} END{print c+0}' "$WORK/snapB" 2>/dev/null)
  EPOCH=$(head -n 1 "$WORK/snapB" 2>/dev/null)
  ISO=$(date +%Y-%m-%dT%H:%M:%S%z 2>/dev/null)
  [ -n "$ISO" ] || ISO=$(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null)

  # топ-3 пожирателей для журнала
  local p10 pid comm rss thr st n=0
  TOP3=""
  while IFS='|' read -r p10 pid comm rss thr st; do
    [ -n "$p10" ] || continue
    TOP3="$TOP3$comm:$(( (10#$p10 + 5) / 10 )),"
    n=$((n + 1)); [ "$n" -ge 3 ] && break
  done < "$WORK/top"
  TOP3=${TOP3%,}
}

# ---------- Журналирование ----------
record_sample() {
  local tag="-" cnt ep
  cnt=$(cat "$ABOVE_CNT_FILE" 2>/dev/null); cnt=${cnt:-0}
  ep=$(cat "$EPISODE_FILE" 2>/dev/null);    ep=${ep:-0}

  if awk -v c="$CPU" -v t="$THRESH" 'BEGIN{exit !(c >= t)}'; then
    cnt=$((cnt + 1))
    if [ "$cnt" -ge "$CONSEC" ] && [ "$ep" -eq 0 ]; then
      ep=1; tag="EVENT"; write_event
    fi
  else
    cnt=0
    if awk -v c="$CPU" -v t="$THRESH" 'BEGIN{exit !(c < t - 10)}'; then ep=0; fi
  fi
  printf '%s\n' "$cnt" > "$ABOVE_CNT_FILE"
  printf '%s\n' "$ep"  > "$EPISODE_FILE"

  local line
  line="$EPOCH|$ISO|$CPU|$USER|$SYS|$IOW|$L1|$L5|$L15|$MEM_PCT|$SWAP_PCT|$TOP3|$tag"
  printf '%s\n' "$line" >> "$LOGDIR/samples.log"
  printf '%s\n' "$line" >  "$LOGDIR/last.sample"

  local col="" evmark=""
  if awk -v c="$CPU" -v t="$THRESH" 'BEGIN{exit !(c >= t)}'; then col=$red; fi
  if [ "$tag" = EVENT ]; then evmark="${yellow} [событие записано]${plain}"; fi
  printf "%s %sCPU %5s%%%s  load %-5s mem %-5s%%  top: %s%s\n" \
    "$(date '+%H:%M:%S' 2>/dev/null)" \
    "$col" "$CPU" "$plain" "$L1" "$MEM_PCT" "${TOP3:--}" "$evmark"
}

cleanup_old() {
  find "$LOGDIR/events" -type f -mtime +"$KEEP_DAYS" -delete 2>/dev/null
  local size
  size=$(wc -c < "$LOGDIR/samples.log" 2>/dev/null)
  case "$size" in ''|*[!0-9]*) return ;; esac
  if [ "$size" -gt 5242880 ]; then
    tail -n 20000 "$LOGDIR/samples.log" > "$LOGDIR/.samples.tmp" 2>/dev/null && \
      mv "$LOGDIR/.samples.tmp" "$LOGDIR/samples.log"
  fi
}

# ---------- Событие (подробный дамп пика) ----------
write_event() {
  local ev
  ev="$LOGDIR/events/$(date +%Y-%m-%d_%H%M%S)_cpu${CPU%.*}.log"
  local up
  up=$(awk '{printf "%.1f ч", $1 / 3600}' /proc/uptime 2>/dev/null)
  local upticks
  upticks=$(awk -v hz="$HZ" '{printf "%d", int($1) * hz}' /proc/uptime 2>/dev/null)
  upticks=${upticks:-0}

  {
    echo "Пик нагрузки: $(date '+%Y-%m-%d %H:%M:%S %Z' 2>/dev/null) на $HOSTN"
    echo "Триггер: CPU ${CPU}% (порог ${THRESH}%), user ${USER}%, sys ${SYS}%, iowait ${IOW}%"
    echo "Load average: ${L1} ${L5} ${L15} (ядер: ${NCPU}), uptime: ${up:-?}"
    echo "Память занята: ${MEM_PCT}%, swap: ${SWAP_PCT}%, процессов в D-состоянии: ${DSTATE:-0}"
    echo
    hr
    echo "Топ процессов по CPU (окно измерения ~${WINDOW:-$INTERVAL} сек)"
    hr
    print_top_table "$TOPN"
    echo
    hr
    echo "Полные командные строки топ-5"
    hr
    head -5 "$WORK/top" 2>/dev/null | while IFS='|' read -r p10 pid comm rss thr st; do
      [ -n "$pid" ] || continue
      echo "PID $pid ($comm, CPU $(( (10#$p10 + 5) / 10 ))%):"
      echo "  cmdline: $(cmdline_of "$pid")"
      echo "  exe:     $(readlink "/proc/$pid/exe" 2>/dev/null || echo '?')"
      echo "  пользователь: $(ps -o user= -p "$pid" 2>/dev/null || echo '?'), старт: $(ps -o lstart= -p "$pid" 2>/dev/null || echo '?')"
      echo
    done
    echo
    hr
    echo "Память"
    hr
    if exists free; then free -m 2>/dev/null || free; else grep -E 'MemTotal|MemFree|MemAvailable|SwapTotal|SwapFree' /proc/meminfo; fi
    echo
    print_mem_top
    echo
    hr
    echo "Диски и IO"
    hr
    if exists iostat; then
      iostat -x 1 2 2>/dev/null | tail -n 30
    elif exists vmstat; then
      vmstat 1 2 2>/dev/null
    else
      echo "(iostat/vmstat не установлены — поставьте sysstat для разбора дисковых пиков)"
      grep -E 'pswpin|pswpout' /proc/vmstat 2>/dev/null
    fi
    echo
    hr
    echo "Снимок top"
    hr
    if exists top; then top -b -n 1 2>/dev/null | head -n 40; else echo "(top не установлен)"; fi
    echo
    hr
    echo "Последние запущенные процессы (кто только что родился — cron/задачи/зараза)"
    hr
    tail -n +2 "$WORK/snapB" 2>/dev/null | awk -F'|' -v hz="$HZ" -v ut="$upticks" \
      '{ age = (ut - $5) / hz; if (age < 0) age = 0; printf "%8.0f сек назад  pid %-7s %s\n", age, $1, $2 }' \
      | sort -n | head -8
    echo
    hr
    echo "Ядро: OOM и kill'ы за недавнее время"
    hr
    if exists dmesg; then
      dmesg 2>/dev/null | grep -iE 'out of memory|oom|killed process' | tail -n 10
      [ "${PIPESTATUS[0]}" -ne 0 ] 2>/dev/null && echo "(dmesg недоступен без root)"
    fi
    if exists journalctl; then
      journalctl -k --since "30 min ago" 2>/dev/null | grep -iE 'oom|killed process' | tail -n 10
    fi
    echo "(пусто — значит по памяти не убивало)"
    echo
    hr
    print_hints
  } > "$ev" 2>/dev/null

  printf '%s\n' "${yellow}пик зафиксирован: $ev${plain}" >&2
}

# ---------- Режим now ----------
render_now() {
  echo
  hr
  printf '%s\n' "${bold}Моментальный снимок нагрузки: $HOSTN${plain} ($(date '+%Y-%m-%d %H:%M:%S' 2>/dev/null))"
  echo "Окно измерения: ${WINDOW} сек, ядер: $NCPU, uptime: $(awk '{printf "%.1f ч", $1/3600}' /proc/uptime 2>/dev/null)"
  hr
  local cc=""
  awk -v c="$CPU" -v t="$THRESH" 'BEGIN{ if (c>=t) print "HIGH" }' >/dev/null && cc=$red
  awk -v c="$CPU" -v t="$THRESH" 'BEGIN{ if (c<t && c>=t-40) print "WARM" }' >/dev/null && cc=$yellow
  printf 'CPU: %s%s%%%s (user %s%%, sys %s%%, iowait %s%%)\n' \
    "${cc}${bold}" "$CPU" "$plain" "$USER" "$SYS" "$IOW"
  printf 'Load: %s %s %s   Память: %s%%   Swap: %s%%   D-состояний: %s\n\n' \
    "$L1" "$L5" "$L15" "$MEM_PCT" "$SWAP_PCT" "${DSTATE:-0}"
  echo "${bold}Кто жрёт CPU:${plain}"
  print_top_table "$TOPN"
  echo
  echo "${bold}Топ по памяти (RSS):${plain}"
  print_mem_top
  print_hints
  echo
}

# ---------- Циклы измерений ----------
measure_step() { # одна пара снимков с уже прошедшим окном
  snap_procs "$WORK/snapB"
  process_pair
  if [ "$MODE" = pretty ]; then render_now; else record_sample; fi
  mv -f "$WORK/snapB" "$WORK/snapA"
}

measure_loop() { # $1 = окно сек, $2 = число итераций (0 = бесконечно)
  local win=$1 times=$2 n=0
  ensure_work
  [ -r /proc/stat ] || die "скрипт рассчитан на Linux с /proc (на этой системе /proc/stat недоступен)"
  snap_procs "$WORK/snapA"
  read_total; printf '%s\n' "$TOTAL_RAW" > "$WORK/statA"
  while :; do
    sleep "$win"
    measure_step
    if [ "$times" -gt 0 ]; then
      n=$((n + 1)); [ "$n" -ge "$times" ] && break
    fi
  done
}

run_now()  { MODE=pretty; WINDOW=${WINDOW:-3};  measure_loop "$WINDOW" 1; }
run_once() { MODE=log;    WINDOW=${WINDOW:-20}; resolve_logdir; measure_loop "$WINDOW" 1; }

run_watch() {
  MODE=log
  resolve_logdir
  echo "${bold}Слежение за нагрузкой запущено (pid $$)${plain}"
  echo "Лог:        $LOGDIR/samples.log"
  echo "События:    $LOGDIR/events/  (порог CPU ${THRESH}%, ${CONSEC} выборки подряд)"
  echo "Остановка:  kill $$   |  Сводка:  $(basename "$0") report"
  echo
  printf '%s\n' "$$" > "$LOGDIR/watcher.pid"
  trap 'printf "%s\n" "остановлено"; exit 0' INT TERM
  measure_loop "$INTERVAL" 0
}

# ---------- Отчёт ----------
run_report() {
  local days=${1:-7}
  [ -n "$LOGDIR" ] || resolve_logdir
  [ -r "$LOGDIR/samples.log" ] || die "лог не найден: $LOGDIR/samples.log — сначала запустите watch/install"

  local cutoff=0 period
  case "$days" in
    all) cutoff=0; period="весь лог" ;;
    ''|*[!0-9]*) die "период укажите числом дней или словом all" ;;
    *)  cutoff=$(date +%s); cutoff=$((cutoff - days * 86400)); period="${days} дн." ;;
  esac

  local agg
  agg=$WORK/report_agg.$$

  echo
  hr
  printf '%s\n' "${bold}Отчёт о нагрузке: $HOSTN${plain} (период: $period, порог событий ${THRESH}%)"
  hr

  awk -F'|' -v cutoff="$cutoff" -v thresh="$THRESH" -v aggfile="$agg" '
    {
      ep = $1 + 0; if (ep <= 0) next;
      if (cutoff > 0 && ep < cutoff) next;
      if (first == 0) { first = ep; firstiso = $2 }
      last = ep; lastiso = $2;
      n++;
      if (pep > 0 && ep > pep && ep - pep < 7200) { sd += ep - pep; nd++ }
      pep = ep;
      cpu = $3 + 0; io = $6 + 0; mem = $10 + 0; sw = $11 + 0;
      scpu += cpu;
      if (cpu > maxcpu) { maxcpu = cpu; maxt = $2 }
      sio += io;
      if (io > maxio) { maxio = io; maxiot = $2 }
      smem += mem; if (mem > maxmem) maxmem = mem;
      ssw += sw;   if (sw > maxsw)  maxsw = sw;
      l1 = $7 + 0; sl1 += l1; if (l1 > maxl1) maxl1 = l1;
      if (cpu >= thresh) npk++;
    }
    END {
      if (n == 0) { print "Нет данных за указанный период."; exit }
      itv = nd > 0 ? sd / nd / 60 : 0
      printf "Выборок: %d, период: %s — %s\n", n, firstiso, lastiso
      if (itv > 0 && itv < 1) printf "Интервал между выборками: %.0f сек\n", itv * 60
      else printf "Интервал между выборками: %.1f мин\n", itv
      printf "CPU:    среднее %.1f%%, максимум %.1f%% (%s)\n", scpu / n, maxcpu, maxt
      printf "Iowait: среднее %.1f%%, максимум %.1f%% (%s)\n", sio / n, maxio, maxiot
      printf "Память: среднее %.1f%%, максимум %.1f%%; swap максимум %.1f%%\n", smem / n, maxmem, maxsw
      printf "Load1:  среднее %.2f, максимум %.2f\n", sl1 / n, maxl1
      printf "Выборок с CPU >= %d%%: %d\n", thresh, npk
      printf "%.3f|%.1f|%d|%d\n", itv, scpu, npk, n > aggfile
    }' "$LOGDIR/samples.log"

  [ -f "$agg" ] || { echo; return; }
  IFS='|' read -r ITV TCPU NPK NSAMP < "$agg"

  echo
  hr
  printf '%s\n' "${bold}Топ пожирателей CPU (по именам процессов)${plain}"
  hr
  awk -F'|' -v cutoff="$cutoff" -v thresh="$THRESH" '
    {
      ep = $1 + 0; if (ep <= 0) next; if (cutoff > 0 && ep < cutoff) next;
      cpu = $3 + 0;
      m = split($12, arr, ",");
      for (i = 1; i <= m; i++) {
        split(arr[i], np, ":"); nm = np[1]; pv = np[2] + 0;
        if (nm == "") continue;
        cput[nm] += pv;
        if (i == 1) lead[nm]++;
        if (cpu >= thresh) { pk[nm]++; if (i == 1) pktop[nm]++ }
      }
    }
    END { for (nm in cput) printf "%.1f|%d|%d|%s\n", cput[nm], lead[nm] + 0, pk[nm] + 0, nm }
  ' "$LOGDIR/samples.log" | sort -t'|' -k1,1nr > "$WORK/offenders.$$"

  local found=0
  if [ -s "$WORK/offenders.$$" ]; then
    printf '%s\n' "${bold}  Ядро-мин  Доля CPU  Лидер(выборок)  В пиках  Процесс${plain}"
    while IFS='|' read -r cm ld pk nm; do
      found=$((found + 1))
      awk -v cm="$cm" -v tc="$TCPU" -v itv="$ITV" -v nc="$NCPU" -v ld="$ld" -v pk="$pk" -v nm="$nm" 'BEGIN {
        coremin = cm / 100 * itv * nc
        share = tc > 0 ? cm / tc * 100 : 0
        printf "%9.1f  %8.1f%%  %14d  %7d  %s\n", coremin, share, ld, pk, nm
      }' < /dev/null
    done < <(head -15 "$WORK/offenders.$$")
  fi
  [ "$found" -eq 0 ] && echo "  (нет данных)"
  rm -f "$WORK/offenders.$$" "$agg"

  echo
  hr
  printf '%s\n' "${bold}Кто лидировал в пиках (CPU >= ${THRESH}%)${plain}"
  hr
  awk -F'|' -v cutoff="$cutoff" -v thresh="$THRESH" '
    {
      ep = $1 + 0; if (ep <= 0) next; if (cutoff > 0 && ep < cutoff) next;
      if (($3 + 0) < thresh) next;
      npk++; nm = $12; sub(/,.*/, "", nm); sub(/:.*/, "", nm);
      if (nm != "") cnt[nm]++;
    }
    END { for (nm in cnt) printf "%d|%s\n", cnt[nm], nm }
  ' "$LOGDIR/samples.log" | sort -t'|' -k1,1nr | head -5 | while IFS='|' read -r c nm; do
    printf '  %-25s %s пик(ов) под его лидерством\n' "$nm" "$c"
  done

  echo
  local evn
  evn=$(ls -1 "$LOGDIR/events" 2>/dev/null | wc -l)
  echo "Записанных пиков в $LOGDIR/events: $evn"
  if [ "$evn" -gt 0 ]; then
    echo "Последние:"
    ls -1t "$LOGDIR/events" 2>/dev/null | head -5 | sed 's/^/  /'
    echo "Открыть: $(basename "$0") events show N"
  fi
  echo
}

# ---------- Список событий ----------
run_events() {
  [ -n "$LOGDIR" ] || resolve_logdir
  local n=${1:-10}
  case "$1" in
    show)
      local item=${2:-}
      [ -n "$item" ] || die "укажите номер: events show N (номер из списка events)"
      local f
      if [ -f "$LOGDIR/events/$item" ]; then
        f=$LOGDIR/events/$item
      else
        f=$(ls -1t "$LOGDIR/events" 2>/dev/null | sed -n "${item}p")
        [ -n "$f" ] || die "событие №$item не найдено"
        f=$LOGDIR/events/$f
      fi
      cat "$f"
      ;;
    *)
      case "$n" in ''|*[!0-9]*) die "укажите число событий или show N";; esac
      local list
      list=$(ls -1t "$LOGDIR/events" 2>/dev/null | head -n "$n")
      [ -n "$list" ] || { echo "Событий пока нет (пики записываются при CPU >= ${THRESH}%)."; return; }
      local i=0 f trig
      while IFS= read -r f; do
        i=$((i + 1))
        trig=$(grep -m1 '^Триггер' "$LOGDIR/events/$f" 2>/dev/null)
        printf '%3d) %s\n     %s\n' "$i" "$f" "${trig:-(описание внутри: events show $i)}"
      done <<EOF
$list
EOF
      ;;
  esac
}

# ---------- Служба ----------
run_install() {
  [ "$(id -u)" -eq 0 ] || die "установка требует root (sudo)"
  [ -n "$LOGDIR" ] || resolve_logdir
  local self
  self=$(readlink -f "$0" 2>/dev/null || printf '%s' "$0")
  local dst=/usr/local/bin/load-watcher
  cp -f "$self" "$dst" 2>/dev/null || die "не удалось скопировать скрипт в $dst"
  chmod +x "$dst"

  local extra=""
  [ -n "$LOGDIR_ARG" ] && extra="Environment=LOGDIR=$LOGDIR_ARG"$'\n'

  if [ -d /run/systemd/system ]; then
    local unit=/etc/systemd/system/load-watcher.service
    {
      echo "[Unit]"
      echo "Description=Load watcher — логирование нагрузки CPU/памяти (load_watcher.sh)"
      echo "After=multi-user.target"
      echo
      echo "[Service]"
      printf '%s' "$extra"
      echo "ExecStart=$dst watch --interval $INTERVAL --threshold $THRESH --consecutive $CONSEC --keep-days $KEEP_DAYS"
      echo "Restart=always"
      echo "RestartSec=10"
      echo "Nice=10"
      echo "IOSchedulingClass=idle"
      echo
      echo "[Install]"
      echo "WantedBy=multi-user.target"
    } > "$unit"
    systemctl daemon-reload 2>/dev/null
    systemctl enable --now load-watcher.service 2>/dev/null
    echo "Служба load-watcher поставлена и запущена (systemd)."
    echo "Логи:         $LOGDIR"
    echo "Статус:       systemctl status load-watcher"
    echo "Журнал:       journalctl -u load-watcher -f"
  else
    local cronf=/etc/cron.d/load-watcher
    {
      echo "# load_watcher: выборка нагрузки раз в минуту"
      echo "* * * * * root $dst once --window 20 --threshold $THRESH >> ${LOGDIR:-/var/log/load_watcher}/cron.log 2>&1"
    } > "$cronf"
    chmod 644 "$cronf"
    echo "systemd не обнаружен — слежение поставлено через cron ($cronf)."
    echo "Логи: $LOGDIR"
  fi
  echo "Сводка за сутки:  load-watcher report 1"
}

run_uninstall() {
  [ "$(id -u)" -eq 0 ] || die "удаление требует root (sudo)"
  [ -n "$LOGDIR" ] || resolve_logdir
  if [ -f /etc/systemd/system/load-watcher.service ]; then
    systemctl disable --now load-watcher.service 2>/dev/null
    rm -f /etc/systemd/system/load-watcher.service
    systemctl daemon-reload 2>/dev/null
    echo "Служба load-watcher удалена."
  fi
  if [ -f /etc/cron.d/load-watcher ]; then
    rm -f /etc/cron.d/load-watcher
    echo "Задание cron удалено."
  fi
  echo "Логи не тронуты: $LOGDIR"
}

run_status() {
  [ -n "$LOGDIR" ] || resolve_logdir
  echo
  echo "Каталог логов: $LOGDIR"
  if [ -f /etc/systemd/system/load-watcher.service ] && exists systemctl; then
    echo "systemd:       $(systemctl is-active load-watcher 2>/dev/null)"
  fi
  if [ -f /etc/cron.d/load-watcher ]; then
    echo "cron:          установлен (/etc/cron.d/load-watcher)"
  fi
  if [ -f "$LOGDIR/watcher.pid" ]; then
    local pid
    pid=$(cat "$LOGDIR/watcher.pid" 2>/dev/null)
    if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
      echo "процесс watch: работает (pid $pid)"
    else
      echo "процесс watch: не запущен (устаревший pid-файл)"
    fi
  fi
  if [ -r "$LOGDIR/last.sample" ]; then
    echo
    echo "Последняя выборка:"
    awk -F'|' '{ printf "  %s  CPU %s%% (iowait %s%%), load %s, память %s%%, топ: %s\n", $2, $3, $6, $7, $10, $12 }' "$LOGDIR/last.sample"
  fi
  local evn
  evn=$(ls -1 "$LOGDIR/events" 2>/dev/null | wc -l)
  echo
  echo "Событий: $evn, размер samples.log: $(du -h "$LOGDIR/samples.log" 2>/dev/null | cut -f1 || echo 0)"
  echo
}

# ---------- Аргументы ----------
POSITIONAL=(); CMD_SET=0
while [ $# -gt 0 ]; do
  case $1 in
    --interval)     num_or_die "${2:-}" "$1"; INTERVAL=$2; shift 2 ;;
    --window)       num_or_die "${2:-}" "$1"; WINDOW=$2; shift 2 ;;
    --threshold)    num_or_die "${2:-}" "$1"; THRESH=$2; shift 2 ;;
    --consecutive)  num_or_die "${2:-}" "$1"; CONSEC=$2; shift 2 ;;
    --topn)         num_or_die "${2:-}" "$1"; TOPN=$2; shift 2 ;;
    --keep-days)    num_or_die "${2:-}" "$1"; KEEP_DAYS=$2; shift 2 ;;
    --logdir)       [ -n "${2:-}" ] || die "--logdir требует путь"; LOGDIR_ARG=$2; shift 2 ;;
    -h|--help)      usage; exit 0 ;;
    --)             shift; break ;;
    -*)             die "неизвестная опция: $1 (справка: --help)" ;;
    *)              if [ "$CMD_SET" -eq 0 ]; then CMD=$1; CMD_SET=1; else POSITIONAL+=("$1"); fi; shift ;;
  esac
done
POS1=${POSITIONAL[0]:-}
POS2=${POSITIONAL[1]:-}

trap cleanup EXIT

case $CMD in
  now|snapshot)           run_now ;;
  watch)                  run_watch ;;
  once)                   run_once ;;
  report)                 run_report "$POS1" ;;
  events)                 run_events "$POS1" "$POS2" ;;
  install)                run_install ;;
  uninstall)              run_uninstall ;;
  status)                 run_status ;;
  help|-h|--help|"")      usage ;;
  *)                      die "неизвестная команда: $CMD (справка: --help)" ;;
esac
