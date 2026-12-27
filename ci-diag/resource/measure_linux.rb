# frozen_string_literal: true

# measure_linux.rb -- Linux process-group resource measurement for one command.
#
# Spawns COMMAND as the leader of a new process group and samples /proc until the
# leader exits (plus a short tail) to track every process in that group.
#
# Reported per run (JSON file; the exit status is the leader's exit status):
#   wall_seconds            monotonic time from spawn until the leader exited
#   exitstatus / termsig    leader exit status (termsig when killed by a signal)
#   peak_group_rss_bytes    peak of the summed resident set size of all processes
#                           in the group (the contract metric: peak RSS sum of the
#                           process group started by the command)
#   leader_peak_rss_bytes   peak RSS of the leader process itself
#   max_group_processes     largest number of live processes seen in the group
#   leftover_after_tail     processes still alive in the group --tail seconds
#                           after the leader exited (killed afterwards and counted
#                           in leftover_killed)
#   time_v_max_rss_kb       optional cross-check from GNU /usr/bin/time -v
#                           (single-process maximum RSS, not the group sum)
#
# The sampled peak is a lower bound of the true peak (sampling interval --poll).
# RSS sums count shared pages once per process, which is conservative. Nothing is
# written except the files named on the command line; command output is not echoed.
#
# Usage:
#   measure_linux.rb --out OUT --err ERR --json RES [--time-summary FILE]
#                    [--poll SECONDS] [--tail SECONDS] -- COMMAND [ARGS...]
# Exit status: the leader's exit status, 128 + signal number when the leader was
# killed by a signal, or 2 on a usage/harness error.

require "etc"
require "json"

options = {poll: 0.01, tail: 1.0}
command = nil
argv = ARGV.dup
until argv.empty?
  arg = argv.shift
  case arg
  when "--out", "--err", "--json", "--time-summary"
    options[arg.delete_prefix("--").tr("-", "_").to_sym] = argv.shift
  when "--poll", "--tail"
    options[arg.delete_prefix("--").to_sym] = Float(argv.shift)
  when "--"
    command = argv
    break
  else
    warn "measure_linux.rb: unknown option #{arg.inspect}"
    exit 2
  end
end
unless options[:out] && options[:err] && options[:json] && command && !command.empty?
  warn "usage: measure_linux.rb --out OUT --err ERR --json RES [--time-summary FILE] [--poll S] [--tail S] -- COMMAND..."
  exit 2
end

PAGE_SIZE = Etc.sysconf(Etc::SC_PAGESIZE)
PROC = "/proc"

def read_file(path)
  File.read(path)
rescue SystemCallError, IOError
  nil
end

# [rss_sum_bytes, process_count, leader_rss_bytes] for one sample of the group.
def sample_group(leader)
  sum = 0
  count = 0
  leader_rss = 0
  Dir.glob("#{PROC}/[0-9]*/stat") do |path|
    raw = read_file(path)
    next unless raw
    close = raw.rindex(")")
    next unless close
    fields = raw[(close + 2)..].split(" ", 4)
    next unless fields && fields[2].to_i == leader
    pid = path.delete_prefix("#{PROC}/").delete_suffix("/stat").to_i
    statm = read_file("#{PROC}/#{pid}/statm")
    rss = statm ? statm.split(" ")[1].to_i * PAGE_SIZE : 0
    sum += rss
    count += 1
    leader_rss = rss if pid == leader
  end
  [sum, count, leader_rss]
end

def os_pretty_name
  release = read_file("/etc/os-release")
  name = release && release[/^PRETTY_NAME="?([^"\n]+)"?/, 1]
  name || "unknown"
end

gnu_time = nil
if options[:time_summary] && File.executable?("/usr/bin/time")
  version = `/usr/bin/time --version 2>&1`
  gnu_time = "/usr/bin/time" if $CHILD_STATUS.success? && version.include?("GNU time")
end

leader_command = command
leader_command = [gnu_time, "-v", "-o", options[:time_summary], *command] if gnu_time

abort "measure_linux.rb: /proc is not available" unless File.directory?(PROC)

out_file = File.open(options[:out], "wb")
err_file = File.open(options[:err], "wb")
null_in = File.open("/dev/null", "r")
started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
leader = spawn(*leader_command, pgroup: true, in: null_in, out: out_file, err: err_file)
out_file.close
err_file.close
null_in.close

peak = 0
leader_peak = 0
max_count = 0
samples = 0
status = nil
loop do
  sum, count, lrss = sample_group(leader)
  peak = sum if sum > peak
  leader_peak = lrss if lrss > leader_peak
  max_count = count if count > max_count
  samples += 1
  status = Process.waitpid2(leader, Process::WNOHANG)
  break if status
  sleep(options[:poll])
end
wall = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

# Tail: keep sampling after the leader exited to observe leftover group processes.
tail_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + options[:tail]
leftover_max = 0
leftover = 0
while Process.clock_gettime(Process::CLOCK_MONOTONIC) < tail_deadline
  _sum, count, _leader_rss = sample_group(leader)
  leftover = count
  leftover_max = count if count > leftover_max
  sleep(options[:poll])
end

killed = 0
if leftover.positive?
  Dir.glob("#{PROC}/[0-9]*/stat") do |path|
    raw = read_file(path)
    next unless raw
    close = raw.rindex(")")
    next unless close
    fields = raw[(close + 2)..].split(" ", 4)
    next unless fields && fields[2].to_i == leader
    pid = path.delete_prefix("#{PROC}/").delete_suffix("/stat").to_i
    begin
      Process.kill("KILL", pid)
      killed += 1
    rescue SystemCallError
      nil
    end
  end
end

time_max_rss_kb = nil
time_elapsed = nil
if gnu_time
  report = read_file(options[:time_summary]).to_s
  time_max_rss_kb = report[/Maximum resident set size \(kbytes\): (\d+)/, 1]&.to_i
  time_elapsed = report[/Elapsed \(wall clock\) time \(h:mm:ss or m:ss\): ([\d:.]+)/, 1]
end

code = status[1].exitstatus || 128 + status[1].termsig.to_i
result = {
  command: command,
  leader_command: leader_command,
  leader_pid: leader,
  exitstatus: status[1].exitstatus,
  termsig: status[1].termsig,
  wall_seconds: wall.round(3),
  poll_seconds: options[:poll],
  tail_seconds: options[:tail],
  samples: samples,
  peak_group_rss_bytes: peak,
  peak_group_rss_mib: (peak / 1048576.0).round(2),
  leader_peak_rss_bytes: leader_peak,
  max_group_processes: max_count,
  leftover_after_tail: leftover,
  leftover_max_during_tail: leftover_max,
  leftover_killed: killed,
  time_v_max_rss_kb: time_max_rss_kb,
  time_v_elapsed: time_elapsed,
  page_size: PAGE_SIZE,
  kernel: `uname -r`.strip,
  os: os_pretty_name,
  ruby: RUBY_DESCRIPTION
}
File.write(options[:json], JSON.pretty_generate(result) + "\n")
exit code
