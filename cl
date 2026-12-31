#!/usr/bin/env bash
# cl: Claude Code profile manager. Profiles: ~/.claude (main) and ~/.claude-<name>.
# Bash 3.2 compatible (macOS). Needs jq, curl, claude.
set -uo pipefail

CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/cl"
CONF="${XDG_CONFIG_HOME:-$HOME/.config}/cl/config"
TTL=${CL_USAGE_TTL:-60}
OS=$(uname)
FORCE=
RESERVED=" main ls auto new sync rm swap bypass ttl hold release update help __names "
# Settings overlay of an OpenRouter API-key profile; holds the key, so mode 600.
OVL=openrouter.json
SRC=https://raw.githubusercontent.com/HT0710/claude-profiles/main/cl

die() { echo "cl: $*" >&2; exit 1; }
command -v jq >/dev/null || die "jq missing (mac: brew install jq)"

usage() {
  cat <<'EOF'
cl                  menu
cl <name> [args]    open profile (main = ~/.claude), args go to claude
cl auto [args]      open the profile last used in this folder while its prompt cache lives, else the one
                    with most room left
                    --ttl 5m|1h before or right after the name or auto: prompt cache TTL for this run
cl ls               usage table
cl new <name>       create ~/.claude-<name>, then open it to log in
cl sync [-n]        link missing shared files into every profile (-n: dry run)
cl rm <name>        move a profile to the trash
cl swap <a> <b>     exchange the logins of two profiles (Linux)
cl bypass [on|off]  show or set: launch claude with --dangerously-skip-permissions
cl ttl [5m|1h|default]
                    show or set: prompt cache TTL for every launch
cl hold <name> [release|reset|week|30m|2h|1d]
                    keep a profile out of auto and best: until release, its 5-hour or weekly reset, or a time
cl release <name>   end a hold
cl update           replace cl with the latest version from GitHub
EOF
}

valid() { [[ $1 == main || $1 =~ ^[a-z0-9_-]+$ ]] || die "bad profile name '$1'"; }

dir_of() { if [[ $1 == main ]]; then echo "$HOME/.claude"; else echo "$HOME/.claude-$1"; fi; }

profiles() {
  local d
  [[ -d $HOME/.claude ]] && echo main
  for d in "$HOME"/.claude-*; do
    # Only Claude Code config folders; other tools also use ~/.claude-* names.
    [[ -d $d && ! -L $d ]] || continue
    [[ -e $d/.claude.json || -e $d/.credentials.json || -e $d/.cl-profile ]] && echo "${d##*/.claude-}"
  done
}

mtime() { stat -c %Y "$1" 2>/dev/null || stat -f %m "$1"; }

# Prints the credentials JSON of profile $1.
creds() {
  local d svc="Claude Code-credentials"
  d=$(dir_of "$1")
  [[ -f $d/.credentials.json ]] && { cat "$d/.credentials.json"; return; }
  [[ $OS == Darwin ]] || return 1
  [[ $1 == main ]] && { security find-generic-password -s "$svc" -w 2>/dev/null; return; }
  # shortcut: keychain name for a custom CLAUDE_CONFIG_DIR is unverified; fix here if `cl ls` shows "no login" on a logged-in mac profile.
  security find-generic-password -s "$svc-$(printf '%s' "$d" | shasum -a 256 | cut -c1-8)" -w 2>/dev/null
}

# Refreshes the cached usage JSON of profile $1 when older than TTL.
fetch() {
  local f="$CACHE/$1.json" c tok exp code
  [[ -z $FORCE && -f $f ]] && (($(date +%s) - $(mtime "$f") < TTL)) && return
  [[ -f $(dir_of "$1")/$OVL ]] && { fetch_key "$1"; return; }
  c=$(creds "$1") || { echo '{"cl":"no login"}' >"$f"; return; }
  tok=$(jq -r '.claudeAiOauth.accessToken // empty' <<<"$c")
  exp=$(jq -r '.claudeAiOauth.expiresAt // 0' <<<"$c")
  [[ -n $tok ]] || { echo '{"cl":"no login"}' >"$f"; return; }
  if ((exp / 1000 < $(date +%s))); then
    # `claude auth status` renews an expired token and saves it; no model call.
    if [[ $1 == main ]]; then env -u CLAUDE_CONFIG_DIR claude auth status; else CLAUDE_CONFIG_DIR=$(dir_of "$1") claude auth status; fi >/dev/null 2>&1
    c=$(creds "$1") && tok=$(jq -r '.claudeAiOauth.accessToken // empty' <<<"$c") && exp=$(jq -r '.claudeAiOauth.expiresAt // 0' <<<"$c")
    ((exp / 1000 < $(date +%s))) && { echo '{"cl":"expired, open once"}' >"$f"; return; }
  fi
  # Token goes through stdin config so it never shows in `ps`.
  code=$(curl -s --max-time 15 -o "$f.$$" -w '%{http_code}' -K - https://api.anthropic.com/api/oauth/usage <<EOF
header = "Authorization: Bearer $tok"
header = "anthropic-beta: oauth-2025-04-20"
EOF
  )
  if [[ $code == 200 ]]; then
    mv "$f.$$" "$f"
  else
    rm -f "$f.$$"
    # Keep the last good numbers; the unchanged mtime makes the next run retry.
    jq -e .five_hour "$f" >/dev/null 2>&1 || echo "{\"cl\":\"fetch failed (HTTP ${code:-none})\"}" >"$f"
  fi
}

