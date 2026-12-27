#!/bin/sh
# resource_linux.sh -- Linux port of the C1-R7 resource runner (resource_r7.sh).
#
# Scope: the same 27 bounded fixtures, in the same order, with the same expected
# exit codes as the macOS runner. The fixture section is copied verbatim from
# resource_r7.sh (lines 52-241). Only the non-portable parts were changed:
#   * macOS `/usr/bin/time -l` (maximum RSS of the main process) is replaced by
#     measure_linux.rb, which samples the process group started for each fixture
#     and reports the peak of the summed RSS of all processes in the group (the
#     contract metric), wall seconds, exit status and leftover processes;
#   * no rbenv: `ruby` and `bundle` are taken from PATH;
#   * the candidate work tree is given explicitly (argument 2 or JC_WT).
#
# Every CONDITION line applies the contract limits to one fixture:
#   exit == expected | real_seconds <= 30 | peak_group_rss_bytes < 1 GiB
#   (1073741824 bytes) | no signal termination | no leftover child process.
#
# This file is a verification aid. It is not part of the release candidate and is
# not packaged into the gem.
#
# Usage:  sh resource_linux.sh OUT_FILE [CANDIDATE_WORK_TREE]
#   JC_REQUIRE_IDENTITY=1  RESOURCE_EXIT=2 unless the work tree is exactly the
#                          candidate recorded in candidate.txt (clean checkout)
#   JC_ECHO=1              also copy the report to stdout
# Output: OUT_FILE; exit = RESOURCE_EXIT (0 all 27 PASS, 1 any FAIL, 2 harness error)
set -u

HERE=$(cd "$(dirname "$0")" && pwd -P)
MEASURE="$HERE/measure_linux.rb"
CANDIDATE_FILE="$HERE/candidate.txt"
OUT="$1"
WT="${2:-${JC_WT:-$PWD}}"
LIMIT_SECONDS=30
LIMIT_RSS_BYTES=1073741824

for tool in ruby bundle git mktemp awk sed; do
  command -v "$tool" >/dev/null 2>&1 || { echo "RESOURCE_EXIT=2 (missing tool: $tool)" >&2; exit 2; }
done
[ -f "$MEASURE" ] || { echo "RESOURCE_EXIT=2 (missing $MEASURE)" >&2; exit 2; }
[ -f "$CANDIDATE_FILE" ] || { echo "RESOURCE_EXIT=2 (missing $CANDIDATE_FILE)" >&2; exit 2; }
{ [ -d "$WT/lib" ] && [ -f "$WT/exe/jobcompat" ] && [ -f "$WT/Gemfile" ]; } || { echo "RESOURCE_EXIT=2 ($WT is not a jobcompat work tree)" >&2; exit 2; }
[ -r /proc/self/stat ] || { echo "RESOURCE_EXIT=2 (Linux /proc is required)" >&2; exit 2; }

