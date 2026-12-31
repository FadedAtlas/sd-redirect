# sd-bench.sh - the SD card test behind the WebUI's Tools tab. Sourced by sd-redirect (`bench` commands), whose
# helpers and variables it uses.
#
# It looks for cards that read fast at first and then drop to a few MB/s. Freshly written data may not show that, so
# the main step reads the files that have been on the card the longest, for several GB, and judges the speed over
# time instead of the average:
#   old      read existing large files (never changes them)
#   write    optional: write 10 GB of random data to temporary files
#   new      optional: read those files back
#   recheck  only after a slowdown: read the start of the first file again
#
# State in $RUN: bench-job.pid, and bench.*:
#   meta   "<key> <value>" facts about the run      raw    counter readings, "<P|T|E> <uptime> <sectors read> <written> [step]"
#   phase  "<step> <totalKB>"                       cur    PID of the running dd       rc/out/id  exit code, message, result id
#   stop   the step's time limit was reached        cancel cancel requested
# Results are kept in $BENCH as <id>.json (line 1 summary, line 2 samples) and <id>.txt (report).
#
# Copyright (C) 2026 FadedAtlas. Licensed under GPL-3.0 (see LICENSE), with an additional attribution
# term under section 7(b): see "Additional terms" in README.md.

B_READ_MB=20480   # how much existing data to read
B_FILE_MB=2048    # at most this much of each file, so one odd file can't decide the result
B_WRITE_MB=9537   # how much temporary data to write: 10 GB (10^9 bytes, as everywhere in the results)
B_PART_MB=4000    # size of each temporary file; FAT32 allows less than 4 GiB
B_SPARE_MB=954    # free space the temporary data always leaves (1 GB)
B_DATA_MB=10      # free internal storage needed for the results (they take far less)
B_MIN_MB=1024     # less data than this says nothing
B_MAX_S=600       # time limit of each step (seconds)
B_WRITE_S=1800    # time limit of the write step: enough for 10 GB at 5.6 MB/s
B_STEP=2          # seconds between samples
B_SLOW=15         # reads below this many MB/s are slow
B_KEEP=50         # results to keep
BENCH=$DATA_DIR/bench
BR=$RUN/bench

