# sd-perms.sh - the "Fix permissions" button behind the WebUI's Tools tab. Sourced by sd-redirect (`perms` and
# `fix-perms` commands), whose helpers and variables it uses; the rules are at PERM_TEST there.
#
# A detached job, in up to three separate runs:
#   scan   list what needs a change; only reads
#   fix    change the listed items that still need it, after saving their owner and mode
#   undo   put back what the last fix changed
#
# State in $RUN: perms-job.pid, and perms.*:
#   uuid  card that was scanned        list  "<uid> <gid> <mode> <path>" per item to fix; exists once a scan is complete
#   phase "<scan|fix|undo> <total>"    n     items done so far
#   out   result as JSON, or a message rc    exit code (0 done, 1 failed, 4 cancelled)
#   txt   result as text               cancel  cancel requested
# $DATA_DIR/perms.undo: the card's uuid, then "<uid> <gid> <mode> <path>" from before the last fix.
#
# Copyright (C) 2026 FadedAtlas. Licensed under GPL-3.0 (see LICENSE), with an additional attribution
# term under section 7(b): see "Additional terms" in README.md.

PR=$RUN/perms
UNDO=$DATA_DIR/perms.undo
P_BATCH=1000  # items per batch; cancelling takes effect between batches
P_SHOW=200    # paths handed to the WebUI
NL='
'

items() { if [ "$1" = 1 ]; then echo "1 item"; else echo "$1 items"; fi; }

# perms_result <exit code> <text> [JSON fields]: the job's result
perms_result() {
  echo "$2" > "$PR.txt"
  printf '{"text":"%s"%s}\n' "$(echo "$2" | json_str)" "$3" > "$PR.out"
  return "$1"
}
json_str() { LC_ALL=C awk '{ gsub(/[[:cntrl:]]/, "?"); gsub(/[\\"]/, "\\\\&"); print }'; }

# perms_ready <uuid>: the card is there and can be changed; prints why not
perms_ready() {
  local m
  m=$(sd_mount "$1") || { echo "SD card $1 is not mounted."; return 1; }
  case ",${m#* }," in *,ro,*) echo "The SD card is mounted read-only, so nothing can be changed."; return 1 ;; esac
}

# ---------------------------------------------------------------- scan

# perms_media: "<uid> <gid> <gid>..." of MediaProvider, through which apps reach the card
perms_media() {
  local p
  p=$({ pkg_pids com.android.providers.media.module; pkg_pids com.google.android.providers.media.module; } | head -n 1)
  [ -n "$p" ] && awk '$1 == "Uid:" { u = $2 } $1 == "Gid:" { g = $2 } $1 == "Groups:" { $1 = ""; print u, g, $0 }' "/proc/$p/status"
}

perms_scan() {
  local mnt=/mnt/media_rw/$UUID m fs skip= total fix nl rc
  m=$(sd_mount "$UUID") || { echo "SD card $UUID is not mounted."; return 1; }
  fs=${m%% *}
  if ! unix_fs "$UUID"; then
    perms_result 0 "Nothing to fix: on this SD card's filesystem ($fs), apps can access all files." ',"all":0,"fix":0'; return
  fi
  perms_ready "$UUID" || return 1

  # Left out: folders that belong to root on purpose, and other filesystems mounted below the card.
  # No -xdev instead: it would also leave out btrfs subvolumes.
  set -- -path "$mnt/lost+found" -o -path "$mnt/Android/data/.sd-redirect" -o -path "$mnt/Android/obb/.sd-redirect"
  awk -v m="$mnt/" 'index($2, m) == 1 { print $2 }' /proc/mounts | sed 's/\\/\\0/g' > "$PR.mnt"
  while IFS= read -r m; do
    m=$(printf '%b' "$m" | sed 's/[][*?\\]/\\&/g')
    set -- "$@" -o -path "$m"
  done < "$PR.mnt"

  # one line per item: F = to fix, N = to fix but has a line break in its path, . = fine
  { find "$mnt" \( "$@" \) -prune -o \( $PERM_TEST \( -path "*$NL*" -printf 'N\n' -o -printf 'F %U %G %m %p\n' \) \
      -o -printf '.\n' \); echo $? > "$PR.frc"; } 2> "$PR.err" \
    | LC_ALL=C awk -v list="$PR.tmp" '
        BEGIN { printf "" > list }
        { n++ }
        /^F / { f++; print substr($0, 3) > list }
        /^N/ { s++ }
        END { print n + 0, f + 0, s + 0 }' > "$PR.count"
  rc=$?
  [ -f "$PR.cancel" ] && { perms_result 4 "Cancelled, nothing was changed."; return; }
  sd_mounted "$UUID" || { echo "The SD card was removed during the check."; return 1; }
  read -r total fix nl 2>/dev/null < "$PR.count"
  # files may disappear while we look (apps are running); any other error means that the list is incomplete
  if [ "$(cat "$PR.frc" 2>/dev/null)" != 0 ] && { [ ! -s "$PR.err" ] || grep -qv ': No such file or directory$' "$PR.err"; } \
     || [ $rc != 0 ] || [ "$(wc -l < "$PR.tmp")" != "$fix" ]; then
    echo "The check is incomplete, so nothing was changed. Not all files could be read."
    head -n 5 "$PR.err"
    return 1
  fi
  mv "$PR.tmp" "$PR.list"
  [ "$nl" = 0 ] && skip= || skip=" Skipped $(items "$nl") with a line break in the name."
  if [ "$fix" = 0 ]; then
    rm -f "$PR.list"
    perms_result 0 "Nothing to fix: apps can access all $(items "$total").$skip" ",\"all\":$total,\"fix\":0"; return
  fi
  perms_summary "$mnt" "$total" "$fix" "$nl" "$skip"
}