export BUNDLE_GEMFILE="$WT/Gemfile"
[ -d "$WT/.bundle" ] && export BUNDLE_APP_CONFIG="$WT/.bundle"
# Resolve the gem path exactly as bundler itself sees it for this work tree (for example the
# `vendor` path that ruby/setup-ruby records in <work tree>/.bundle/config), so that
# `bundle exec` started in the fixture repositories (outside the work tree) uses the same gems.
# An already-set BUNDLE_PATH wins. Nothing configured -> bundler defaults stay unchanged.
if [ -z "${BUNDLE_PATH:-}" ]; then
  # Accept the output shapes of bundler 2.x ("Path: /x") and 4.x ("Set for your local app (...): \"/x\"").
  bp=$(cd "$WT" 2>/dev/null && bundle config get path 2>/dev/null | sed -n 's/^[^:]*: *"\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' | head -n 1)
  case "$bp" in
    "") ;;
    /*) export BUNDLE_PATH="$bp" ;;
    *) export BUNDLE_PATH="$WT/$bp" ;;
  esac
fi
TMP=$(mktemp -d "${TMPDIR:-/tmp}/jc-res-linux.XXXXXX")
trap 'rm -rf "$TMP"' EXIT

# Candidate identity of the work tree under test (read-only).
want_sha=$(sed -n 's/^candidate_commit=//p' "$CANDIDATE_FILE")
want_tree=$(sed -n 's/^candidate_tree=//p' "$CANDIDATE_FILE")
have_sha=$(git -C "$WT" rev-parse HEAD 2>/dev/null || echo none)
have_tree=$(git -C "$WT" rev-parse 'HEAD^{tree}' 2>/dev/null || echo none)
dirty=$(git -C "$WT" status --porcelain --untracked-files=no 2>/dev/null | wc -l | tr -d ' ')
if [ -n "$want_sha" ] && [ "$have_sha" = "$want_sha" ] && [ "$have_tree" = "$want_tree" ] && [ "$dirty" = 0 ]; then
  IDENTITY=VERIFIED
else
  IDENTITY=MISMATCH
fi
if [ "${JC_REQUIRE_IDENTITY:-0}" = 1 ] && [ "$IDENTITY" != VERIFIED ]; then
  {
    echo "candidate identity: $IDENTITY (HEAD $have_sha, tree $have_tree, dirty_tracked_entries $dirty; expected $want_sha / $want_tree)"
    echo "RESOURCE_EXIT=2"
  } > "$OUT"
  [ "${JC_ECHO:-0}" = 1 ] && cat "$OUT"
  exit 2
fi

{
echo "identity: $IDENTITY (HEAD $have_sha, tree $have_tree, dirty_tracked_entries $dirty; expected $want_sha / $want_tree)"
echo "environment: $(uname -rms) | $(. /etc/os-release 2>/dev/null && echo "${PRETTY_NAME:-unknown}") | ruby $(ruby -v) | git $(git --version | cut -d' ' -f3)"
echo "measurement: measure_linux.rb (peak of the summed RSS of the command's process group, sampled from /proc every 0.01 s; bytes; MiB = bytes / 1048576; real = monotonic wall seconds until the command exits)"
echo "limits: exit == expected | real_seconds <= $LIMIT_SECONDS | peak_group_rss_bytes < $LIMIT_RSS_BYTES (1 GiB) | no signal termination | no leftover child process"
echo "sample: jobcompat lib ($(ls "$WT"/lib/jobcompat/*.rb | wc -l | tr -d ' ') files, $(cat "$WT"/lib/jobcompat/*.rb "$WT/lib/jobcompat.rb" 2>/dev/null | wc -c | tr -d ' ') bytes per revision)"
echo "tools: ruby=$(command -v ruby) $(ruby -e 'print RUBY_VERSION') | bundle=$(command -v bundle) | BUNDLE_GEMFILE=$BUNDLE_GEMFILE BUNDLE_APP_CONFIG=${BUNDLE_APP_CONFIG:-unset} BUNDLE_PATH=${BUNDLE_PATH:-unset} BUNDLE_FROZEN=${BUNDLE_FROZEN:-unset} BUNDLE_DEPLOYMENT=${BUNDLE_DEPLOYMENT:-unset}"

# Harness preflight: the measured command must be able to start from a directory outside the
# work tree. Otherwise no fixture can be measured (a bundler start failure would otherwise be
# mistaken for a fixture result, in particular for fixtures whose expected exit code is 1).
if ( cd "$TMP" && bundle exec ruby -e 'exit 0' ) > "$TMP/preflight.log" 2>&1; then
  echo "harness preflight: OK (bundle exec ruby starts from a directory outside the work tree; BUNDLE_PATH=${BUNDLE_PATH:-unset} BUNDLE_APP_CONFIG=${BUNDLE_APP_CONFIG:-unset})"
else
  echo "harness preflight: FAILED (bundle exec ruby does not start from a directory outside the work tree)"
  echo "  preflight output (head):"
  sed -n '1,20p' "$TMP/preflight.log" | sed 's/^/    /'
  echo "  preflight diagnostics: cwd=$TMP | ruby=$(command -v ruby) | bundle=$(command -v bundle) | $(bundle -v 2>&1 | tr '\n' ' ')"
  echo "  bundle config get path (from the work tree): $(cd "$WT" && bundle config get path 2>&1 | tr '\n' ' ')"
  echo "SUMMARY conditions=27 pass=0 fail=0 harness_errors=27 identity=$IDENTITY"
  echo "RESOURCE_EXIT=2"
  exit 2
fi

new_repo() {
  dir="$TMP/$1"
  mkdir -p "$dir"
  git -C "$dir" init -q
  git -C "$dir" config user.email t@example.com
  git -C "$dir" config user.name t
  echo "$dir"
}
commit_all() {
  git -C "$1" add -A >/dev/null 2>&1
  git -C "$1" commit -q -m "$2"
  git -C "$1" rev-parse HEAD
}

FAIL=0
HARNESS=0
RSS_LIST=""
COND_PASS=0
COND_FAIL=0
measure() {
  n="$1" name="$2" expected_exit="$3" fmt="$4" dir="$5" base="$6"
  shift 6
  res="$TMP/res.$n.json" out="$TMP/out.$n.txt" err="$TMP/err.$n.txt" merr="$TMP/merr.$n.txt"
  # The helper's own stderr is kept apart from the measured command's stderr and is only
  # shown (head) when a harness error is recorded for this fixture.
  if [ "$fmt" = json ]; then
    ( cd "$dir" && ruby "$MEASURE" --out "$out" --err "$err" --json "$res" -- bundle exec ruby -I"$WT/lib" "$WT/exe/jobcompat" check --base "$base" --format json "$@" ) 2> "$merr"
  else
    ( cd "$dir" && ruby "$MEASURE" --out "$out" --err "$err" --json "$res" -- bundle exec ruby -I"$WT/lib" "$WT/exe/jobcompat" check --base "$base" "$@" ) 2> "$merr"
  fi
  measure_status=$?
  fields=""
  if [ -s "$res" ]; then
    fields=$(ruby -rjson -e 'j = JSON.parse(File.read(ARGV[0])); %w[exitstatus termsig wall_seconds peak_group_rss_bytes leader_peak_rss_bytes max_group_processes samples leftover_after_tail leftover_max_during_tail leftover_killed].each { |k| v = j[k]; v = "null" if v.nil?; puts "#{k}=#{v}" }' "$res" 2>/dev/null)
  fi
  if [ -z "$fields" ]; then
    HARNESS=$((HARNESS + 1))
    COND_FAIL=$((COND_FAIL + 1))
    echo "MEASURE $n $name $fmt :: HARNESS_ERROR (measure_linux.rb exit=$measure_status, no result)"
    echo "  measure helper stderr: $(head -n 3 "$merr" 2>/dev/null | tr '\n' '|')"
    echo "  command stderr: $(head -n 3 "$err" 2>/dev/null | tr '\n' '|')"
    echo "  result file: $(head -c 300 "$res" 2>/dev/null | tr '\n' ' ')"
    echo "CONDITION $n FAIL (harness error)"
    return 0
  fi
  eval "$fields"
  if grep -q -E 'Bundler::|in locally installed gems|bundler/setup\.rb' "$err" 2>/dev/null; then
    HARNESS=$((HARNESS + 1))
    COND_FAIL=$((COND_FAIL + 1))
    echo "MEASURE $n $name $fmt :: exit=$exitstatus (expected=$expected_exit) :: HARNESS_ERROR (bundler failure on stderr, the measured command did not run)"
    echo "  stderr lines: $(head -n 2 "$err" | tr '\n' '|')"
    echo "  measure helper stderr: $(head -n 3 "$merr" 2>/dev/null | tr '\n' '|')"
    echo "CONDITION $n FAIL (harness error)"
    return 0
  fi
  rss="$peak_group_rss_bytes"
  rss_mib=$(ruby -e 'printf "%.2f", ARGV[0].to_i / 1048576.0' "$rss")
  real="$wall_seconds"
  RSS_LIST="$RSS_LIST $rss"
  code="$exitstatus"
  [ "$code" = null ] && code="signal$termsig"
  echo "MEASURE $n $name $fmt :: exit=$code (expected=$expected_exit) :: peak_rss_bytes=$rss :: peak_rss_mib=${rss_mib} :: real_seconds=$real :: stdout_bytes=$(wc -c < "$out" | tr -d ' ') :: stderr_bytes=$(wc -c < "$err" | tr -d ' ')"
  echo "  linux: leader_peak_rss_bytes=$leader_peak_rss_bytes max_group_processes=$max_group_processes samples=$samples termsig=$termsig leftover_after_tail=$leftover_after_tail leftover_max_during_tail=$leftover_max_during_tail leftover_killed=$leftover_killed"
  echo "  categories: $(grep -o '"category": "[a-z_]*"' "$out" | sort | uniq -c | sed 's/^ *//' | tr '\n' ';')"
  echo "  status/summary: $(grep -o '"status": "[a-z]*"\|"errors": [0-9]*\|"warnings": [0-9]*\|"suppressed": [0-9]*' "$out" | head -n 4 | tr '\n' ' ')"
  echo "  stderr lines: $(head -n 2 "$err" | tr '\n' '|')"
  verdict=PASS
  why=""
  [ "$exitstatus" = "$expected_exit" ] || { verdict=FAIL; why="$why exit"; }
  awk -v v="$real" -v limit="$LIMIT_SECONDS" 'BEGIN { exit !(v + 0 <= limit) }' || { verdict=FAIL; why="$why time"; }
  { [ "$peak_group_rss_bytes" != null ] && [ "$peak_group_rss_bytes" -lt "$LIMIT_RSS_BYTES" ]; } || { verdict=FAIL; why="$why rss"; }
  [ "$termsig" = null ] || { verdict=FAIL; why="$why signal"; }
  { [ "$leftover_after_tail" = 0 ] && [ "$leftover_max_during_tail" = 0 ]; } || { verdict=FAIL; why="$why leftover"; }
  if [ "$verdict" = PASS ]; then COND_PASS=$((COND_PASS + 1)); else COND_FAIL=$((COND_FAIL + 1)); FAIL=1; fi
  echo "CONDITION $n $verdict (exit=$exitstatus expected=$expected_exit; real_seconds=$real <= $LIMIT_SECONDS; peak_group_rss_bytes=$rss < $LIMIT_RSS_BYTES; termsig=$termsig; leftover=$leftover_after_tail)$why"
}

