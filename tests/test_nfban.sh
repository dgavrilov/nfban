#!/usr/bin/env bash

set -euo pipefail

repo_root=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
tmpdir=$(mktemp -d)
trap 'rm -rf -- "$tmpdir"' EXIT

config_dir=$tmpdir/etc/nfban
unit_file=$tmpdir/etc/systemd/system/nfban.service
mock_bin=$tmpdir/bin
nft_state=$tmpdir/nft_state
nft_log=$tmpdir/nft.log
test_nfban=$tmpdir/nfban

mkdir -p -- "$config_dir/hosts" "${unit_file%/*}" "$mock_bin" "$nft_state"
: >"$config_dir/cidrs.txt"
: >"$config_dir/nfban.lock"
: >"$unit_file"

# Build a sandboxed copy of nfban pointing at temporary paths and bypassing root check.
sed \
  -e "s|^readonly config=/etc/nfban$|readonly config=$config_dir|" \
  -e "s|^readonly unit=/etc/systemd/system/nfban.service$|readonly unit=$unit_file|" \
  -e 's|((EUID != 0))|((0))|g' \
  -e 's|^check_script_owner() {|check_script_owner() { return 0;|' \
  "$repo_root/nfban" >"$test_nfban"
chmod +x -- "$test_nfban"

# Stateful mock nft implementing the subset of commands used by nfban.
cat >"$mock_bin/nft" <<'MOCK_NFT'
#!/usr/bin/env bash
set -euo pipefail

state=${MOCK_NFT_STATE:?}
log=${MOCK_NFT_LOG:?}

printf '%s\n' "$*" >>"$log"

if [[ ${MOCK_NFT_FAIL:-} == 1 ]]; then
  printf 'Error: simulated nft failure\n' >&2
  exit 1
fi