# Caches the OpenRouter key info (spend, limit) of profile $1.
fetch_key() {
  local f="$CACHE/$1.json" tok code
  tok=$(jq -r '.env.ANTHROPIC_AUTH_TOKEN // empty' "$(dir_of "$1")/$OVL")
  [[ -n $tok ]] || { echo '{"cl":"no key in '"$OVL"'"}' >"$f"; return; }
  code=$(curl -s --max-time 15 -o "$f.$$" -w '%{http_code}' -K - https://openrouter.ai/api/v1/key <<EOF
header = "Authorization: Bearer $tok"
EOF
  )
  if [[ $code == 200 ]]; then
    # Keep only the numbers; the response also carries a masked key label.
    jq '{data: (.data | {usage, limit, limit_remaining, limit_reset, effective_budget: {resets_at: .effective_budget.resets_at}})}' "$f.$$" >"$f.$$.new" &&
      mv "$f.$$.new" "$f" || rm -f "$f" "$f.$$.new"
    rm -f "$f.$$"
  else
    # No stale numbers: a key that fails to load (revoked, offline) must not be picked.
    rm -f "$f.$$"
    echo "{\"cl\":\"fetch failed (HTTP ${code:-none})\"}" >"$f"
  fi
}

# Sets err five week r5 rw ws fs for profile $1 from cache ("-" = none; r5/rw = time to reset, ws/fs = seconds to weekly/5-hour reset).
usage_of() {
  IFS='|' read -r err five week r5 rw ws fs < <(jq -r 'def secs: (.resets_at // "")[:19]
      | if . == "" then "-" else ((. + "Z" | fromdateiso8601) - now | floor) end;
    def left: secs | if . == "-" then . else (
      if . < 60 then "now" elif . < 3600 then "\(./60|floor)m" elif . < 86400 then "\(./3600|floor)h \(./60%60|floor)m"
        else "\(./86400|floor)d \(./3600%24|floor)h" end) end;
    def pct: .utilization | if type == "number" then floor else "-" end;
    def usd: . * 100 | round | "$\(. / 100 | floor)" + if . % 100 == 0 then "" else ".\(. % 100 + 100 | tostring | .[1:])" end;
    # usage is all-time; spend in the current limit period is limit - limit_remaining.
    def spent: if (.limit // 0) > 0 and .limit_remaining != null then .limit - .limit_remaining else .usage end;
    def key: .data | "\(spent | usd)"
      + if .limit != null then " of \(.limit | usd)" + ({monthly: " this month", weekly: " this week", daily: " today"}[.limit_reset // ""] // "")
        else " spent" end;
    # Key profiles: five = % of the spend limit, r5 = time to its reset.
    if .cl == null and .data then [key, (.data | if .limit == null then "-" elif .limit <= 0 then 100 else spent * 100 / .limit | floor end), "-",
      (.data.effective_budget // {} | left), "-", "-", "-"]
    else [(.cl // "-"), (.five_hour | pct), (.seven_day | pct), (.five_hour | left), (.seven_day | left), (.seven_day | secs), (.five_hour | secs)] end
    | map(tostring) | join("|")' "$CACHE/$1.json" 2>/dev/null || echo "bad cache|-|-|-|-|-|-")
}

B=$'\e[1m' D=$'\e[2m' R=$'\e[0m' RED=$'\e[31m' GRN=$'\e[32m' YEL=$'\e[33m' CYN=$'\e[36m' MAG=$'\e[35m' TRK=$'\e[38;5;238m' SEL=$'\e[48;5;236m'

# 12-cell bar plus percent, colored by level.
bar() {
  local n=$1 i f c=$GRN s=""
  ((n >= 70)) && c=$YEL
  ((n >= 90)) && c=$RED
  f=$(((n * 12 + 50) / 100))
  for ((i = 0; i < 12; i++)); do ((i == f)) && s+=$TRK; s+="━"; done
  printf '%s%s%s %s%3d%%%s' "$c" "$s" "$R" "$c" "$n" "$R"
}

fetch_all() {
  local p
  mkdir -p "$CACHE" && chmod 700 "$CACHE"
  for p in $(profiles); do fetch "$p" & done
  wait
}

# Prints dollar amount $1 ("$2497.80", "$2500") in cents.
cents() {
  local v=${1#\$}
  [[ $v == *.* ]] && v=${v/./} || v+=00
  echo $((10#$v))
}

# Saves that profile $1 opens in this folder, as "<epoch> <cache seconds> <profile> <folder>" with tabs.
# The epoch is when the folder moved to that profile, so opening it again keeps its cache.
remember() {
  local f=$CACHE/folders dir at ttl=3600
  dir=$(pwd -P)
  [[ $dir == *[$'\t\n']* ]] && return
  # A key is never kept, so the folder stays on the account it had.
  [[ -f $(dir_of "$1")/$OVL ]] && return
  # An hour is Claude Code's default on a subscription.
  # shortcut: promptCacheTtl in settings.json is not read, read it here if someone sets it there.
  [[ ${CLAUDE_CODE_PROMPT_CACHE_TTL:-} == 5m ]] && ttl=300
  mkdir -p "$CACHE" && chmod 700 "$CACHE"
  at=$(D=$dir P=$1 awk -F'\t' '$4 == ENVIRON["D"] && $3 == ENVIRON["P"] {print $1}' "$f" 2>/dev/null)
  { D=$dir awk -F'\t' '$4 != ENVIRON["D"]' "$f" 2>/dev/null | tail -n 199
    printf '%s\t%s\t%s\t%s\n' "${at:-$(date +%s)}" "$ttl" "$1" "$dir"; } >"$f.$$" && mv -f "$f.$$" "$f"
}

# Prints the profile last opened in this folder while its prompt cache can still be alive, or nothing.
# claude replaces cl at launch, so the folder's newest transcript tells when it was last used.
# With two profiles open in one folder, that transcript can be the other one's.
kept() {
  local dir at ttl p f used
  dir=$(pwd -P)
  IFS=$'\t' read -r at ttl p < <(D=$dir awk -F'\t' -v OFS='\t' '$4 == ENVIRON["D"] {print $1, $2, $3}' "$CACHE/folders" 2>/dev/null) || return
  f=$(ls -t "$(dir_of "$p")/projects/${dir//[^a-zA-Z0-9]/-}"/*.jsonl 2>/dev/null | head -n 1)
  [[ -n $f ]] || return
  used=$(mtime "$f")
  # An older transcript is from before the folder moved to this profile.
  ((used >= at && $(date +%s) - used < ttl)) && echo "$p"
}

# Prints the account kept() names if it has room by the gates below, so work in a folder stays on one cache.
# Else prints the profile whose weekly usage would go to waste fastest, or nothing:
# highest (weekly % left) / (hours to weekly reset), among those with >= 5% weekly left.
# The 5-hour window only gates: at 80% or more, skip; if it resets within 30 minutes, keep as a fallback
# used only when no profile is usable now.
# Key profiles bill per use while accounts are prepaid, so a key is picked only when no account is usable now.
# Among keys, the most dollars left wins; a key with no limit beats any limit.
pick_best() {
  local p pick="" score top=-1 late="" ltop=-1 keyp="" kleft left last
  last=$(kept)
  for p in $(profiles); do
    held "$p" && continue
    usage_of "$p"
    if [[ -f $(dir_of "$p")/$OVL ]]; then
      # Only a key whose spend loaded and is under its limit; negative spend would break cents.
      if [[ $err == '$'* && $err != '$-'* ]] && { [[ $five == - ]] || ((five < 100)); }; then
        if [[ $err == *' of $'* ]]; then left=${err#* of }; left=$(($(cents "${left%% *}") - $(cents "${err%% *}"))); else left=999999999999; fi
        [[ -z $keyp ]] || ((left > kleft)) && keyp=$p kleft=$left
      fi
      continue
    fi
    [[ $err == - && $five != - && $week != - && $ws != - ]] || continue
    ((100 - week < 5)) && continue
    ((ws < 60)) && ws=60
    # Integer math: % per hour x 100.
    score=$(((100 - week) * 360000 / ws))
    if ((five >= 80)); then
      [[ $fs != - ]] && ((fs <= 1800 && score > ltop)) && late=$p ltop=$score
    elif [[ $p == "$last" ]]; then
      echo "$p"
      return
    elif ((score > top)); then
      pick=$p top=$score
    fi
  done
  echo "${pick:-${keyp:-$late}}"
}

table() {
  local p e top w=6 key amt run n
  fetch_all
  top=$(pick_best)
  # Sessions only: Claude Code writes sessions/<pid>.json for each one, and claude -p or SDK runs say entrypoint sdk-*; subcommands write none.
  run=$(running | while read -r p n; do
    jq -e '(.entrypoint // "") | startswith("sdk") | not' "$(dir_of "$p")/sessions/$n.json" >/dev/null 2>&1 && echo "$p"
  done)
  for p in $(profiles); do ((${#p} > w)) && w=${#p}; done
  printf '%s  %-*s  %-4s  %-28s %-27s %-27s%s\n' "$D" "$w" name open account '5-hour' 'weekly' "$R"
  for p in $(profiles); do
    key=; [[ -f $(dir_of "$p")/$OVL ]] && key=1
    e=$(jq -r '.oauthAccount.emailAddress // "(no login)"' "$(cfg_of "$p")" 2>/dev/null || echo "(no login)")
    [[ -n $key ]] && e="OpenRouter key"
    ((${#e} > 28)) && e="${e:0:26}.."
    # Open claude sessions on this profile; blank when none.
    n=$(grep -cxF -- "$p" <<<"$run")
    ((n)) || n=
    printf '  %s%-*s%s  %-4s  %s%-28s%s ' "$CYN" "$w" "$p" "$R" "$n" "$B" "$e" "$R"
    usage_of "$p"
    if [[ -n $key ]]; then
      if [[ $err == '$'* ]]; then
        if [[ $five == - ]]; then printf '%-26s  ' ''; else printf '%s %s%-8s%s  ' "$(bar "$five")" "$D" "$r5" "$R"; fi
        amt=${err%% *}
        e=${err#* }
        printf '%s%s%s %s%-*s%s' "$B" "$amt" "$R" "$D" $((25 - ${#amt})) "${e:0:$((25 - ${#amt}))}" "$R"
      else
        printf '%s%-54s%s' "$D" "$err" "$R"
      fi
      hold_tag "$p"
      [[ $p == "$top" ]] && printf '  %s★ best%s' "$GRN" "$R"
      printf '  %s$ per use%s\n' "$MAG" "$R"
      continue
    fi
    if [[ $err != - || $five == - || $week == - ]]; then
      [[ $err == - ]] && err="no data"
      [[ $err == "no login" ]] && err=
      printf '%s%s%s' "$D" "$err" "$R"
      hold_tag "$p"
      echo
      continue
    fi
    printf '%s %s%-8s%s  %s %s%-8s%s' "$(bar "$five")" "$D" "$r5" "$R" "$(bar "$week")" "$D" "$rw" "$R"
    if held "$p"; then
      hold_tag "$p"
    elif ((five >= 100 || week >= 100)); then
      printf '  %s● full%s' "$RED" "$R"
    elif [[ $p == "$top" ]]; then
      printf '  %s★ best%s' "$GRN" "$R"
    elif ((five >= 90)); then
      printf '  %s◌ wait %s%s' "$YEL" "$r5" "$R"
    fi
    echo
  done
}

best() {
  local pick
  fetch_all
  pick=$(pick_best)
  [[ -n $pick ]] || die "no profile with room left"
  echo "$pick"
}

cfg_of() { if [[ $1 == main ]]; then echo "$HOME/.claude.json"; else echo "$(dir_of "$1")/.claude.json"; fi; }

# Prints "<profile> <pid>" for every running claude session.
running() {
  local pid line d
  for pid in $(pgrep -x claude); do
    line=$(ps eww -o command= -p "$pid" 2>/dev/null) || continue
    [[ $line == *--chrome-native-host* ]] && continue
    d=$(sed -n 's/.*CLAUDE_CONFIG_DIR=\([^ ]*\).*/\1/p' <<<"$line")
    d=${d%/}
    if [[ -z $d || $d == "$HOME/.claude" ]]; then d=main; else d=${d##*/.claude-}; fi
    echo "$d $pid"
  done
}

cwd_of() { readlink "/proc/$1/cwd" 2>/dev/null || lsof -a -p "$1" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p'; }

# Lists open claude sessions on profiles $1 and $2 ($2 optional); fails when there are none.
list_open() {
  local busy p pid
  busy=$(running | awk -v a="$1" -v b="${2:-}" '$1 == a || $1 == b')
  [[ -n $busy ]] || return 1
  printf '%s! Open claude sessions on these profiles:%s\n' "$YEL" "$R"
  printf '  %-8s %-8s %-11s %s\n' profile pid uptime folder
  while read -r p pid; do
    printf '  %-8s %-8s %-11s %s\n' "$p" "$pid" "$(ps -o etime= -p "$pid" | tr -d ' ')" "$(cwd_of "$pid" | sed "s|^$HOME|~|")"
  done <<<"$busy"
}

# Exchanges files $1 and $2; either may be missing.
xchg() {
  [[ -e $1 ]] && mv "$1" "$1.cl-swap"
  [[ -e $2 ]] && mv "$2" "$1"
  [[ -e $1.cl-swap ]] && mv "$1.cl-swap" "$2"
  return 0
}

swap() {
  local a=${1:-} b=${2:-} p ans ts t f
  # Account-tied keys in .claude.json; everything else (projects, settings) stays put.
  local acct='def acct: .key == "oauthAccount" or (.key | test("^cached|Cache$|^passes"));'
  [[ -n $a && -n $b && $a != "$b" ]] || die "usage: cl swap <a> <b>"
  valid "$a"
  valid "$b"
  for p in "$a" "$b"; do
    profiles | grep -Fxq "$p" || die "no profile '$p' (see: cl ls)"
  done
  [[ $OS == Darwin ]] && die "swap: macOS keeps logins in the Keychain; not supported yet"
  for p in "$a" "$b"; do
    [[ -f $(dir_of "$p")/.credentials.json ]] || die "'$p' has no login"
    [[ -f $(cfg_of "$p") ]] || die "'$p' has no $(cfg_of "$p")"
  done
  if list_open "$a" "$b"; then
    # A running session saves its own login when its token renews, which can undo or mix the swap.
    printf '%sThese keep their old account until restarted, and may write it back when their token renews.%s\n' "$YEL" "$R"
  fi
  read -rp "Swap logins of '$a' and '$b'? [y/N] " ans
  [[ $ans == [yY] ]] || die "cancelled"
  ts=$(date +%s)
  t=$(mktemp -d) || die "mktemp failed"
  for f in "$(dir_of "$a")/.credentials.json" "$(dir_of "$b")/.credentials.json" "$(cfg_of "$a")" "$(cfg_of "$b")"; do
    cp -p "$f" "$f.bak-cl-$ts" || die "backup failed: $f"
  done
  jq "$acct [to_entries[] | select(acct)] | from_entries" "$(cfg_of "$a")" >"$t/a" &&
    jq "$acct [to_entries[] | select(acct)] | from_entries" "$(cfg_of "$b")" >"$t/b" &&
    jq --slurpfile o "$t/b" "$acct with_entries(select(acct | not)) + \$o[0]" "$(cfg_of "$a")" >"$t/a.json" &&
    jq --slurpfile o "$t/a" "$acct with_entries(select(acct | not)) + \$o[0]" "$(cfg_of "$b")" >"$t/b.json" ||
    { rm -rf "$t"; die "reading .claude.json failed; nothing changed"; }
  # cat > keeps each file's mode and any symlink.
  cat "$t/a.json" >"$(cfg_of "$a")" && cat "$t/b.json" >"$(cfg_of "$b")" ||
    { rm -rf "$t"; die "writing .claude.json failed; logins not swapped; restore from *.bak-cl-$ts"; }
  rm -rf "$t"
  for f in .credentials.json policy-limits.json policy-limits.json.signature.json policy-limits.json.stamp.json \
    remote-settings.json remote-settings.json.synced-at; do
    xchg "$(dir_of "$a")/$f" "$(dir_of "$b")/$f"
  done
  if [[ -f $CONF ]]; then
    sed -e "s/^hold\.$a=/hold.$b=/;t" -e "s/^hold\.$b=/hold.$a=/" "$CONF" >"$CONF.tmp" && mv "$CONF.tmp" "$CONF" ||
      die "logins swapped, but moving the holds failed: $CONF"
  fi
  # A cache belongs to the login, so no folder keeps its profile.
  rm -f "$CACHE/$a.json" "$CACHE/$b.json" "$CACHE/folders"
  for p in "$a" "$b"; do
    echo "$p: $(jq -r '.oauthAccount.emailAddress // "?"' "$(cfg_of "$p")")"
  done
  echo "backups: *.bak-cl-$ts; undo: cl swap $a $b"
}

# Per-account state each profile keeps for itself; everything else links to ~/.claude.
own() {
  case "$1" in
    .credentials.json* | .claude.json* | policy-limits.json* | remote-settings.json* | \
      stats-cache.json | backups | cache | chrome) return 0 ;;
  esac
  return 1
}

# Links every ~/.claude entry missing from profile dir $1. Never replaces an existing entry,
# except settings.json of a key profile, rebuilt as main's settings plus $OVL.
mirror() {
  local src="$HOME/.claude" dst=$1 path name
  if [[ -f $dst/$OVL ]]; then
    echo "  build settings.json"
    # rm first: an old tmp file would keep its mode and ignore the umask.
    [[ -n ${DRY:-} ]] || { rm -f "$dst/settings.json.$$"; (umask 077; jq -s '.[0] * .[1]' "$src/settings.json" "$dst/$OVL" >"$dst/settings.json.$$") &&
      mv "$dst/settings.json.$$" "$dst/settings.json"; } || { rm -f "$dst/settings.json.$$"; return 1; }
  fi
  for path in "$src"/* "$src"/.[!.]*; do
    [[ -e $path || -L $path ]] || continue
    name=${path##*/}
    own "$name" && continue
    [[ -e $dst/$name || -L $dst/$name ]] && continue
    echo "  link $name"
    # Another start may have made the link just now; -n keeps ln from writing into the folder it points to.
    [[ -n ${DRY:-} ]] || ln -sn "$path" "$dst/$name" 2>/dev/null || [[ -L $dst/$name ]] || ln -sn "$path" "$dst/$name" || return 1
  done
}

sync_all() {
  local p
  for p in $(profiles); do
    [[ $p == main ]] && continue
    echo "== $(dir_of "$p")"
    mirror "$(dir_of "$p")"
  done
}

bypass_on() { grep -qx 'bypass=on' "$CONF" 2>/dev/null; }

ttl_conf() { sed -n 's/^ttl=//p' "$CONF" 2>/dev/null | tail -1; }

# Holds are config lines "hold.<name>=<end epoch>"; 0 = until released. Expired lines are ignored.
hold_end() { sed -n "s/^hold\.$1=//p" "$CONF" 2>/dev/null | tail -1; }

held() {
  local e
  e=$(hold_end "$1")
  [[ -n $e ]] && { ((e == 0)) || ((e > $(date +%s))); }
}

# Seconds as "45m", "3h 5m" or "2d 4h".
dur() {
  local s=$1
  if ((s < 3600)); then echo "$((s / 60))m"; elif ((s < 86400)); then echo "$((s / 3600))h $((s / 60 % 60))m"; else echo "$((s / 86400))d $((s / 3600 % 24))h"; fi
}

hold() {
  local p=${1:-} how=${2:-} now end n
  [[ -n $p ]] || die "usage: cl hold <name> [release|reset|week|30m|2h|1d]"
  valid "$p"
  [[ -d $(dir_of "$p") ]] || die "no profile '$p' (see: cl ls)"
  now=$(date +%s)
  case $how in
    '' | release) end=0 ;;
    reset | week)
      mkdir -p "$CACHE" && chmod 700 "$CACHE"
      fetch "$p"
      usage_of "$p"
      n=$fs
      [[ $how == week ]] && n=$ws
      [[ $n != - ]] || die "$p has no $([[ $how == week ]] && echo weekly || echo 5-hour) reset time"
      ((n > 0)) || die "$p's reset time has passed; run cl ls and retry"
      end=$((now + (n > 60 ? n : 60)))
      ;;
    *[0-9][mhd])
      n=${how%?}
      [[ $n =~ ^[0-9]{1,6}$ ]] && n=$((10#$n)) && ((n > 0)) || die "bad time '$how' (use 30m, 2h or 1d)"
      case $how in *m) n=$((n * 60)) ;; *h) n=$((n * 3600)) ;; *d) n=$((n * 86400)) ;; esac
      end=$((now + n))
      ;;
    *) die "usage: cl hold <name> [release|reset|week|30m|2h|1d]" ;;
  esac
  mkdir -p "${CONF%/*}"
  touch "$CONF" && grep -v "^hold\.$p=" "$CONF" >"$CONF.tmp"
  # grep exits 1 when no line is left; only 2+ is an error.
  (($? <= 1)) && echo "hold.$p=$end" >>"$CONF.tmp" && mv "$CONF.tmp" "$CONF" || die "writing $CONF failed"
  if ((end == 0)); then echo "held $p until: cl release $p"; else echo "held $p for $(dur $((end - now)))"; fi
}

release() {
  local p=${1:-}
  [[ -n $p ]] || die "usage: cl release <name>"
  valid "$p"
  held "$p" || { echo "$p is not held"; return; }
  # grep exits 1 when no line is left; only 2+ is an error.
  grep -v "^hold\.$p=" "$CONF" >"$CONF.tmp"
  (($? <= 1)) && mv "$CONF.tmp" "$CONF" || die "writing $CONF failed"
  echo "released $p"
}

# Prints the hold tag for profile $1, or nothing.
hold_tag() {
  local e
  held "$1" || return
  e=$(hold_end "$1")
  if ((e == 0)); then printf '  %s⏸ held%s' "$YEL" "$R"; else printf '  %s⏸ held %s%s' "$YEL" "$(dur $((e - $(date +%s))))" "$R"; fi
}

bypass() {
  case ${1:-} in
    on | off)
      mkdir -p "${CONF%/*}"
      { grep -v '^bypass=' "$CONF" 2>/dev/null; echo "bypass=$1"; } >"$CONF.tmp" && mv "$CONF.tmp" "$CONF" || die "writing $CONF failed"
      ;;
    '') ;;
    *) die "usage: cl bypass [on|off]" ;;
  esac
  if bypass_on; then echo "bypass: on"; else echo "bypass: off"; fi
}

ttl() {
  case ${1:-} in
    5m | 1h | default)
      mkdir -p "${CONF%/*}"
      { grep -v '^ttl=' "$CONF" 2>/dev/null; [[ $1 == default ]] || echo "ttl=$1"; } >"$CONF.tmp" && mv "$CONF.tmp" "$CONF" || die "writing $CONF failed"
      ;;
    '') ;;
    *) die "usage: cl ttl [5m|1h|default]" ;;
  esac
  echo "cache ttl: $(t=$(ttl_conf); echo "${t:-default}")"
}

# A link or a git clone is updated at its source, e.g. with git pull, not by cl update.
cloned() { [[ -L $0 || -e $(dirname "$0")/.git ]]; }

# Downloads the latest cl to $1; fails unless it looks like a whole cl script.
# The last line is the esac that closes the command dispatch; a copy cut at a line break can still pass bash -n.
download() {
  curl -fsSL --max-time 30 "$SRC" -o "$1" && [[ $(head -n1 "$1") == '#!/usr/bin/env bash' ]] &&
    [[ $(tail -n1 "$1") == esac ]] && bash -n "$1"
}

# Refreshes $CACHE/latest, the latest cl, at most once a day; the menu compares it with this file.
check_update() {
  local f="$CACHE/latest" t
  cloned && return
  [[ -f $f ]] && (($(date +%s) - $(mtime "$f") < 86400)) && return
  mkdir -p "$CACHE" && chmod 700 "$CACHE"
  t=$(mktemp "$f.XXXXXX") || return
  if download "$t"; then mv "$t" "$f"; else rm -f "$t"; fi
}

update() {
  local dir t
  cloned && die "$0 is a link or in a git clone; update its source instead, e.g. with git pull"
  dir=$(dirname "$0")
  t=$(mktemp "$dir/.cl-update.XXXXXX") || die "can't write to $dir"
  # Ctrl-C or kill mid-download would leave the temp copy behind; after mv it is gone already.
  trap "rm -f $(printf %q "$t")" EXIT
  trap 'exit 130' INT TERM
  download "$t" || { rm -f "$t"; die "download failed; nothing changed"; }
  cmp -s "$t" "$0" && { rm -f "$t"; echo "cl is up to date"; return; }
  # mv swaps the file in one step, so a cl that is running keeps reading its old copy.
  chmod 755 "$t" && mv "$t" "$0" || { rm -f "$t"; die "replacing $0 failed"; }
  rm -f "$CACHE/latest"
  echo "updated $0"
}

launch() {
  local p=$1 d
  shift
  valid "$p"
  d=$(dir_of "$p")
  [[ -d $d ]] || die "no profile '$p' (see: cl ls)"
  # --ttl beats a CLAUDE_CODE_PROMPT_CACHE_TTL the user exported, which beats cl ttl.
  [[ ${1:-} == --ttl=* ]] && set -- --ttl "${1#--ttl=}" "${@:2}"
  if [[ ${1:-} == --ttl ]]; then
    [[ ${2:-} == 5m || ${2:-} == 1h ]] || die "--ttl takes 5m or 1h"
    export CLAUDE_CODE_PROMPT_CACHE_TTL=$2
    shift 2
  elif [[ -z ${CLAUDE_CODE_PROMPT_CACHE_TTL:-} && -n $(ttl_conf) ]]; then
    export CLAUDE_CODE_PROMPT_CACHE_TTL=$(ttl_conf)
  fi
  # A failed save must not stop the launch.
  remember "$p" 2>/dev/null
  if bypass_on; then
    local a flag=--dangerously-skip-permissions
    for a in "$@"; do [[ $a == "$flag" ]] && flag=; done
    [[ -n $flag ]] && set -- "$flag" "$@"
  fi
  if [[ $p == main ]]; then
    unset CLAUDE_CONFIG_DIR
    [[ -t 1 ]] && printf '\e[?25h'
    exec claude "$@"
  fi
  mirror "$d" >/dev/null || die "linking shared files into $d failed"
  [[ -t 1 ]] && printf '\e[?25h'
  CLAUDE_CONFIG_DIR=$d exec claude "$@"
}

new() {
  local p=${1:-} d
  [[ $p =~ ^[a-z0-9_-]+$ ]] || die "name: lowercase letters, digits, - or _"
  [[ $RESERVED == *" $p "* ]] && die "'$p' is reserved"
  d=$(dir_of "$p")
  [[ -e $d ]] && die "$d exists"
  mkdir -p "$d" && touch "$d/.cl-profile"
  echo "created $d; log in with /login"
  shift
  launch "$p" "$@"
}

remove() {
  local p=${1:-} d ans trash dest
  [[ -n $p && $p != main ]] || die "usage: cl rm <name> (main can't be removed)"
  valid "$p"
  d=$(dir_of "$p")
  [[ -d $d ]] || die "no profile '$p'"
  # An open session writes its files again after the move, which brings back a half-empty profile.
  list_open "$p" && die "close them first, then run: cl rm $p"
  read -rp "Type '$p' to move $d to the trash: " ans
  [[ $ans == "$p" ]] || die "cancelled"
  if [[ $OS == Darwin ]]; then
    trash="$HOME/.Trash"
  else
    trash="$HOME/.local/share/Trash/files"
    mkdir -p "$HOME/.local/share/Trash/info"
  fi
  mkdir -p "$trash"
  dest=".claude-$p.$(date +%s)"
  mv "$d" "$trash/$dest" || die "move failed"
  [[ $OS == Darwin ]] || printf '[Trash Info]\nPath=%s\nDeletionDate=%s\n' "$d" "$(date +%Y-%m-%dT%H:%M:%S)" \
    >"$HOME/.local/share/Trash/info/$dest.trashinfo"
  rm -f "$CACHE/$p.json"
  held "$p" && release "$p" >/dev/null
  echo "moved to $trash/$dest"
}

k() { printf '%s%s%s %s%s%s  ' "$B" "$1" "$R" "$D" "$2" "$R"; }
g() { printf '   %s%s%s  ' "$CYN" "$1" "$R"; }

pause() { read -rsn1 -p " press a key"; }

# swap needs a claude.ai login on both sides.
can_swap() { [[ -n $1 && -f $(dir_of "$1")/.credentials.json ]]; }

# Prints the next row index from sel in direction $1 (1 or -1), wrapping around, that can be a swap target, or fails.
swap_next() {
  local n=${#ps[@]} i=$sel step
  for ((step = 1; step < n; step++)); do
    i=$(((i + $1 + n) % n))
    [[ ${ps[i]} != "$from" ]] && can_swap "${ps[i]}" && { echo "$i"; return; }
  done
  return 1
}

menu() {
  # from: swap source while picking its target with the arrow keys.
  local key rest n p ps l i sel=0 redo=1 lines=() from= ESC_T=1 loaded
  # bash 3.2 read -t takes whole seconds only, so a lone ESC waits 1 s there.
  ((BASH_VERSINFO[0] >= 4)) && ESC_T=0.05
  # Hidden cursor while browsing; shown again on exit, launch and text prompts.
  printf '\e[?25l'
  trap 'printf "\e[?25h"' EXIT
  trap 'exit 130' INT TERM
  # Opening and the timed reload fetch fresh numbers; redraws after menu actions reuse the cache.
  FORCE=1
  while :; do
    if ((redo)); then
      # Outer ( ) keeps it out of this shell's jobs; table's wait would spin on it in bash 5.3.
      (check_update >/dev/null 2>&1 &)
      lines=()
      while IFS= read -r l; do lines+=("$l"); done < <(table)
      FORCE= redo=0 loaded=$SECONDS
      ps=($(profiles))
      ((sel >= ${#ps[@]})) && sel=$((${#ps[@]} - 1))
    fi
    clear
    printf '\n %s◆ Claude profiles%s  %s%d profiles · %s%s' "$B$CYN" "$R" "$D" "${#ps[@]}" "$(date +%H:%M)" "$R"
    # An exported CLAUDE_CODE_PROMPT_CACHE_TTL wins at launch, so show it instead of the saved one.
    if [[ -n ${CLAUDE_CODE_PROMPT_CACHE_TTL:-} ]]; then printf '   %scache %s (env)%s' "$B$CYN" "$CLAUDE_CODE_PROMPT_CACHE_TTL" "$R"
    else n=$(ttl_conf) && [[ -n $n ]] && printf '   %scache %s%s' "$B$CYN" "$n" "$R"; fi
    bypass_on && printf '   %s%sbypass on%s' "$B" "$RED" "$R"
    ! cloned && [[ -f $CACHE/latest ]] && ! cmp -s "$CACHE/latest" "$0" && printf '   %s%supdate available: cl update%s' "$B" "$YEL" "$R"
    [[ -n $from ]] && printf '   %s%sswap %s with:%s' "$B" "$YEL" "$from" "$R"
    printf '\n\n'
    echo " ${lines[0]}"
    for ((i = 1; i < ${#lines[@]}; i++)); do
      l=${lines[i]}
      p=${ps[i - 1]:-}
      if [[ -n $from && $p == "$from" ]]; then
        printf '%s▶%s  ⇄ from%s\n' "$B$YEL" "$(sed $'s/\e\\[[0-9;]*m//g' <<<"$l")" "$R"
        continue
      elif [[ -n $from ]] && ! can_swap "$p"; then
        printf ' %s%s  ✕ no login%s\n' "$D" "$(sed $'s/\e\\[[0-9;]*m//g' <<<"$l")" "$R"
        continue
      fi
      if ((i - 1 == sel)); then
        # Re-apply the background after each reset; \e[K fills it to the line end.
        printf '%s%s▌%s%s\e[K%s\n' "$SEL" "$CYN" "$R$SEL" "${l//$R/$R$SEL}" "$R"
      else
        echo " $l"
      fi
    done
    echo
    if [[ -n $from ]]; then
      printf ' '; g swap; k '↑↓' pick; k '⏎' swap; k esc cancel
    else
      printf ' '; g open; k '↑↓ ⏎' select; k 1-9 number; k c resume; k a auto
      g manage; k h hold; k n new; k x remove; k w swap; k s sync
      g more; k b bypass; k t ttl; k r refresh; k q quit
    fi
    # Reload 5 min after the last load, keys or not; read status > 128 is the timeout.
    n=$((loaded + 300 - SECONDS))
    ((n > 0)) || { FORCE=1 redo=1; continue; }
    read -rsn1 -t "$n" key || { (($? > 128)) && FORCE=1 redo=1 && continue; }
    # Arrow keys arrive as ESC [ A. ESC alone or ESC ESC is a plain ESC; ESC plus another key (Alt+key) is ignored.
    [[ $key == $'\e' ]] && { read -rsn2 -t "$ESC_T" rest; [[ -z $rest || ${rest:0:1} == $'\e' ]] || key+=$rest; }
    echo
    if [[ -n $from ]]; then
      case $key in
        $'\e[A' | $'\eOA' | k) n=$(swap_next -1) && sel=$n ;;
        $'\e[B' | $'\eOB' | j) n=$(swap_next 1) && sel=$n ;;
        '')
          if [[ ${ps[sel]:-} != "$from" ]]; then
            printf '\e[?25h'
            (swap "$from" "${ps[sel]}")
            printf '\e[?25l'
            pause
            from= redo=1
          fi
          ;;
        q | $'\e') from= ;;
      esac
      continue
    fi
    case $key in
      $'\e[A' | $'\eOA' | k) ((${#ps[@]})) && sel=$(((sel - 1 + ${#ps[@]}) % ${#ps[@]})) ;;
      $'\e[B' | $'\eOB' | j) ((${#ps[@]})) && sel=$(((sel + 1) % ${#ps[@]})) ;;
      '') [[ -n ${ps[sel]:-} ]] && launch "${ps[sel]}" ;;
      c) [[ -n ${ps[sel]:-} ]] && launch "${ps[sel]}" --resume ;;
      [1-9])
        p=${ps[key - 1]:-}
        [[ -n $p ]] && launch "$p"
        ;;
      a) p=$(best) && launch "$p" || pause ;;
      b) if bypass_on; then bypass off; else bypass on; fi >/dev/null ;;
      t) case $(ttl_conf) in '') ttl 5m ;; 5m) ttl 1h ;; *) ttl default ;; esac >/dev/null ;;
      h)
        p=${ps[sel]:-}
        if [[ -z $p ]]; then :
        elif held "$p"; then (release "$p") >/dev/null || pause
        else
          printf '\e[?25h'
          read -rp " hold $p until (release, reset, week, 2h; Enter = cancel): " n
          [[ -n $n ]] && { (hold "$p" "$n") >/dev/null || pause; }
          printf '\e[?25l'
        fi
        redo=1
        ;;
      n)
        printf '\e[?25h'
        read -rp " name: " n && (new "$n") || pause
        printf '\e[?25l'
        redo=1
        ;;
      s) sync_all; pause ;;
      w)
        p=${ps[sel]:-}
        if [[ -z $p ]]; then :
        elif ! can_swap "$p"; then echo " '$p' has no login"; pause
        else
          from=$p
          # Start on the next swappable row below, wrapping to the top.
          if n=$(swap_next 1); then sel=$n; else from=; echo " nothing to swap with"; pause; fi
        fi
        ;;
      r) FORCE=1 redo=1 ;;
      x)
        printf '\e[?25h'
        (remove "${ps[sel]:-}")
        printf '\e[?25l'
        pause
        redo=1
        ;;
      q | $'\e') exit 0 ;;
    esac
  done
}