# ---- fixtures: verbatim copy of resource_r7.sh lines 52-241 (unchanged) ----
F1=$(new_repo normal)
mkdir -p "$F1/lib"
cp -R "$WT/lib/." "$F1/lib/"
B1=$(commit_all "$F1" base)
printf '# sample\n' >> "$F1/lib/jobcompat.rb"
commit_all "$F1" head >/dev/null
measure 1 "normal sample (jobcompat lib, comment-only change)" 0 json "$F1" "$B1"
measure 2 "normal sample (jobcompat lib, comment-only change)" 0 text "$F1" "$B1"

F2=$(new_repo blob)
mkdir -p "$F2/app"
printf '# a\n' > "$F2/app/a.rb"
B2=$(commit_all "$F2" base)
ruby -e 'print "#", "x" * 1048576' > "$F2/app/big.rb"
commit_all "$F2" head >/dev/null
measure 3 "blob 1 MiB + 1 byte (comment only)" 2 json "$F2" "$B2"
measure 4 "blob 1 MiB + 1 byte (comment only)" 2 text "$F2" "$B2"

F3=$(new_repo comment)
mkdir -p "$F3/app"
printf '# a\n' > "$F3/app/a.rb"
B3=$(commit_all "$F3" base)
ruby -e 'print "#", "x" * 524288' > "$F3/app/comment.rb"
commit_all "$F3" head >/dev/null
measure 5 "512 KiB comment file" 0 json "$F3" "$B3"