apply_line() {
  local line=$1
  [[ -n $line ]] || return 0
  printf '  %s\n' "$line" >>"$log"
  case $line in
    'add table inet nfban')
      mkdir -p -- "$state/sets" "$state/chains"
      ;;
    'destroy set inet nfban '*)
      local set_name=${line#'destroy set inet nfban '}
      rm -f -- "$state/sets/$set_name"
      ;;
    'add set inet nfban '*)
      local rest=${line#'add set inet nfban '}
      local set_name=${rest%% *}
      mkdir -p -- "$state/sets"
      : >"$state/sets/$set_name"
      ;;
    'add chain inet nfban '*)
      local rest=${line#'add chain inet nfban '}
      local chain=${rest%% *}
      mkdir -p -- "$state/chains"
      touch -- "$state/chains/$chain"
      ;;
    'flush chain inet nfban '*)
      local chain=${line#'flush chain inet nfban '}
      : >"$state/chains/$chain"
      ;;
    'delete chain inet nfban '*)
      local chain=${line#'delete chain inet nfban '}
      rm -f -- "$state/chains/$chain"
      ;;
    'add rule inet nfban '*)
      local rest=${line#'add rule inet nfban '}
      local chain=${rest%% *}
      local rule=${rest#"$chain "}
      printf '%s\n' "$rule" >>"$state/chains/$chain"
      ;;
    'add element inet nfban '*)
      local rest=${line#'add element inet nfban '}
      local set_name=${rest%% *}
      local body=${rest#*"{ "}
      body=${body%" }"}
      [[ -f $state/sets/$set_name ]] || { printf 'Error: No such file or directory\n' >&2; exit 1; }
      local item
      IFS=',' read -r -a items <<<"$body"
      for item in "${items[@]}"; do
        item=${item# }
        item=${item% }
        [[ -n $item ]] || continue
        grep -Fxq -- "$item" "$state/sets/$set_name" || printf '%s\n' "$item" >>"$state/sets/$set_name"
      done
      ;;
    'destroy element inet nfban '*)
      local rest=${line#'destroy element inet nfban '}
      local set_name=${rest%% *}
      local body=${rest#*"{ "}
      body=${body%" }"}
      [[ -f $state/sets/$set_name ]] || { printf 'Error: No such file or directory\n' >&2; exit 1; }
      local item
      IFS=',' read -r -a items <<<"$body"
      if [[ $set_name == blocked_cidrs* || $set_name == allowed* ]]; then
        for item in "${items[@]}"; do
          item=${item# }
          item=${item% }
          [[ -n $item ]] || continue
          if ! grep -Fxq -- "$item" "$state/sets/$set_name"; then
            printf 'Error: element does not exist\ndestroy element inet nfban %s { %s }\n' "$set_name" "$item" >&2
            exit 1
          fi
        done
      fi
      for item in "${items[@]}"; do
        item=${item# }
        item=${item% }
        [[ -n $item ]] || continue
        grep -Fxv -- "$item" "$state/sets/$set_name" >"$state/sets/$set_name.tmp" || :
        mv -f -- "$state/sets/$set_name.tmp" "$state/sets/$set_name"
      done
      ;;
  esac
}

case ${1-} in
  -f)
    while IFS= read -r line || [[ -n $line ]]; do
      apply_line "$line"
    done
    ;;
  -n)
    if [[ ${2-} == list && ${3-} == chain && ${4-} == inet && ${5-} == nfban ]]; then
      chain=${6-}
      if [[ -f $state/chains/$chain ]]; then
        cat -- "$state/chains/$chain"
        exit 0
      fi
      printf 'Error: No such file or directory\n' >&2
      exit 1
    fi
    ;;
  -t)
    if [[ ${2-} == list && ${3-} == set && ${4-} == inet && ${5-} == nfban ]]; then
      set_name=${6-}
      if [[ -f $state/sets/$set_name ]]; then
        printf 'set %s {}\n' "$set_name"
        exit 0
      fi
      printf 'Error: No such file or directory\n' >&2
      exit 1
    fi
    ;;
  list)
    if [[ ${2-} == chain && ${3-} == inet && ${4-} == nfban ]]; then
      chain=${5-}
      [[ -f $state/chains/$chain ]] && exit 0
      exit 1
    fi
    ;;
  add | destroy)
    apply_line "$*"
    ;;
  *)
    printf 'Error: unsupported mock nft call: %s\n' "$*" >&2
    exit 1
    ;;
esac
MOCK_NFT
chmod +x -- "$mock_bin/nft"

cat >"$mock_bin/ip" <<'MOCK_IP'
#!/usr/bin/env bash
printf '%s\n' \
  '1: lo    inet 127.0.0.1/8 scope host lo\       valid_lft forever preferred_lft forever' \
  '2: ens3    inet 100.64.0.10/24 brd 100.64.0.255 scope global ens3\       valid_lft forever preferred_lft forever'
MOCK_IP
chmod +x -- "$mock_bin/ip"

export PATH="$mock_bin:$PATH"
export MOCK_NFT_STATE=$nft_state
export MOCK_NFT_LOG=$nft_log
export NO_COLOR=1
export LC_ALL=C

pass=0
fail=0

assert_eq() {
  local expected=$1 actual=$2 msg=$3
  if [[ $expected == "$actual" ]]; then
    pass=$((pass + 1))
  else
    printf 'FAIL: %s\n  expected: %q\n  actual:   %q\n' "$msg" "$expected" "$actual" >&2
    fail=$((fail + 1))
  fi
}

assert_ok() {
  local msg=$1
  shift
  if "$@"; then
    pass=$((pass + 1))
  else
    printf 'FAIL: %s (expected exit 0)\n' "$msg" >&2
    fail=$((fail + 1))
  fi
}

assert_fail() {
  local msg=$1
  shift
  if "$@"; then
    printf 'FAIL: %s (expected non-zero exit)\n' "$msg" >&2
    fail=$((fail + 1))
  else
    pass=$((pass + 1))
  fi
}