# bench_migrating: print the first app that is being moved; fails if there is none
bench_migrating() {
  local f p
  for f in "$RUN"/migrating.* "$RUN"/mjob.*.pid; do
    [ -e "$f" ] || continue
    p=${f#"$RUN"/migrating.}; p=${p#"$RUN"/mjob.}; p=${p%.pid}
    if migrating_active "$p" || job_alive "$p"; then echo "$p"; return 0; fi
  done
  return 1
}

# ---------------------------------------------------------------- measuring

meta() { echo "$*" >> "$BR.meta"; }

# bench_point <P|T|E> [step]: record the card's own counters, so data served from RAM never counts
bench_point() {
  local r= w= _
  read -r UP _ < /proc/uptime
  read -r _ _ r _ _ _ w _ < "$BDEV/stat"
  [ -n "$w" ] && echo "$1 $UP $r $w $2" >> "$BR.raw"
}

bench_kill_cur() { local p; p=$(cat "$BR.cur" 2>/dev/null); [ -n "$p" ] && kill -9 "$p" 2>/dev/null; }

# bench_sampler <deadline>: background loop of a step; also enforces its time limit
bench_sampler() {
  while :; do
    # keeps the device from suspending with the screen off; expires by itself if we die
    echo "sd-redirect-bench 20000000000" > /sys/power/wake_lock
    sleep "$B_STEP"
    [ -d "/proc/$$" ] || { bench_kill_cur; exit; }  # the test itself was killed
    bench_point T
    [ -f "$BR.ios" ] || cat "/sys/kernel/debug/$HOST/ios" > "$BR.ios"  # the bus clock is only on while busy
    [ "${UP%.*}" -ge "$1" ] && : > "$BR.stop"
    { [ -f "$BR.stop" ] || [ -f "$BR.cancel" ]; } && bench_kill_cur
  done 2>/dev/null
}

bench_begin() {  # bench_begin <step> <MB> [max seconds]
  sync
  echo 3 2>/dev/null > /proc/sys/vm/drop_caches
  rm -f "$BR.stop"
  OWN0=$(own_read)
  bench_point P "$1"
  echo "$1 $(awk -v m="$2" 'BEGIN { printf "%.0f", m * 1024 }')" > "$BR.phase"
  bench_sampler $((${UP%.*} + ${3:-$B_MAX_S})) &
  SAMPLER=$!
}

bench_end() {  # bench_end <step>
  bench_point E "$1"
  # -9: on Android, a TERM for the sampler also sets off our own TERM trap when we run in the background
  kill -9 "$SAMPLER" 2>/dev/null; wait "$SAMPLER" 2>/dev/null; SAMPLER=
  meta "own_$1 $(own_read | awk -v a="$OWN0" '{ printf "%.0f", $1 - a }')"
}

# own_read: bytes this process and its finished children read from storage. The rest was read by someone else.
own_read() { awk '$1 == "read_bytes:" { print $2; f = 1 } END { if (!f) print 0 }' "/proc/$$/io" 2>/dev/null; }

bench_over() { [ -f "$BR.stop" ] || [ -f "$BR.cancel" ]; }

# bench_dd <dd arguments>: run dd so that it can be stopped; failures that we didn't cause count as errors
bench_dd() {
  local rc
  dd "$@" 2>"$BR.dd" &
  echo $! > "$BR.cur"
  wait $! 2>/dev/null; rc=$?
  rm -f "$BR.cur"
  [ $rc = 0 ] || bench_over || { ERRORS=$((ERRORS + 1)); return 1; }
}

# ---------------------------------------------------------------- the job

# bench_pick: list the files to read as "<MB> <time it was put on the card, or 0> <path>", oldest first.
# ext4/f2fs keep a change time that copying a file sets; exFAT and FAT have only the modification time, which often
# survives copying, so there the age is unknown (0) and the biggest files are used.
bench_pick() {
  find "$MNT" -type f -size +67108863c -exec stat -c '%s %Z %n' {} + 2>/dev/null \
    | awk -v fs="$FS_TYPE" -v tmp="$TMPF" '
        /^[0-9]+ [0-9]+ \// {
          p = $0; sub(/^[0-9]+ [0-9]+ /, "", p)
          if (index(p, tmp) != 1) printf "%d %s %.0f %s\n", ($1 < 524288000), (fs ~ /^(ext4|f2fs)$/ ? $2 : 0), $1 / 1048576 - 0.5, p
        }' \
    | sort -k1,1n -k2,2n -k3,3nr \
    | awk -v goal="$B_READ_MB" -v cap="$B_FILE_MB" '
        t < goal && n < 200 {
          mb = $3 > cap ? cap : $3; if (mb > goal - t) mb = goal - t
          t += mb; n++; a = $2; p = $0; sub(/^[0-9]+ [0-9]+ [0-9]+ /, "", p)
          print mb, a, p
        }'
}

bench_facts() {  # what we know about the card and its slot
  local disk f v
  disk=$(readlink -f "$BDEV")
  [ -f "$disk/partition" ] && disk=${disk%/*}
  DISK=${disk##*/}
  HOST=$(echo "$disk" | sed -n 's|.*/mmc_host/\(mmc[0-9]*\)/.*|\1|p')
  meta "uuid $UUID"
  meta "fs $FS_TYPE"
  for f in name manfid oemid date serial; do
    v=$(tr -cd 'A-Za-z0-9 ./_-' < "$disk/device/$f" 2>/dev/null)
    [ $f = date ] && f=made
    [ -n "$v" ] && meta "$f $v"
  done
  v=$(cat "$disk/size" 2>/dev/null)
  [ -n "$v" ] && meta "gb $(awk -v s="$v" 'BEGIN { printf "%.0f", s * 512 / 1e9 }')"
}