chain_repo() {
  dir="$TMP/chain$1" n="$2"
  mkdir -p "$dir/app"
  git -C "$dir" init -q
  git -C "$dir" config user.email t@example.com
  git -C "$dir" config user.name t
  printf '# base\n' > "$dir/app/base.rb"
  git -C "$dir" add -A >/dev/null 2>&1
  git -C "$dir" commit -q -m base
  base=$(git -C "$dir" rev-parse HEAD)
  ruby -e 'n = ARGV[0].to_i; puts "class NewJob", "  include Sidekiq::Job", "  def perform(a)", "  end", "end"; n.times { |i| puts "Alias#{i} = #{i.zero? ? "NewJob" : "Alias#{i - 1}"}" }' "$n" > "$dir/app/chain.rb"
  git -C "$dir" add -A >/dev/null 2>&1
  git -C "$dir" commit -q -m head
  echo "$dir $base"
}

set -- $(chain_repo a 63)
F4="$1"; B4="$2"
measure 6 "alias chain 63 edges (64 elements, at limit)" 0 json "$F4" "$B4"
set -- $(chain_repo b 64)
F5="$1"; B5="$2"
measure 7 "alias chain 64 edges (65 elements)" 2 json "$F5" "$B5"
measure 8 "alias chain 64 edges (65 elements)" 2 text "$F5" "$B5"

