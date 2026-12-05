#!/usr/bin/env ruby
# frozen_string_literal: true

# Queue drain monitor for the 0.31 upgrade (decidim.swiss#228), runbook steps c-drain-snapshot and c-drain-watch.
#
#   scripts/drain_monitor.rb <env> snapshot   # once, BEFORE the workers start: pending job ids + class -> tmp/runbook/<env>/drain-snapshot.tsv
#   scripts/drain_monitor.rb <env> watch      # after 2-up: every INTERVAL s the ids still pending are pulled; ids of the snapshot that are
#                                             # gone were worked off. Per class: drained, pending, failed, jobs/min, ETA. Ends when the
#                                             # snapshot is worked off (or Ctrl-C), then prints a summary and the PROD projection.
#
# Pending = failed_at IS NULL AND cron IS NULL, the same as step d-queue-drained. Jobs enqueued after the snapshot are not in it, they are
# only counted ("new"). A snapshot id that is not pending and not failed is a finished job (Delayed::Job deletes them).
# <env> is int, prod or dev. Every tick is appended to tmp/runbook/<env>/drain-rate.csv (time,class,total,drained,pending,failed).
#
# Env: INTERVAL=60 (seconds), PROD_FORECAST=/path/enqueued_jobs_forecast.csv (job_class,count,... from scripts/enqueued_jobs_forecast.rb on PROD,
# for the projection), OC_ARGS (default "-n pitc-decidim-stlu-<env>", e.g. add --context), JOBS_TABLE=delayed_jobs (tests only),
# FORCE=1 (overwrite an existing snapshot).

require 'open3'
require 'time'
require 'fileutils'
require 'csv'

env, command = ARGV
abort "usage: #{$PROGRAM_NAME} <int|prod|dev> <snapshot|watch>" unless %w[int prod dev].include?(env) && %w[snapshot watch].include?(command)

DIR = File.expand_path("../tmp/runbook/#{env}", __dir__)
SNAPSHOT = File.join(DIR, 'drain-snapshot.tsv')
HISTORY = File.join(DIR, 'drain-rate.csv')
TABLE = ENV.fetch('JOBS_TABLE', 'delayed_jobs')
INTERVAL = ENV.fetch('INTERVAL', '60').to_i
OC = ENV.fetch('OC_ARGS', "-n pitc-decidim-stlu-#{env}").split
FileUtils.mkdir_p(DIR)

# The class a job is counted under: the ActiveJob class, the mailer for mail jobs, else the YAML object of a plain Delayed job.
CLASS_SQL = <<~SQL.split.join(' ') # rubocop:disable Rails/SquishedSQLHeredocs -- plain Ruby, no ActiveSupport#squish
  coalesce(
    case when handler like '%MailDeliveryJob%'
         then 'MailDeliveryJob ' || coalesce(substring(handler from 'arguments:\\s*-\\s*([A-Za-z0-9_:]+)'), '?') end,
    substring(handler from 'job_class: ([A-Za-z0-9_:]+)'),
    substring(handler from 'object: !ruby/object:([A-Za-z0-9_:]+)'),
    'unknown')
SQL

class SqlError < StandardError; end

# A multi-hour watch must survive a dropped VPN: retried 3 times, then SqlError (snapshot aborts, watch skips the tick).
def sql(query)
  3.times do |attempt|
    out, err, status = Open3.capture3('oc', *OC, 'exec', '-i', 'postgresql-0', '-c', 'postgresql', '--', 'bash', '-c',
                                      'psql -v ON_ERROR_STOP=1 -At -F "|" "$POSTGRES_DB"', stdin_data: query)
    return out.lines.map(&:chomp) if status.success?

    sleep 5 if attempt < 2
    raise SqlError, err.strip.lines.last.to_s if attempt == 2
  end
end

def table(rows, header)
  widths = header.each_index.map { |i| ([header[i]] + rows.map { _1[i].to_s }).map(&:length).max }
  fmt = ->(r) { r.each_index.map { |i| i.zero? ? r[i].to_s.ljust(widths[i]) : r[i].to_s.rjust(widths[i]) }.join('  ') }
  ([fmt.call(header)] + rows.map { fmt.call(_1) }).map { "   #{_1}" }
end

if command == 'snapshot'
  abort "#{SNAPSHOT} exists (a stale snapshot gives wrong numbers). Remove it or run with FORCE=1." if File.exist?(SNAPSHOT) && ENV['FORCE'] != '1'

  rows = sql("select id, #{CLASS_SQL} from #{TABLE} where failed_at is null and cron is null order by id")
  File.write(SNAPSHOT, rows.join("\n") << "\n")
  puts "snapshot #{Time.now.getlocal.iso8601}: #{rows.size} pending jobs -> #{SNAPSHOT}"
  tally = rows.map { _1.split('|', 2).last }.tally.sort_by { |_, n| -n }
  puts table(tally.map { |c, n| [c, n] }, %w[class jobs])
  exit
end

abort "no snapshot, run `#{$PROGRAM_NAME} #{env} snapshot` before the workers start" unless File.exist?(SNAPSHOT)