bench_bus() {  # slot mode and its maximum speed, from debugfs (not available on every device)
  [ -s "$BR.ios" ] || return
  awk '
    /^clock:/ && !c { c = $2 }
    /^actual clock:/ && $3 > 0 { c = $3 }
    /^bus width:/ { w = $0; sub(/.*\(/, "", w); w += 0 }
    /^timing spec:/ { t = $0; sub(/.*\(/, "", t); sub(/\).*/, "", t); sub(/^sd uhs /, "", t) }
    END {
      if (c > 0 && w > 0) printf "bus %.0f\n", c * w / 8e6 * (t ~ /DDR/ ? 2 : 1)
      gsub(/[^A-Za-z0-9 .-]/, "", t); if (t != "") print "mode " t
    }' "$BR.ios" >> "$BR.meta"
  : > "$BR.ios"  # keep the file, so it is not sampled again
}

bench_stopped() {  # cancelled, or the card is gone
  [ -f "$BR.cancel" ] && { echo "Test cancelled."; return 0; }
  sd_mounted "$UUID" || { echo "The SD card was removed during the test."; return 0; }
  return 1
}

# bench_room <folder> <MB>: is there this much free space? Sets FREE_MB.
bench_room() {
  FREE_MB=$(df -k "$1" 2>/dev/null | awk 'NR == 2 { printf "%d", $4 / 1024 }')
  [ "${FREE_MB:-0}" -ge "$2" ]
}

bench_write_read() {
  local left=$B_WRITE_MB n=0 mb f got
  bench_room "$MNT" $((B_WRITE_MB + B_SPARE_MB)) || { meta "nowrite 1"; return 0; }

  bench_begin write "$B_WRITE_MB" "$B_WRITE_S"
  while [ $left -gt 0 ] && ! bench_over; do
    n=$((n + 1)); mb=$left
    [ $mb -gt $B_PART_MB ] && mb=$B_PART_MB
    bench_dd if=/dev/urandom of="$TMPF.$n" bs=1048576 count=$mb conv=fsync || break
    left=$((left - mb))
  done
  bench_end write
  bench_stopped && return 4
  got=$(stat -c %s "$TMPF".* 2>/dev/null | awk '{ t += $1 } END { printf "%.0f", t / 1048576 }')
  [ "${got:-0}" -ge 256 ] || return 0

  bench_begin new "$got"
  for f in "$TMPF".*; do
    bench_over && break
    bench_dd if="$f" of=/dev/null bs=1048576 || break
  done
  bench_end new
  rm -f "$TMPF".*
  bench_stopped && return 4
  return 0
}

bench_job() {  # bench-job <uuid> [--write]: worker of `bench start`
  local maj mb age path total n=0 id p first=
  UUID=$1; MNT=/mnt/media_rw/$UUID; TMPF=$MNT/.sd-redirect-test.tmp; ERRORS=0
  echo $$ > "$RUN/bench-job.pid"
  trap bench_cleanup EXIT
  trap 'echo "The test was stopped by a signal."; echo 130 > "$BR.rc"; exit 130' INT TERM
  if p=$(bench_migrating); then echo "$p is being moved. Try again when that is done."; return 1; fi
  echo "find 0" > "$BR.phase"
  maj=$(awk -v m="$MNT" '$5 == m { d = $3 } END { print d }' /proc/self/mountinfo)
  FS_TYPE=$(awk -v m="$MNT" '$2 == m { t = $3 } END { print t }' /proc/mounts)
  BDEV=/sys/dev/block/$maj
  [ -n "$maj" ] && [ -r "$BDEV/stat" ] || { echo "Can't read the SD card's counters ($MNT, device ${maj:-unknown})."; return 1; }
  bench_facts
  read -r UP _ < /proc/uptime
  meta "date $(date +%s)"; meta "boot $UP"
  rm -f "$TMPF".*

  bench_pick > "$BR.files"
  bench_stopped && return 4
  total=$(awk '{ t += $1 } END { print t + 0 }' "$BR.files")
  if [ "$total" -ge "$B_MIN_MB" ]; then
    bench_begin old "$total"
    # the list is on fd 5, so nothing in the loop can swallow it
    while read -r mb age path <&5; do
      bench_over && break
      sd_mounted "$UUID" || break
      n=$((n + 1))
      [ "$age" = 0 ] && age=unknown || age=$(date -d "@$age" +%F 2>/dev/null)
      [ $n = 1 ] && { first=$path; [ "$age" = unknown ] || meta "since $age"; }
      meta "file $n $mb ${age:-unknown}"
      bench_dd if="$path" of=/dev/null bs=1048576 count="$mb"
    done 5< "$BR.files"
    bench_end old
    bench_stopped && return 4
  elif [ "$2" != --write ]; then
    echo "There isn't enough data on the card to test: at least 1 GB in files over 64 MB is needed. Turn on the write test to use a temporary file instead."
    return 1
  fi
  bench_bus

  if [ "$2" = --write ]; then
    bench_write_read || return $?
    bench_bus
    if ! grep -q ' old$' "$BR.raw" && ! grep -q ' new$' "$BR.raw"; then
      echo "There isn't enough data or free space on the card to test it."; return 1
    fi
  fi

  if [ -n "$first" ] && bench_calc summary | grep -q '"verdict":"slow"'; then
    bench_begin recheck 256 20
    bench_dd if="$first" of=/dev/null bs=1048576 count=256
    bench_end recheck
    bench_stopped && return 4
  fi

  meta "errors $ERRORS"
  dmesg 2>/dev/null | awk -v b="$(sed -n 's/^boot //p' "$BR.meta")" -v h="${HOST:-$DISK}" -v d="$DISK" '
    { t = $0; sub(/^[^[]*\[ */, "", t) }
    t + 0 >= b && (index($0, h) || index($0, d)) && tolower($0) ~ /error|timeout|timed out|crc|fail/ && n++ < 20' > "$BR.kmsg"
  meta "kerr $(wc -l < "$BR.kmsg")"
  id=$(date +%Y%m%d-%H%M%S)
  meta "id $id"
  mkdir -p "$BENCH"
  bench_calc json > "$BENCH/$id.json"
  { bench_calc report; [ -s "$BR.kmsg" ] && { echo; echo "Kernel messages about the card:"; cat "$BR.kmsg"; }; } > "$BENCH/$id.txt"
  set -- "$BENCH"/*.json
  while [ $# -gt "$B_KEEP" ]; do rm -f "$1" "${1%.json}.txt"; shift; done
  echo "$id" > "$BR.id"
  log "SD card test $id: $(bench_calc summary | sed 's/.*"verdict":"\([a-z]*\)".*/\1/')"
}

bench_cleanup() {
  [ -n "$SAMPLER" ] && kill -9 "$SAMPLER" 2>/dev/null
  kill_desc $$ -
  rm -f "$TMPF".*
  echo sd-redirect-bench 2>/dev/null > /sys/power/wake_unlock
}

# ---------------------------------------------------------------- evaluating

# bench_calc <summary|json|report>: turn the counter readings into speeds and a verdict. Works on a running test too.
# A read sample is slow below $B_SLOW. The faulty card this is based on read at 1-13 MB/s when slow and 40-90 when fast.
#   vlow   even the fastest sample was slow: not normal for a working card
#   slow   three slow samples in a row, on a card that was also faster
#   low    no slowdown, but the fastest sample is below a quarter of what the slot allows: maybe just a basic card
bench_calc() {
  [ -s "$BR.raw" ] || return 1
  awk -v out="$1" -v limit="$B_SLOW" '
    function f1(x) { return sprintf("%.1f", x) }
    function add(dt, d) { ns++; sp[ns] = d / dt; sph[ns] = ph; st[ns] = $2 - t0[ph]; sdt[ns] = dt; cum[ns] = mb[ph] }
    NR == FNR { k = $1; sub(/^[^ ]+ ?/, ""); if (k == "file") file[++nf] = $0; else m[k] = $0; next }
    $1 == "P" { ph = $5; steps[++np] = ph; t0[ph] = pt = $2; pr = $3; pw = $4; next }
    ph != "" && ($1 == "T" || $1 == "E") {
      dt = $2 - pt; r = ($3 - pr) * 512 / 1e6; w = ($4 - pw) * 512 / 1e6
      d = ph == "write" ? w : r
      if (dt >= 1) add(dt, d)
      mb[ph] += d; other[ph] += ph == "write" ? 0 : w; secs[ph] += dt
      pt = $2; pr = $3; pw = $4
      if ($1 == "E") ended[ph] = 1
    }
    END {
      # fast speed: the fastest read sample, as a faulty card may be fast for only the first few seconds
      for (i = 1; i <= ns; i++) if (sph[i] == "old" || sph[i] == "new") {
        nq++
        if (sp[i] > fast) fast = sp[i]
      }

      for (i = 1; i <= ns; i++) {
        p = sph[i]
        if (!(p in lo) || sp[i] < lo[p]) lo[p] = sp[i]
        if (sp[i] > hi[p]) hi[p] = sp[i]
        if (sp[i] < limit && p != "write") {  # the limit is for reads
          run = (i > 1 && sph[i - 1] == p) ? run + 1 : 1
          slowsecs[p] += sdt[i]
          if (run == 3 && !(p in slow)) { slow[p] = 1; at[p] = cum[i - 2] }
        } else run = 0
      }

      for (i = 1; i <= np; i++) { p = steps[i]
        if (!(p in lo)) lo[p] = hi[p] = secs[p] > 0 ? mb[p] / secs[p] : 0  # too short for a sample
        if (p == "old" || p == "new") {
          x = mb[p] - m["own_" p] / 1e6; if (x < 0 || !ended[p]) x = 0
          foreign += x + other[p]; total += mb[p]
        } }

      n = 0; for (i = 1; i <= ns && n < 3; i++) if (sph[i] == "old") { before += sp[i]; n++ }
      if (n) before /= n
      now = secs["recheck"] > 0 ? mb["recheck"] / secs["recheck"] : 0

      if (m["errors"] > 0) verdict = "bad"
      else if (nq < 5) verdict = "short"
      else if (foreign > 100 && foreign > total * 0.1) verdict = "busy"
      else if (fast < limit) verdict = "vlow"
      else if (slow["old"] || slow["new"]) verdict = "slow"
      else if (fast < m["bus"] / 4) verdict = "low"
      else verdict = "ok"

      if (out != "report") {
        printf "{\"id\":\"%s\",\"date\":%.0f,\"card\":\"%s\",\"gb\":%d,\"fs\":\"%s\",\"mode\":\"%s\",\"bus\":%d", \
          m["id"], m["date"], m["name"], m["gb"], m["fs"], m["mode"], m["bus"]
        printf ",\"since\":\"%s\",\"fast\":%s,\"limit\":%s,\"verdict\":\"%s\",\"foreignMB\":%.0f,\"errors\":%d,\"kerr\":%d,\"nowrite\":%s", \
          m["since"], f1(fast), f1(limit), verdict, foreign, m["errors"], m["kerr"], (m["nowrite"] ? "true" : "false")
        if (now) printf ",\"recheck\":[%s,%s]", f1(before), f1(now)
        printf ",\"steps\":["
        for (i = 1; i <= np; i++) { p = steps[i]
          printf "%s{\"p\":\"%s\",\"mb\":%.0f,\"secs\":%.0f,\"max\":%s,\"avg\":%s,\"min\":%s,\"slow\":%s,\"slowSecs\":%.0f,\"atMB\":%.0f}", (i > 1 ? "," : ""), \
            p, mb[p], secs[p], f1(hi[p]), f1(secs[p] > 0 ? mb[p] / secs[p] : 0), f1(lo[p]), (slow[p] ? "true" : "false"), slowsecs[p], at[p] }
        print "]}"
        if (out == "json") {
          printf "["
          for (i = 1; i <= ns; i++) printf "%s[\"%s\",%s,%s]", (i > 1 ? "," : ""), sph[i], f1(st[i]), f1(sp[i])
          print "]"
        }
        exit
      }

      name["old"] = "Read, existing files"; name["write"] = "Write, temporary file"
      name["new"] = "Read, temporary file"; name["recheck"] = "Read, first file again"
      res["ok"] = "No slowdown seen in this test. This does not prove that the card is healthy."
      res["slow"] = "Slowdown detected."
      res["vlow"] = "Very slow during the whole test (at most about " f1(fast) " MB/s). The card is probably faulty, or has a bad connection."
      res["low"] = "No slowdown seen, but the card was slow during the whole test (about " f1(fast) " MB/s). This can be normal for a basic or older card."
      res["busy"] = "Inconclusive: other apps used the card during the test."
      res["short"] = "Inconclusive: the test was too short."
      res["bad"] = "The card returned errors."
      print "SD Redirect: SD card test " m["id"]
      print ""
      print "Result:       " res[verdict]
      printf "Card:         %s, %d GB, manufacturer %s, OEM %s, made %s\n", m["name"], m["gb"], m["manfid"], m["oemid"], m["made"]
      print "Filesystem:   " m["fs"]
      print "Slot:         " (m["bus"] ? m["mode"] ", up to " m["bus"] " MB/s" : "unknown")
      print "Slow means:   below " limit " MB/s, for at least 3 samples in a row"
      print "Read errors:  " m["errors"] + 0
      print "Kernel errors about the card: " m["kerr"] + 0
      printf "Read by other apps during the test: about %.0f MB\n\n", foreign
      printf "%-24s %9s %9s %9s %9s  %s\n", "MB/s", "highest", "average", "lowest", "data MB", "time below " limit " MB/s"
      for (i = 1; i <= np; i++) { p = steps[i]
        x = p == "write" ? "-" : sprintf("%.0f s (%.0f%%)", slowsecs[p], secs[p] > 0 ? slowsecs[p] * 100 / secs[p] : 0)
        printf "%-24s %9s %9s %9s %9.0f  %s\n", name[p], f1(hi[p]), f1(secs[p] > 0 ? mb[p] / secs[p] : 0), f1(lo[p]), mb[p], x }
      if (nf) {
        print "\nFiles read (names left out): number, MB, date put on the card"
        for (i = 1; i <= nf; i++) print "  " file[i]
      }
      print "\nSamples: seconds into the step, MB/s"
      for (i = 1; i <= ns; i++) {
        if (sph[i] != sph[i - 1]) print name[sph[i]] ":"
        printf "  %6s %7s%s\n", f1(st[i]), f1(sp[i]), (sp[i] < limit && sph[i] != "write" ? "  slow" : "")
      }
    }' "$BR.meta" "$BR.raw"
}

# ---------------------------------------------------------------- commands

bench_start() {
  local uuid p write=
  [ "$1" = --write ] && write=1
  uuid=$(sd_uuid)
  [ -n "$uuid" ] || { echo "No SD card is mounted."; return 1; }
  exec 8>"$RUN/benchlock"
  lock_fd 8 || { echo "A test is already starting."; return 1; }
  bench_active && { echo "A test is already running."; return 1; }
  if p=$(bench_migrating); then echo "$p is being moved. Try again when that is done."; return 1; fi
  bench_room "$DATA_DIR" "$B_DATA_MB" || {
    echo "Internal storage is almost full (${FREE_MB:-0} MB free). The test needs $B_DATA_MB MB there to save its results."
    return 1
  }
  if [ -n "$write" ]; then
    rm -f "/mnt/media_rw/$uuid/.sd-redirect-test.tmp".*  # left by a test that was killed
    bench_room "/mnt/media_rw/$uuid" $((B_WRITE_MB + B_SPARE_MB)) || {
      echo "The write test needs 11 GB of free space on the SD card, but only $(awk -v m="${FREE_MB:-0}" 'BEGIN { printf "%.1f", m * 1.048576 / 1000 }') GB is free. Free up space or turn off the write test."
      return 1
    }
  fi
  rm -f "$BR".*
  $SETSID /system/bin/sh "$SELF" bench-job "$uuid" ${write:+--write} </dev/null >"$BR.out" 2>&1 8>&- &
  echo $! > "$RUN/bench-job.pid"
  exec 8>&-
  echo "SD card test started"
}

# progress [--clear]: line 1 "<running|done|died|none> <rc|-> <step> <doneKB> <totalKB> <id|->", then the JSON lines
# (summary, samples) while running, or the job's message once it has ended. --clear forgets an ended test.
bench_progress() {
  local st=none rc=- step=find total=0 _
  if bench_active; then st=running
  elif [ -f "$BR.rc" ]; then st=done; rc=$(cat "$BR.rc")
  elif [ -f "$RUN/bench-job.pid" ]; then st=died
  fi
  read -r step total _ 2>/dev/null < "$BR.phase"
  echo "$st $rc ${step:-find} $(awk -v s="$step" '
    $1 == "P" { a = $3; b = $4 } { r = $3; w = $4 }
    END { printf "%.0f", (s == "write" ? w - b : r - a) / 2 }' "$BR.raw" 2>/dev/null || echo 0) ${total:-0} $(cat "$BR.id" 2>/dev/null || echo -)"
  if [ $st = running ]; then bench_calc json 2>/dev/null; else cat "$BR.out" 2>/dev/null; fi
  [ "$1" = --clear ] && [ $st != running ] && rm -f "$BR".* "$RUN/bench-job.pid"
  return 0
}

bench_cancel() {
  bench_active || { echo "No test is running."; return 1; }
  : > "$BR.cancel"
  kill_desc "$(cat "$RUN/bench-job.pid")" -
  echo "cancelling the SD card test"
}

cmd_bench() {
  local f
  case $2 in *[!0-9-]*) [ "$1" = show ] && { echo "invalid id: $2"; return 1; } ;; esac
  case $1 in
    start) bench_start "$2" ;;
    progress) bench_progress "$2" ;;
    cancel) bench_cancel ;;
    history) for f in "$BENCH"/*.json; do [ -f "$f" ] && head -n 1 "$f"; done; return 0 ;;
    show) cat "$BENCH/$2.json" ;;
    *) echo "usage: sd-redirect bench <start [--write]|progress [--clear]|cancel|history|show <id>>"; return 1 ;;
  esac
}