# perms_summary <mount> <all> <to fix> <skipped> <skipped text>: totals, items per app and the first paths.
# "Blocked" means that MediaProvider can't even read the item.
perms_summary() {
  local f blocked
  f=$(LC_ALL=C awk -v m="$1/" -v show="$P_SHOW" -v ids="$(perms_media)" '
    BEGIN { n = split(ids, a, " "); for (i = 2; i <= n; i++) grp[a[i]] = 1; uid = a[1]; b = n ? 0 : -1 }
    function esc(s) { gsub(/[[:cntrl:]]/, "?", s); gsub(/[\\"]/, "\\\\&", s); return s }
    {
      p = $0; sub(/^[0-9]+ [0-9]+ [0-9]+ /, "", p); p = substr(p, length(m) + 1)
      if (n) { k = length($3); d = substr("000" $3, k + ($1 == uid ? 1 : ($2 in grp) ? 2 : 3), 1); if (d + 0 < 4) b++ }
      c = split(p, q, "/"); app = ""
      if (c > 2 && q[1] == "Android" && (q[2] == "data" || q[2] == "obb") && q[3] ~ /^[A-Za-z0-9._]+$/) app = q[3]
      num[app]++
      if (NR <= show) paths = paths (NR > 1 ? "," : "") "\"" esc(p == "" ? "(the card itself)" : p) "\""
    }
    END {
      printf "\"blocked\":%d,\"apps\":[", b
      for (x in num) printf "%s[\"%s\",%d]", (i2++ ? "," : ""), x, num[x]
      printf "],\"paths\":[%s]\n", paths
    }' "$PR.list") || { echo "Could not evaluate the check."; return 1; }
  blocked=${f#*:}; blocked=${blocked%%,*}
  perms_result 0 "$3 of $(items "$2") need fixing$([ "$blocked" -ge 0 ] && echo " ($blocked blocked, $(($3 - blocked)) not open to everyone)").$5" \
    ",\"all\":$2,\"fix\":$3,\"skipped\":$4,$f"
}

# ---------------------------------------------------------------- fix

# perms_batch <list>: read up to $P_BATCH lines from fd 5 into $PR.b; fails at the end of the list
perms_batch() {
  local i=0 l
  : > "$PR.b"
  while [ $i -lt $P_BATCH ] && IFS= read -r l <&5; do
    print -r -- "$l"; i=$((i + 1))
  done > "$PR.b"
  N=$i
  [ $i -gt 0 ]
}

# perms_find <tests> <action...>: run find on exactly the batch's items. Errors go to $PR.err.
perms_find() {
  local t=$1
  shift
  sed 's/^[0-9]* [0-9]* [0-9]* //' "$PR.b" | tr '\n' '\0' \
    | T=$t A=$1 F=$2 xargs -0 -r -n 200 sh -c 'set -f; exec find "$@" -maxdepth 0 $T $A ${F:+"$F"}' sh 2>> "$PR.err"
}
# perms_now <tests>: current "<uid> <gid> <mode> <path>" of the batch's items that match
perms_now() { perms_find "$1" -printf '%U %G %m %p\n'; }

perms_fix() {
  local n=0 fixed=0 failed=0 gone=0 want left there e= rc=0 saved= text
  UUID=$(cat "$PR.uuid")
  [ -f "$PR.list" ] || { echo "Nothing was checked yet."; return 1; }
  perms_ready "$UUID" || return 1
  : > "$PR.err"; : > "$PR.failed"
  exec 5< "$PR.list"
  while perms_batch; do
    [ -f "$PR.cancel" ] && { rc=4; e=Cancelled.; break; }
    sd_mounted "$UUID" || { rc=1; e="The SD card was removed."; break; }
    # the list may be old: look again, and only touch what still needs it
    there=$(perms_now '( -type d -o -type f )' | wc -l)
    perms_now "$PERM_TEST" > "$PR.now"
    want=$(wc -l < "$PR.now")
    gone=$((gone + N - there)); n=$((n + N))
    if [ "$want" -gt 0 ]; then
      if ! { [ -n "$saved" ] || echo "$UUID" > "$UNDO"; } || ! cat "$PR.now" >> "$UNDO"; then
        [ -n "$saved" ] || rm -f "$UNDO"
        rc=1; e="Could not save the undo data on internal storage."; break
      fi
      mv "$PR.now" "$PR.b"
      # as perm_fix does for a whole folder; the check below tells what didn't work
      perms_find "$PERM_ROOT" -print0 | xargs -0 -r -n 200 chown -h 1023:1023 2>> "$PR.err"
      perms_find "$PERM_SHUT" -print0 | xargs -0 -r -n 200 chmod 777 2>> "$PR.err"
      perms_now "$PERM_TEST" > "$PR.now"
      left=$(wc -l < "$PR.now")
      sed 's/^[0-9]* [0-9]* [0-9]* //' "$PR.now" >> "$PR.failed"
      failed=$((failed + left)); fixed=$((fixed + want - left))
      if [ -z "$saved" ] && [ "$left" = "$want" ]; then
        rm -f "$UNDO"; rc=1; e="The SD card's filesystem did not accept the changes, so the fix was stopped."; break
      fi
      saved=1
    fi
    echo "$n" > "$PR.n"
  done
  exec 5<&-
  sync
  rm -f "$PR.list"
  text="Fixed $(items $fixed)."
  [ $failed -gt 0 ] && { text="$text Failed: $failed."; [ -n "$e" ] || rc=1; }
  [ $gone -gt 0 ] && text="$text No longer there: $gone."
  [ -n "$e" ] && text="$e $text"
  log "permissions: $text"
  [ $failed -gt 0 ] && { head -n 20 "$PR.failed"; grep -v ': No such file or directory$' "$PR.err" | head -n 5; } > "$PR.more"
  perms_result $rc "$text" ",\"fixed\":$fixed,\"failed\":$failed,\"undo\":$([ -n "$saved" ] && echo true || echo false),\"more\":\"$(
    [ -f "$PR.more" ] && json_str < "$PR.more" | awk '{ printf "%s%s", (NR > 1 ? "\\n" : ""), $0 }')\""
}

# ---------------------------------------------------------------- undo

# perms_undo_plan: lines of $PR.b (before the fix) whose item is still as the fix left it ($PR.now: how it is now),
# sorted so that equal values follow each other. The fix set the owner from root to 1023:1023 and the mode to 777;
# a changed owner also drops setuid/setgid bits, so only the last three digits of the mode are compared.
perms_undo_plan() {
  LC_ALL=C awk '
    function path(s) { sub(/^[0-9]+ [0-9]+ [0-9]+ /, "", s); return s }
    function low(m) { m = "000" m; return substr(m, length(m) - 2) }
    NR == FNR { now[path($0)] = $1 " " $2 " " $3; next }
    (p = path($0)) in now {
      split(now[p], c, " ")
      own = c[1] == $1 && c[2] == $2
      if (own && c[3] == $3) next
      if (!own && !($1 == 0 && c[1] == 1023 && c[2] == 1023)) next
      if (low(c[3]) != "777" && low(c[3]) != low($3)) next
      print
    }' "$PR.now" "$PR.b" | LC_ALL=C sort
}

perms_undo() {
  local n=0 done_n=0 failed=0 total k l o g m e= rc=0 text
  [ -f "$UNDO" ] || { echo "There is nothing to undo."; return 1; }
  UUID=$(head -n 1 "$UNDO")
  sd_mounted "$UUID" || { echo "The last fix was made on SD card $UUID, which is not mounted."; return 1; }
  perms_ready "$UUID" || return 1
  : > "$PR.err"
  exec 5< "$UNDO"
  read -r l <&5
  while perms_batch; do
    [ -f "$PR.cancel" ] && { rc=4; e=Cancelled.; break; }
    sd_mounted "$UUID" || { rc=1; e="The SD card was removed."; break; }
    perms_now '( -type d -o -type f )' > "$PR.now"
    perms_undo_plan > "$PR.plan"
    total=$(wc -l < "$PR.plan")
    cut -d ' ' -f 1-3 "$PR.plan" | uniq > "$PR.keys"
    while read -r o g m; do  # one owner and mode at a time
      sed -n "s/^$o $g $m //p" "$PR.plan" | tr '\n' '\0' > "$PR.paths"
      xargs -0 -r -n 200 chown -h "$o:$g" < "$PR.paths" 2>> "$PR.err"
      xargs -0 -r -n 200 chmod "$m" < "$PR.paths" 2>> "$PR.err"
    done < "$PR.keys"
    perms_now '( -type d -o -type f )' > "$PR.now"
    # planned lines that are now exactly as before the fix
    k=$(LC_ALL=C awk 'NR == FNR { now[$0]; next } $0 in now { n++ } END { print n + 0 }' "$PR.now" "$PR.plan")
    done_n=$((done_n + k)); failed=$((failed + total - k)); n=$((n + N))
    echo "$n" > "$PR.n"
  done
  exec 5<&-
  sync
  text="Undone: $(items $done_n)."
  [ $((n - done_n - failed)) -gt 0 ] && text="$text Left alone: $((n - done_n - failed)), changed since the fix or no longer there."
  [ $failed -gt 0 ] && { text="$text Failed: $failed."; rc=1; }
  [ -n "$e" ] && text="$e $text"
  [ $rc = 0 ] && rm -f "$UNDO"  # otherwise keep it, so it can be tried again
  log "permissions: $text"
  perms_result $rc "$text" ",\"undone\":$done_n,\"failed\":$failed,\"undo\":$([ $rc = 0 ] && echo false || echo true)"
}

# ---------------------------------------------------------------- the job

perms_job() {  # perms-job <scan|fix|undo> [uuid]: worker of perms_launch
  local p
  UUID=$2
  echo $$ > "$RUN/perms-job.pid"
  trap 'kill_desc $$ -' EXIT
  trap 'echo "Stopped by a signal."; echo 130 > "$PR.rc"; exit 130' INT TERM
  # stay out of the way of whatever else uses the device
  renice -n 19 $$; ionice -c 3 -p $$
  if p=$(bench_migrating); then echo "$p is being moved. Try again when that is done."; return 1; fi
  case $1 in
    scan) perms_scan ;;
    fix) perms_fix ;;
    undo) perms_undo ;;
  esac
}

# perms_launch <scan|fix|undo> [uuid]: start the job, unless something else is using the card
perms_launch() {
  local p total=0
  exec 8>"$RUN/benchlock"
  lock_fd 8 || { echo "Another job is already starting."; return 1; }
  perms_active && { echo "Permissions are already being checked or fixed."; return 1; }
  bench_active && { echo "An SD card test is running. Wait for it or cancel it first."; return 1; }
  if p=$(bench_migrating); then echo "$p is being moved. Try again when that is done."; return 1; fi
  case $1 in
    scan) rm -f "$PR".*; echo "$2" > "$PR.uuid" ;;
    fix)
      [ -f "$PR.list" ] || { echo "Nothing to fix: start with a new check."; return 1; }
      total=$(wc -l < "$PR.list") ;;
    undo)
      [ -f "$UNDO" ] || { echo "There is nothing to undo."; return 1; }
      rm -f "$PR".*; total=$(($(wc -l < "$UNDO") - 1)) ;;
  esac
  rm -f "$PR.rc" "$PR.out" "$PR.txt" "$PR.n" "$PR.cancel"
  echo "$1 $total" > "$PR.phase"
  $SETSID /system/bin/sh "$SELF" perms-job "$1" "$2" </dev/null >"$PR.msg" 2>/dev/null 8>&- &
  JOB=$!
  echo "$JOB" > "$RUN/perms-job.pid"
  exec 8>&-
}