snap = File.readlines(SNAPSHOT, chomp: true).to_h do |l|
  id, cls = l.split('|', 2)
  [id.to_i, cls]
end
totals = snap.values.tally
prev = nil
first = nil
active = Hash.new { |h, k| h[k] = { from: nil, to: nil } }
last = nil

summary = lambda do
  next unless last

  span_min = (last[:time] - first[:time]) / 60.0
  puts "\nSummary (#{Time.now.getlocal.iso8601}), #{last[:drained_total]} of #{snap.size} snapshot jobs worked off, #{last[:failed_total]} failed, " \
       "#{last[:pending_total]} pending, #{last[:fresh]} new since the snapshot"
  # Only the rows counted exactly (PaperTrailJob, follows); the mail rows are estimates and double-count the kept ones.
  forecast = ENV['PROD_FORECAST'] && File.exist?(ENV['PROD_FORECAST']) ? CSV.read(ENV['PROD_FORECAST'], headers: true).select { _1['basis'] == 'exact' }.to_h { [_1['job_class'], _1['count'].to_i] } : {}
  rows = totals.sort_by { |_, n| -n }.map do |cls, n|
    d = last[:per][cls][:drained]
    a = active[cls]
    mins = a[:from] && a[:to] && a[:to] > a[:from] ? (a[:to] - a[:from]) / 60.0 : nil
    rate = mins&.positive? ? (d - a[:base]) / mins : nil
    proj = if forecast[cls] && rate&.positive?
             "#{forecast[cls]} jobs = #{(forecast[cls] / rate).round} min"
           else
             (forecast[cls] ? "#{forecast[cls]} jobs, no rate" : '')
           end
    [cls, n, d, last[:per][cls][:failed], rate ? format('%.0f', rate) : '-', proj]
  end
  puts table(rows, ['class', 'jobs', 'drained', 'failed', 'jobs/min while active', 'PROD projection'])
  if span_min < 0.5
    puts '   watched for less than 30 s, too short for a rate'
  else
    overall = last[:drained_total] / span_min
    puts "   overall: #{format('%.0f', overall)} jobs/min over #{span_min.round(1)} min of watching"
    puts "   PROD forecast #{forecast.values.sum} exact jobs at the overall rate = about #{(forecast.values.sum / overall).round} min" if forecast.any? && overall.positive?
  end
  puts "   history: #{HISTORY}"
end
trap('INT') do
  summary.call
  exit 130
end

puts "watching #{snap.size} snapshot jobs every #{INTERVAL}s (Ctrl-C prints the summary, run again to resume)"
loop do
  tick = Time.now.getlocal
  begin
    pending = sql("select id from #{TABLE} where failed_at is null and cron is null").to_set(&:to_i)
    failed = sql("select id from #{TABLE} where failed_at is not null").to_set(&:to_i)
  rescue SqlError => e
    warn "#{tick.strftime('%F %T')}  tick skipped, database not reachable: #{e.message}"
    sleep INTERVAL
    next
  end
  per = Hash.new { |h, k| h[k] = { drained: 0, pending: 0, failed: 0 } }
  snap.each do |id, cls|
    if pending.include?(id) then per[cls][:pending] += 1
    elsif failed.include?(id) then per[cls][:failed] += 1
    else per[cls][:drained] += 1
    end
  end
  totals.each_key { per[_1] }
  last = { time: tick, per:, drained_total: per.values.sum { _1[:drained] }, failed_total: per.values.sum { _1[:failed] },
           pending_total: per.values.sum { _1[:pending] }, fresh: (pending - snap.keys.to_set).size }
  first ||= last

  minutes = prev ? (tick - prev[:time]) / 60.0 : nil
  rows = totals.sort_by { |_, n| -n }.filter_map do |cls, n|
    d = per[cls]
    delta = prev ? d[:drained] - prev[:per][cls][:drained] : nil
    if d[:drained].positive?
      a = active[cls]
      a[:base] ||= prev ? prev[:per][cls][:drained] : d[:drained]
      a[:from] ||= prev ? prev[:time] : tick
      a[:to] = tick
    end
    next if d[:pending].zero? && d[:failed].zero? && (delta.nil? || delta.zero?) && prev

    rate = minutes&.positive? ? delta / minutes : nil
    eta = rate&.positive? ? "#{(d[:pending] / rate).ceil} min" : '-'
    [cls, n, d[:drained], d[:pending], d[:failed], rate ? format('%.0f', rate) : '-', eta]
  end
  puts "\n#{tick.strftime('%F %T')}  worked off #{last[:drained_total]}/#{snap.size}, pending #{last[:pending_total]}, failed #{last[:failed_total]}, new #{last[:fresh]}" \
       "#{format(', %.0f jobs/min total', (last[:drained_total] - prev[:drained_total]) / minutes) if minutes}"
  puts table(rows, %w[class jobs drained pending failed jobs/min ETA])
  File.open(HISTORY, 'a') { |f| per.each { |cls, d| f.puts [tick.iso8601, cls, totals[cls], d[:drained], d[:pending], d[:failed]].join(',') } }

  prev = last
  break if last[:pending_total].zero?

  sleep [INTERVAL - (Time.now.getlocal - tick), 1].max
end
summary.call