F6=$(new_repo diagnostics)
mkdir -p "$F6/app"
printf '# a\n' > "$F6/app/a.rb"
B6=$(commit_all "$F6" base)
ruby -e 'puts "def broken(" * 1200' > "$F6/app/broken.rb"
commit_all "$F6" head >/dev/null
measure 9 "syntax diagnostics overflow (1,200 broken lines; one notification per invocation)" 2 json "$F6" "$B6"
echo "  diagnostics: $(ruby -rjson -e 'd = JSON.parse(File.read(ARGV[0])); puts "count=#{d["diagnostics"].length} notifications=#{d["diagnostics"].count { |x| x["message"].include?("syntax diagnostics limit reached") }}"' "$TMP/out.9.txt")"

F7=$(new_repo depth)
mkdir -p "$F7/app"
printf '# a\n' > "$F7/app/a.rb"
B7=$(commit_all "$F7" base)
ruby -e 'print "a = ", "(" * 129, "1", ")" * 129, "\n"' > "$F7/app/deep.rb"
commit_all "$F7" head >/dev/null
measure 10 "nesting depth 129 (limit 128)" 2 json "$F7" "$B7"

F8=$(new_repo dirs)
mkdir -p "$F8/app/a/b/c" "$F8/lib/x/y"
for d in app/a app/a/b app/a/b/c lib lib/x lib/x/y; do printf '# %s\n' "$d" > "$F8/$d/file.rb"; done
printf '# a\n' > "$F8/app/a.rb"
B8=$(commit_all "$F8" base)
printf '# changed\n' > "$F8/app/a.rb"
commit_all "$F8" head >/dev/null
measure 11 "tree with 7 directory records (directories counted per revision)" 0 json "$F8" "$B8"

F9=$(new_repo jc006_explain)
mkdir -p "$F9/app"
printf 'class ExampleJob\n  include Sidekiq::Job\n  def perform(id = nil); end\nend\n' > "$F9/app/example_job.rb"
B9=$(commit_all "$F9" base)
printf 'class ExampleJob\n  include Sidekiq::Job\n  def perform(id); end\nend\n' > "$F9/app/example_job.rb"
commit_all "$F9" head >/dev/null
measure 12 "JC006 --explain (Option B incremental explanation accounting)" 0 text "$F9" "$B9" --explain

F10=$(new_repo alias_explain)
mkdir -p "$F10/app"
ruby -e 'puts "class TargetJob\n  include Sidekiq::Job\n  def perform(a); end\nend"; 63.times { |i| puts "Alias#{i} = #{i.zero? ? "TargetJob" : "Alias#{i - 1}"}" }; puts "Sidekiq::Client.push(\"class\" => \"Alias62\", \"args\" => [1])"' > "$F10/app/jobs.rb"
B10=$(commit_all "$F10" base)
ruby -e 'puts "class TargetJob\n  include Sidekiq::Job\n  def perform(a, b); end\nend"; 63.times { |i| puts "Alias#{i} = #{i.zero? ? "TargetJob" : "Alias#{i - 1}"}" }' > "$F10/app/jobs.rb"
commit_all "$F10" head >/dev/null
measure 13 "64-element alias chain provenance with --explain" 1 text "$F10" "$B10" --explain

F11=$(new_repo r3_unknown_locations)
mkdir -p "$F11/app"
printf '# base\n' > "$F11/app/base.rb"
B11=$(commit_all "$F11" base)
ruby -e '20.times { |i| puts "Cycle#{i} = Cycle#{(i + 1) % 20}" }; 15.times { puts "Cycle0.perform_async(1)" }' > "$F11/app/cycle.rb"
commit_all "$F11" head >/dev/null
measure 14 "R3 20-node unresolved alias cycle + 15 callsites location expansion --explain (C-05)" 0 text "$F11" "$B11" --explain

F12=$(new_repo r3_qualified_names)
mkdir -p "$F12/app"
ruby -e 'puts "module Org\n  module Billing\n    class ChargeJob\n      include Sidekiq::Job\n      def perform(id, cur = \"JPY\"); end\n    end\n    LegacyChargeJob = ChargeJob\n  end\nend\nOrg::Billing::LegacyChargeJob.perform_async(1)"' > "$F12/app/charge.rb"
B12=$(commit_all "$F12" base)
ruby -e 'puts "module Org\n  module Billing\n    class ChargeJob\n      include Sidekiq::Job\n      def perform(id, cur); end\n    end\n    LegacyChargeJob = ChargeJob\n  end\nend\nSidekiq::Client.push(\"class\" => \"Org::Billing::LegacyChargeJob\", \"args\" => [1, \"JPY\"])"' > "$F12/app/charge.rb"
commit_all "$F12" head >/dev/null
measure 15 "R3 qualified namespaced worker + alias-derived Contract + Client String (C-04)" 1 json "$F12" "$B12"