reset_state() {
  rm -rf -- "${config_dir:?}/hosts"/* "${nft_state:?}"/*
  : >"$config_dir/cidrs.txt"
  rm -f -- "$config_dir/allow.txt"
  : >"$nft_log"
}

# 1. Initial reload and status
reset_state
assert_fail 'status unavailable before reload' "$test_nfban" status >/dev/null
assert_ok 'initial reload' "$test_nfban" reload >/dev/null
out=$("$test_nfban" status)
assert_eq $'banned_hosts=0\nbanned_subnets=0\nallowlisted=0\nactive=available' "$out" 'status key=value output'

# 2. Single add, normalization, /0 rejection, covering subnet, overlap rejection
assert_ok 'add host with /32 and leading zeros' "$test_nfban" block add 010.0.0.5/32 >/dev/null
assert_ok 'add unaligned CIDR' "$test_nfban" block add 192.0.2.77/24 >/dev/null
assert_fail 'reject /0 CIDR' "$test_nfban" block add 0.0.0.0/0 2>/dev/null
assert_fail 'reject /0 non-zero CIDR' "$test_nfban" block add 192.0.2.1/0 2>/dev/null
assert_fail 'reject invalid octet' "$test_nfban" block add 256.0.0.1 2>/dev/null
assert_fail 'reject overlapping CIDR' "$test_nfban" block add 192.0.2.128/25 2>/dev/null
out=$("$test_nfban" block add 192.0.2.99)
assert_eq '+ Already banned by subnet 192.0.2.0/24' "$out" 'host covered by subnet not saved'
out=$("$test_nfban" block 192.0.2.99)
assert_eq '+ Already banned by subnet 192.0.2.0/24' "$out" 'block without add is add'
assert_eq $'10.0.0.5\n192.0.2.0/24' "$("$test_nfban" block list)" 'list after adds'
assert_fail 'old top-level add is gone' "$test_nfban" add 10.0.0.6 2>/dev/null
assert_fail 'unknown subcommand rejected' "$test_nfban" block drop 10.0.0.6 2>/dev/null

# 3. check command
out=$("$test_nfban" check 10.0.0.5)
assert_eq $'blocked=yes\nbanned=yes\nban_match=exact\nban_entry=10.0.0.5\nallowed=no' "$out" 'check exact host'
out=$("$test_nfban" check 192.0.2.42)
assert_eq $'blocked=yes\nbanned=yes\nban_match=subnet\nban_entry=192.0.2.0/24\nallowed=no' "$out" 'check host covered by subnet'
out=$("$test_nfban" check 192.0.2.0/24)
assert_eq $'blocked=yes\nbanned=yes\nban_match=exact\nban_entry=192.0.2.0/24\nallowed=no' "$out" 'check exact CIDR'
out=$("$test_nfban" check 192.0.2.128/25)
assert_eq $'blocked=yes\nbanned=yes\nban_match=subnet\nban_entry=192.0.2.0/24\nallowed=no' "$out" 'check subnet covered by broader CIDR'
rc=0
out=$("$test_nfban" check 198.51.100.1) || rc=$?
assert_eq '1' "$rc" 'check unbanned exit code'
assert_eq $'blocked=no\nbanned=no\nallowed=no' "$out" 'check unbanned output'

# 4. Single remove deletes empty /16 file
assert_ok 'remove last host in /16' "$test_nfban" block rm 10.0.0.5 >/dev/null
assert_fail 'empty /16 file removed' test -e "$config_dir/hosts/010.000.txt"

# 4a. block add refuses addresses of this host
err=$("$test_nfban" block add 127.0.0.1 2>&1 >/dev/null || :)
assert_ok 'refuse loopback host' grep -Fq "127.0.0.1 overlaps this host's address 127.0.0.0/8" <<<"$err"
assert_fail 'refuse own address' "$test_nfban" block add 100.64.0.10 2>/dev/null
assert_fail 'refuse subnet covering own address' "$test_nfban" block add 100.64.0.0/16 2>/dev/null
assert_fail 'refuse subnet covering loopback' "$test_nfban" block add 64.0.0.0/2 2>/dev/null
assert_ok 'neighbour of own address is allowed' "$test_nfban" block add 100.64.0.11 >/dev/null
assert_eq $'100.64.0.11\n192.0.2.0/24' "$("$test_nfban" block list)" 'only the neighbour is saved'
assert_fail 'refused address is not live' grep -rFxq 127.0.0.1 "$nft_state/sets"
"$test_nfban" block rm 100.64.0.11 >/dev/null

# 5. add --batch: comments, CRLF, duplicates, covered hosts, normalization
printf '# comment\r\n\n  198.51.100.10  # inline\r\n198.51.100.10\n198.51.100.2/32\n203.0.113.55/24\n203.0.113.99\n192.0.2.5\n' \
  | "$test_nfban" block add --batch >/dev/null
assert_eq $'192.0.2.0/24\n198.51.100.2\n198.51.100.10\n203.0.113.0/24' "$("$test_nfban" block list)" 'list after add --batch'
out=$(printf '198.51.100.30\n' | "$test_nfban" block --batch)
assert_ok 'block --batch without add is add --batch' grep -q 'New hosts[[:space:]]*1' <<<"$out"
assert_ok 'block --batch without add saves host' grep -Fxq 198.51.100.30 <<<"$("$test_nfban" block list)"
"$test_nfban" block rm 198.51.100.30 >/dev/null

# 5a. add --batch skips lines that overlap this host and applies the rest
err=$(printf '198.51.100.40\n127.0.0.1\n100.64.0.0/16\n198.51.100.41\n' \
  | "$test_nfban" block add --batch 2>&1 >/dev/null)
assert_ok 'batch warns about loopback line' grep -Fq "line 2: 127.0.0.1 overlaps this host's address 127.0.0.0/8; skipped" <<<"$err"
assert_ok 'batch warns about subnet line' grep -Fq "line 3: 100.64.0.0/16 overlaps this host's address 100.64.0.10; skipped" <<<"$err"
assert_eq $'192.0.2.0/24\n198.51.100.2\n198.51.100.10\n198.51.100.40\n198.51.100.41\n203.0.113.0/24' \
  "$("$test_nfban" block list)" 'batch saves only foreign addresses'
assert_fail 'batch keeps loopback out of live sets' grep -rFxq 127.0.0.1 "$nft_state/sets"
assert_fail 'batch of only own addresses fails' "$test_nfban" block add --batch <<<'127.0.0.1' 2>/dev/null
printf '198.51.100.40\n198.51.100.41\n' | "$test_nfban" block rm --batch >/dev/null

# 6. add --batch: rejects invalid line and /0 atomically
err=$(printf '198.51.100.20\n0.0.0.0/0\nnot-an-ip\n' | "$test_nfban" block add --batch 2>&1 >/dev/null || :)
assert_ok 'reports line 2 for /0' grep -q 'line 2:' <<<"$err"
assert_ok 'reports line 3 for invalid' grep -q 'line 3:' <<<"$err"
assert_fail 'atomic rollback on invalid batch' "$test_nfban" check 198.51.100.20 >/dev/null

# 7. add --batch: duplicate CIDR overlap reports minimum line number (2, not 10)
err=$(
  printf '10.1.0.1\n192.0.2.128/25\n10.1.0.2\n10.1.0.3\n10.1.0.4\n10.1.0.5\n10.1.0.6\n10.1.0.7\n10.1.0.8\n192.0.2.128/25\n' \
    | "$test_nfban" block add --batch 2>&1 >/dev/null || :
)
assert_ok 'overlap reports earliest line 2' grep -q '192.0.2.128/25 (line 2) overlaps 192.0.2.0/24 (saved)' <<<"$err"

# 8. remove --batch: exact removal, empty /16 cleanup, missing live CIDR fallback
# Remove a CIDR from mock nft live state to force per-CIDR fallback path.
grep -Fxv '203.0.113.0/24' "$nft_state/sets/blocked_cidrs_next" >"$nft_state/sets/blocked_cidrs_next.tmp" || :
mv -f -- "$nft_state/sets/blocked_cidrs_next.tmp" "$nft_state/sets/blocked_cidrs_next"

out=$(printf '# remove batch\n198.51.100.2\n198.51.100.10\n198.51.100.99\n203.0.113.0/24\n192.0.2.0/24\n' | "$test_nfban" block rm --batch)
assert_ok 'batch remove summary hosts' grep -q 'Removed hosts[[:space:]]*2' <<<"$out"
assert_ok 'batch remove summary subnets' grep -q 'Removed subnets[[:space:]]*2' <<<"$out"
assert_ok 'batch remove summary not saved' grep -q 'Not saved[[:space:]]*1' <<<"$out"
assert_eq '' "$("$test_nfban" block list)" 'list empty after batch remove'
assert_fail 'empty /16 file deleted after batch remove' test -e "$config_dir/hosts/198.051.txt"

# 8a. block prune drops hosts covered by subnets, live and on disk
printf '198.51.100.7\n198.51.100.200\n203.0.113.5\n203.0.113.9\n' | "$test_nfban" block add --batch >/dev/null
"$test_nfban" block add 198.51.100.0/25 >/dev/null
"$test_nfban" block add 203.0.113.0/24 >/dev/null
# Drop a covering subnet from the live set: prune must restore it before
# removing its hosts.
for set_file in "$nft_state"/sets/blocked_cidrs*; do
  grep -Fxv '203.0.113.0/24' "$set_file" >"$set_file.tmp" || :
  mv -f -- "$set_file.tmp" "$set_file"
done
out=$("$test_nfban" block prune)
assert_eq $'+ Removed 3 ban(s)\n  Hosts in subnets     3\n  Allowlisted hosts    0\n  Allowlisted subnets  0' "$out" 'prune summary'
assert_ok 'prune restores missing live subnet' grep -rFxq 203.0.113.0/24 "$nft_state/sets"
assert_eq $'198.51.100.0/25\n198.51.100.200\n203.0.113.0/24' "$("$test_nfban" block list)" 'list after prune'
assert_fail 'prune deletes emptied /16 file' test -e "$config_dir/hosts/203.000.txt"
assert_fail 'prune removes covered host from live set' grep -rFxq 203.0.113.5 "$nft_state/sets"
assert_ok 'prune keeps uncovered host in live set' grep -rFxq 198.51.100.200 "$nft_state/sets"
out=$("$test_nfban" block prune)
assert_eq '+ No bans covered by subnets or the allowlist' "$out" 'prune is a no-op when nothing is covered'
printf '198.51.100.0/25\n198.51.100.200\n203.0.113.0/24\n' | "$test_nfban" block rm --batch >/dev/null

# 8b. block prune drops hosts and subnets covered by the allowlist
printf '192.0.2.10\n192.0.2.20\n198.51.100.7\n203.0.113.5\n203.0.113.200\n10.9.0.5\n' \
  | "$test_nfban" block add --batch >/dev/null
printf '203.0.113.0/25\n10.9.0.0/24\n10.8.0.0/24\n10.7.0.0/23\n' | "$test_nfban" block add --batch >/dev/null
printf '192.0.2.10\n198.51.100.0/24\n203.0.113.0/24\n10.8.0.0/16\n10.7.0.0/24\n10.7.1.0/24\n' \
  | "$test_nfban" allow add --batch >/dev/null
# Drop allowlist entries from the live set: prune must restore them before
# removing the bans they cover.
for set_file in "$nft_state"/sets/allowed*; do
  grep -Fxv -e '198.51.100.0/24' -e '203.0.113.0/24' "$set_file" >"$set_file.tmp" || :
  mv -f -- "$set_file.tmp" "$set_file"
done
list_before=$("$test_nfban" block list)
: >"$nft_log"
out=$("$test_nfban" block prune --dry-run)
expected=$(
  printf '+ Would remove 7 ban(s)\n'
  printf '  %-20s %s\n' 'Hosts in subnets' 1 'Allowlisted hosts' 4 'Allowlisted subnets' 2
  printf '\n'
  printf '  %-20s %s\n' 10.8.0.0/24 'allowlist 10.8.0.0/16' 10.9.0.5 'subnet 10.9.0.0/24' \
    192.0.2.10 'allowlist 192.0.2.10' 198.51.100.7 'allowlist 198.51.100.0/24' \
    203.0.113.0/25 'allowlist 203.0.113.0/24' 203.0.113.5 'allowlist 203.0.113.0/24' \
    203.0.113.200 'allowlist 203.0.113.0/24'
)
assert_eq "$expected" "$out" 'prune --dry-run report'
assert_eq "$list_before" "$("$test_nfban" block list)" 'prune --dry-run keeps saved bans'
assert_eq '' "$(cat -- "$nft_log")" 'prune --dry-run makes no nft calls'
assert_fail 'prune rejects unknown flag' "$test_nfban" block prune --force 2>/dev/null
assert_fail 'old rm --dedupe is gone' "$test_nfban" block rm --dedupe 2>/dev/null
assert_fail 'allow prune is rejected' "$test_nfban" allow prune 2>/dev/null
out=$("$test_nfban" block prune)
assert_eq $'+ Removed 7 ban(s)\n  Hosts in subnets     1\n  Allowlisted hosts    4\n  Allowlisted subnets  2' "$out" 'prune allowlist summary'
assert_eq $'10.7.0.0/23\n10.9.0.0/24\n192.0.2.20' "$("$test_nfban" block list)" 'list after allowlist prune'
assert_ok 'prune restores missing live allowlist host entry' grep -rFxq 198.51.100.0/24 "$nft_state/sets"
assert_ok 'prune restores missing live allowlist subnet entry' grep -rFxq 203.0.113.0/24 "$nft_state/sets"
assert_fail 'prune removes allowlisted host from live set' grep -rFxq 203.0.113.200 "$nft_state/sets"
assert_fail 'prune removes allowlisted subnet from live set' grep -rFxq 203.0.113.0/25 "$nft_state/sets"
assert_fail 'prune removes subnet inside broader allowlist entry' grep -rFxq 10.8.0.0/24 "$nft_state/sets"
assert_ok 'prune keeps subnet split across allowlist entries' grep -rFxq 10.7.0.0/23 "$nft_state/sets"
assert_fail 'prune deletes emptied /16 file for allowlisted host' test -e "$config_dir/hosts/198.051.txt"
printf '10.7.0.0/23\n10.9.0.0/24\n192.0.2.20\n' | "$test_nfban" block rm --batch >/dev/null
printf '192.0.2.10\n198.51.100.0/24\n203.0.113.0/24\n10.8.0.0/16\n10.7.0.0/24\n10.7.1.0/24\n' \
  | "$test_nfban" allow rm --batch >/dev/null

# 9. list | head produces no SIGPIPE stderr noise
for i in $(seq 1 50); do
  printf '10.%d.0.1\n' "$i"
done | "$test_nfban" block add --batch >/dev/null
sigpipe_err=$({ "$test_nfban" block list 2>&3 | head -n 1 >/dev/null || :; } 3>&1)
assert_eq '' "$sigpipe_err" 'list | head has no stderr noise'

# 10. status suppresses nft stderr when set is missing
rm -f -- "$nft_state/sets/blocked_next"
status_err=$("$test_nfban" status >/dev/null 2>&1 || :)
assert_eq '' "$status_err" 'status produces no nft stderr when set missing'

# 11. reload switches active suffix atomically and rejects invalid/out-of-order files
assert_ok 'reload restores active sets' "$test_nfban" reload >/dev/null
assert_ok 'status available after reload' "$test_nfban" status >/dev/null
printf '0.0.0.0/0\n' >"$config_dir/cidrs.txt"
assert_fail 'reload rejects /0 in cidrs.txt' "$test_nfban" reload >/dev/null 2>&1
: >"$config_dir/cidrs.txt"
assert_ok 'previous rules stay active after failed reload' "$test_nfban" status >/dev/null

# 12. add --batch rejects non-regular file in hosts/
ln -s /dev/null "$config_dir/hosts/198.051.txt"
assert_fail 'add --batch rejects symlink in hosts/' "$test_nfban" block add --batch <<<'198.51.100.1' >/dev/null 2>&1
rm -f -- "$config_dir/hosts/198.051.txt"

# 12a. allowlist: precedes bans in the chain, overrides them without changing
# them, rejects overlaps and survives reload.
assert_ok 'reload before allowlist tests' "$test_nfban" reload >/dev/null
assert_eq 'iifname "lo" accept' "$(head -n 1 "$nft_state/chains/prerouting")" 'loopback rule comes first'
assert_ok 'allow rule comes before bans' grep -Eq '^ip saddr @allowed(_next)? accept$' <<<"$(sed -n 2p "$nft_state/chains/prerouting")"
"$test_nfban" block add 192.0.2.0/24 >/dev/null
assert_ok 'allow host inside banned subnet' "$test_nfban" allow add 192.0.2.5 >/dev/null
assert_ok 'allowed host is live' grep -Fxq 192.0.2.5 "$nft_state"/sets/allowed*
assert_fail 'reject allow subnet overlapping saved host' "$test_nfban" allow add 192.0.2.0/29 2>/dev/null
out=$("$test_nfban" allow add 192.0.2.5)
assert_eq '+ Already allowlisted: 192.0.2.5' "$out" 'repeated allow add'
out=$("$test_nfban" allow 192.0.2.5)
assert_eq '+ Already allowlisted: 192.0.2.5' "$out" 'allow without add is add'
rc=0
out=$("$test_nfban" check 192.0.2.5) || rc=$?
assert_eq '1' "$rc" 'allowlisted ban is not blocked'
assert_eq $'blocked=no\nbanned=yes\nban_match=subnet\nban_entry=192.0.2.0/24\nallowed=yes\nallow_match=exact\nallow_entry=192.0.2.5' \
  "$out" 'check allowlisted host inside banned subnet'
assert_ok 'subnet ban still blocks other hosts' "$test_nfban" check 192.0.2.6 >/dev/null
err=$("$test_nfban" block add 192.0.2.5 2>&1 >/dev/null)
assert_ok 'block add warns about allowlist' grep -Fq 'allowlisted by 192.0.2.5' <<<"$err"
err=$("$test_nfban" block add 10.9.9.9 2>&1 >/dev/null)
assert_eq '' "$err" 'no warning for ban outside allowlist'

out=$(printf '10.9.0.0/16\n198.51.100.7\n# comment\n10.9.0.0/16\n' | "$test_nfban" allow add --batch)
assert_ok 'allow batch summary new' grep -q 'New entries[[:space:]]*2' <<<"$out"
assert_eq $'10.9.0.0/16\n192.0.2.5\n198.51.100.7' "$("$test_nfban" allow list)" 'allow list after batch'
out=$(printf '203.0.113.7\n' | "$test_nfban" allow --batch)
assert_ok 'allow --batch without add is add --batch' grep -q 'New entries[[:space:]]*1' <<<"$out"
assert_ok 'allow --batch without add saves entry' grep -Fxq 203.0.113.7 "$config_dir/allow.txt"
"$test_nfban" allow rm 203.0.113.7 >/dev/null
err=$(printf '203.0.113.1\n10.9.8.0/24\n' | "$test_nfban" allow add --batch 2>&1 >/dev/null || :)
assert_ok 'allow batch reports overlap with line' grep -Fq '10.9.8.0/24 (line 2) overlaps 10.9.0.0/16 (saved)' <<<"$err"
assert_fail 'allow batch is atomic on overlap' grep -Fxq 203.0.113.1 "$config_dir/allow.txt"
err=$(printf '10.9.1.1\n10.8.1.1\n198.51.100.8\n' | "$test_nfban" block add --batch 2>&1 >/dev/null)
assert_ok 'block batch counts only allowlisted bans' grep -Eq '(^|[^0-9])1 listed ban\(s\) are allowlisted' <<<"$err"

assert_ok 'reload with allowlist' "$test_nfban" reload >/dev/null
assert_eq $'10.9.0.0/16\n192.0.2.5\n198.51.100.7' "$(cat "$nft_state"/sets/allowed*)" 'reload loads allowlist'
assert_ok 'allow rule still before bans after reload' grep -Eq '^ip saddr @allowed(_next)? accept$' <<<"$(sed -n 2p "$nft_state/chains/prerouting")"
out=$("$test_nfban" status)
assert_ok 'status counts allowlist' grep -Fxq 'allowlisted=3' <<<"$out"

out=$(printf '10.9.0.0/16\n203.0.113.200\n' | "$test_nfban" allow rm --batch)
assert_ok 'allow batch remove summary' grep -q 'Removed entries[[:space:]]*1' <<<"$out"
assert_fail 'removed allow subnet gone live' grep -Fxq 10.9.0.0/16 "$nft_state"/sets/allowed*
out=$("$test_nfban" allow rm 198.51.100.7)
assert_eq '+ Removed exact allowlist entry 198.51.100.7' "$out" 'allow rm exact'
"$test_nfban" allow rm 192.0.2.5 >/dev/null
assert_eq '' "$(cat "$config_dir/allow.txt")" 'allowlist file kept empty'
assert_ok 'unallowed host is blocked again' "$test_nfban" check 192.0.2.5 >/dev/null
printf '192.0.2.0/24\n10.9.9.9\n10.9.1.1\n10.8.1.1\n198.51.100.8\n' | "$test_nfban" block rm --batch >/dev/null

# 12b. allow commands require live rules with the allowlist set.
rm -f -- "$nft_state"/sets/allowed*
assert_fail 'allow add needs allowlist set' "$test_nfban" allow add 192.0.2.1 2>/dev/null
assert_fail 'status unavailable without allowlist set' "$test_nfban" status >/dev/null
assert_ok 'reload restores allowlist set' "$test_nfban" reload >/dev/null

# 13. self-update: up-to-date, invalid payload rejection, atomic replacement
cat >"$mock_bin/curl" <<'MOCK_CURL'
#!/usr/bin/env bash
set -euo pipefail
out=
while (($#)); do
  case $1 in
    -o) out=$2; shift 2 ;;
    *) shift ;;
  esac
done
cp -- "${MOCK_UPDATE_SRC:?}" "$out"
MOCK_CURL
chmod +x -- "$mock_bin/curl"

export MOCK_UPDATE_SRC=$tmpdir/update_src
cp -- "$test_nfban" "$tmpdir/nfban.orig"
cp -- "$test_nfban" "$MOCK_UPDATE_SRC"
out=$("$test_nfban" self-update)
assert_eq '+ Already up to date' "$out" 'self-update reports already up to date'

printf '<html>404</html>\n' >"$MOCK_UPDATE_SRC"
assert_fail 'self-update rejects non-bash download' "$test_nfban" self-update >/dev/null 2>&1
assert_ok 'self-update preserves script on invalid download' cmp -s -- "$test_nfban" "$tmpdir/nfban.orig"

printf '#!/usr/bin/env bash\n# updated\necho updated\n' >"$MOCK_UPDATE_SRC"
out=$("$test_nfban" self-update)
assert_ok 'self-update reports updated path' grep -Fq "+ Updated $test_nfban" <<<"$out"
assert_ok 'self-update replaces script content' cmp -s -- "$MOCK_UPDATE_SRC" "$test_nfban"
assert_ok 'self-update keeps script executable' test -x "$test_nfban"

printf 'Passed: %d, Failed: %d\n' "$pass" "$fail"
((fail == 0))