# cl's own options come before the subcommand or profile name.
while [[ ${1:-} == --* ]]; do
  case $1 in
    --ttl=*) set -- --ttl "${1#--ttl=}" "${@:2}" ;;
    --ttl)
      [[ ${2:-} == 5m || ${2:-} == 1h ]] || die "--ttl takes 5m or 1h"
      # Exported like a user's own value, so a --ttl after the name still wins in launch().
      export CLAUDE_CODE_PROMPT_CACHE_TTL=$2
      shift 2
      ;;
    --help) break ;;
    *) die "unknown option '$1' (see: cl help)" ;;
  esac
done

case ${1:-} in
  '') menu ;;
  ls)
    FORCE=1
    table
    ;;
  auto)
    shift
    p=$(best) || exit 1
    launch "$p" "$@"
    ;;
  new) shift; new "$@" ;;
  sync)
    [[ ${2:-} == -n ]] && DRY=1
    sync_all
    ;;
  rm) remove "${2:-}" ;;
  swap) swap "${2:-}" "${3:-}" ;;
  bypass) bypass "${2:-}" ;;
  ttl) ttl "${2:-}" ;;
  hold) hold "${2:-}" "${3:-}" ;;
  release) release "${2:-}" ;;
  update) update ;;
  # For the zsh completion in _cl.
  __names) profiles ;;
  -h | --help | help) usage ;;
  *) launch "$@" ;;
esac