F13=$(new_repo r4_bulk_shared_receiver)
mkdir -p "$F13/app"
cat > "$F13/app/bulk.rb" <<'RUBY'
module Admin
  class WidgetJob
    include Sidekiq::Job
    def perform(*args); end
  end
end
Admin::WidgetJob.perform_bulk([[1], [1, 2], [1, 2, 3]])
Sidekiq::Client.push_bulk("class" => Admin::WidgetJob, "args" => [[], [1, 2]])
Sidekiq::Client.push_bulk("class" => "Admin::WidgetJob", "args" => [[1], [1, 2, 3, 4]])
RUBY
B13=$(commit_all "$F13" base)
cat > "$F13/app/bulk.rb" <<'RUBY'
module Admin
  class WidgetJob
    include Sidekiq::Job
    def perform(a, b); end
  end
end
Admin::WidgetJob.perform_bulk([[1], [1, 2]])
RUBY
commit_all "$F13" head >/dev/null
measure 16 "R4 shared bulk receivers across lexical/client_constant/exact_string (C-04/C-05D)" 1 json "$F13" "$B13"
measure 17 "R4 multi-arity group sorting + producer/finding facts --explain (C-05C/C-05D)" 1 text "$F13" "$B13" --explain

# R5: budget counters come from a second, unmeasured run of the same command.
cat > "$TMP/counters.rb" <<'RUBY'
require "jobcompat"
module CounterPeak
  def charge(name, units = 1)
    super.tap { ($peak ||= {})[name] = [($peak[name] || 0), count(name)].max }
  end
end
Jobcompat::Budget.prepend(CounterPeak)
at_exit { warn "COUNTERS " + %i[work alias_work derived_revision derived_pair facts_pair].map { |n| "#{n}=#{($peak || {})[n].to_i}" }.join(" ") }
RUBY
counters() {
  dir="$1" base="$2"
  ( cd "$dir" && bundle exec ruby -I"$WT/lib" -r"$TMP/counters.rb" "$WT/exe/jobcompat" check --base "$base" --format json 2>&1 >/dev/null | grep COUNTERS | sed 's/^/  /' )
}
table_repo() {
  dir=$(new_repo "$1"); mkdir -p "$dir/app"
  printf '# base\n' > "$dir/app/base.rb"; b=$(commit_all "$dir" base)
  ruby -e 'n = ARGV[0].to_i; ARGV[1].to_i.times { puts "TABLE = [#{(1..n).to_a.join(", ")}]" }' "$2" "$3" > "$dir/app/table.rb"
  commit_all "$dir" head >/dev/null
  echo "$dir $b"
}
set -- $(table_repo r5_single 20000 1); D="$1"; B="$2"
measure 18 "R5 one 20,000-element constant table (single fingerprint, C-05B)" 0 json "$D" "$B"; counters "$D" "$B"
set -- $(table_repo r5_pair 1000 2); D="$1"; B="$2"
measure 19 "R5 1,000-element constant table bound twice (wide fingerprints, C-05B)" 0 json "$D" "$B"; counters "$D" "$B"
set -- $(table_repo r5_pair_over 20000 2); D="$1"; B="$2"
measure 20 "R5 20,000-element constant table bound twice (alias_work limit, C-05B)" 2 json "$D" "$B"; counters "$D" "$B"
D=$(new_repo r5_unknown); mkdir -p "$D/app"; printf '# base\n' > "$D/app/base.rb"; B=$(commit_all "$D" base)
ruby -e '200.times { |i| puts "dyn.perform_async(#{(0..100).map { |n| n + i }.join(", ")}, #{"[" * 40}#{i}#{"]" * 40})" }' > "$D/app/calls.rb"
commit_all "$D" head >/dev/null
measure 21 "R5 200 wide and nested unknown calls (structural grouping, C-05C)" 0 json "$D" "$B"; counters "$D" "$B"