perms_start() {
  local uuid
  uuid=$(sd_uuid)
  [ -n "$uuid" ] || { echo "No SD card is mounted."; return 1; }
  perms_launch scan "$uuid"
}

perms_clear() { rm -f "$PR".* "$RUN/perms-job.pid"; }

# perms_state: "<running|done|died|none> <rc|->"
perms_state() {
  if perms_active; then echo running -
  elif [ -f "$PR.rc" ]; then echo "done $(cat "$PR.rc")"
  elif [ -f "$RUN/perms-job.pid" ]; then echo died -
  else echo none -
  fi
}

# progress [--clear]: line 1 "<running|done|died|none> <rc|-> <scan|fix|undo> <done> <total>"; once the job has ended,
# then its result as JSON, or a message. --clear forgets an ended job, and with it the list of what to fix.
perms_progress() {
  local st phase= total=
  st=$(perms_state)
  read -r phase total 2>/dev/null < "$PR.phase"
  echo "$st ${phase:-scan} $(cat "$PR.n" 2>/dev/null || echo 0) ${total:-0}"
  case $st in running*) return 0 ;; esac
  if [ -f "$PR.out" ]; then cat "$PR.out"; else cat "$PR.msg" 2>/dev/null; fi
  [ "$1" = --clear ] && perms_clear
  return 0
}