# R6: the two fingerprint orderings, wide and deep, and the singles that skip them.
r6_repo() {
  dir=$(new_repo "$1"); mkdir -p "$dir/app"
  printf '# base\n' > "$dir/app/base.rb"; b=$(commit_all "$dir" base)
  ruby -e "$2" > "$dir/app/jobs.rb"
  commit_all "$dir" head >/dev/null
  echo "$dir $b"
}
set -- $(r6_repo r6_singles '2000.times { |i| puts "class Job#{i}; include Sidekiq::Job; def perform(id, locale = :en); end; end" }'); D="$1"; B="$2"
measure 22 "R6 2,000 ordinary workers (single fingerprints, C-05F)" 0 json "$D" "$B"; counters "$D" "$B"
set -- $(r6_repo r6_performs 'puts "class WideJob; include Sidekiq::Job"; 100.times { |i| puts "def perform(#{(0..100).map { |n| "a#{n}" }.join(", ")}); end" }; puts "end"'); D="$1"; B="$2"
measure 23 "R6 100 wide perform definitions of one worker (C-05F)" 0 json "$D" "$B"; counters "$D" "$B"
set -- $(r6_repo r6_scopes '60.times { |i| puts "module M#{i}" }; 200.times { puts "class DeepJob; include Sidekiq::Job; end" }; puts "end\n" * 60'); D="$1"; B="$2"
measure 24 "R6 one worker reopened 200 times under 60 modules (C-05F)" 0 json "$D" "$B"; counters "$D" "$B"
set -- $(r6_repo r6_includes 'puts "module Admin; class Jobs::MailJob"; 200.times { |i| puts "include Sidekiq::Job, #{(0..100).map { |n| "A#{n}" }.join(", ")}" }; puts "end; end"'); D="$1"; B="$2"
measure 25 "R6 200 wide includes of an unsupported declaration (C-05E)" 0 json "$D" "$B"; counters "$D" "$B"

# R7: the SnapshotBuilder orderings: many names in reverse order, and one worker of many performs.
set -- $(r6_repo r7_names '5000.times { |i| puts "class Job#{5000 - i}; include Sidekiq::Job; def perform(id); end; end" }'); D="$1"; B="$2"
measure 26 "R7 5,000 worker names in reverse order (C-05G)" 0 json "$D" "$B"; counters "$D" "$B"
set -- $(r6_repo r7_performs '2000.times { |i| puts "class MailJob; include Sidekiq::Job; def perform(a#{(i * 7919) % 2000}); end; end" }'); D="$1"; B="$2"
measure 27 "R7 one worker reopened 2,000 times with distinct signatures (C-05G)" 0 json "$D" "$B"; counters "$D" "$B"

# ---- end of the verbatim fixture section ----

ruby -e '
  vals = ARGV.map { |x| Integer(x, 10) }
  if vals.empty?
    puts "PEAK_RSS_RANGE (process-group peak RSS sum): no measurements"
  else
    min_b, max_b = vals.minmax
    printf "PEAK_RSS_RANGE (process-group peak RSS sum): min_bytes=%d max_bytes=%d min_mib=%.2f max_mib=%.2f (MiB = bytes / 1048576)\n",
           min_b, max_b, min_b / 1048576.0, max_b / 1048576.0
  end
' $RSS_LIST

if command -v pgrep >/dev/null 2>&1; then
  LEFTOVER=$(pgrep -f 'cat-file --batch' | wc -l | tr -d ' ')
  echo "Leftover git cat-file --batch processes after all measurements: $LEFTOVER"
  [ "$LEFTOVER" = 0 ] || FAIL=1
else
  echo "Leftover git cat-file --batch processes after all measurements: not checked (pgrep not available; per-condition leftover counts come from measure_linux.rb)"
fi
echo "No intentional out-of-memory tests were run."
echo "SUMMARY conditions=27 pass=$COND_PASS fail=$COND_FAIL harness_errors=$HARNESS identity=$IDENTITY"
if [ "$HARNESS" -gt 0 ]; then RESOURCE_EXIT=2; else RESOURCE_EXIT=$FAIL; fi
echo "RESOURCE_EXIT=$RESOURCE_EXIT"
} > "$OUT" 2>&1
[ "${JC_ECHO:-0}" = 1 ] && cat "$OUT"
exit "$RESOURCE_EXIT"