perms_cancel() {
  perms_active || { echo "Nothing is running."; return 1; }
  : > "$PR.cancel"
  # a scan is stopped at once; a fix or undo finishes its batch, so that the undo data stays complete
  grep -q '^scan' "$PR.phase" && kill_desc "$(cat "$RUN/perms-job.pid")" -
  echo "cancelling"
}

cmd_perms() {
  case $1 in
    start) perms_start && echo "checking permissions" ;;
    progress) perms_progress "$2" ;;
    apply) perms_launch fix && echo "fixing permissions" ;;
    undo) perms_launch undo && echo "undoing the last fix" ;;
    cancel) perms_cancel ;;
    *) echo "usage: sd-redirect perms <start|progress [--clear]|apply|cancel|undo>"; return 1 ;;
  esac
}

# perms_wait: wait for the job started by perms_launch, print its result and return its exit code
perms_wait() {
  local st
  trap ': > "$PR.cancel"' INT TERM HUP
  while kill -0 "$JOB" 2>/dev/null; do wait "$JOB"; done  # a trap interrupts the wait
  trap - INT TERM HUP
  st=$(perms_state)
  case $st in done*) ;; *) echo "The job stopped unexpectedly."; cat "$PR.msg" 2>/dev/null; return 1 ;; esac
  if [ -f "$PR.txt" ]; then cat "$PR.txt"; else cat "$PR.msg"; fi
  return "${st#* }"
}

# fix-perms [--dry-run|--undo]: the same from a shell, in one go
cmd_fix_perms() {
  local rc
  case $1 in
    ''|--dry-run) ;;
    --undo) perms_launch undo || return 1; perms_wait; rc=$?; perms_clear; return $rc ;;
    *) echo "usage: sd-redirect fix-perms [--dry-run|--undo]"; return 1 ;;
  esac
  perms_start || return 1
  perms_wait; rc=$?
  if [ $rc = 0 ] && [ -f "$PR.list" ]; then
    if [ -n "$1" ]; then echo "<uid> <gid> <mode> <path>"; cat "$PR.list"
    else
      perms_launch fix || return 1
      perms_wait; rc=$?
      cat "$PR.more" 2>/dev/null
      grep -q '"undo":true' "$PR.out" && echo "To undo it: sd-redirect fix-perms --undo"
    fi
  fi
  perms_clear
  return $rc
}
