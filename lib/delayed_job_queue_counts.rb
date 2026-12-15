# frozen_string_literal: true

# Row counts per queue for the Prometheus delayed_job gauges (enqueued, pending), shared by every job a worker runs.
# prometheus_exporter's own plugin runs two COUNT(*) per job. On a delayed_jobs table of ~450,000 rows (PROD release
# 2026-12-14, decidim.swiss#228) that kept Postgres at 3 cores and the drain at ~400 jobs per minute instead of ~50,000.
# Prometheus scrapes every 30 s, so one GROUP BY query per worker and TTL is as fine-grained as the data gets.
class DelayedJobQueueCounts
  TTL = 30 # seconds, the ServiceMonitor interval

  def self.from_database
    Delayed::Job.group(:queue)
                .pluck(:queue, Arel.sql('COUNT(*)'), Arel.sql('COUNT(*) FILTER (WHERE attempts = 0 AND locked_at IS NULL)'))
                .to_h { |queue, enqueued, pending| [queue, [enqueued, pending]] }
  end

  def initialize(ttl: TTL, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }, &loader)
    @ttl = ttl
    @clock = clock
    @loader = loader || self.class.method(:from_database)
    @counts = {}
    @loaded_at = nil
  end

  # => [enqueued, pending] of the queue
  def for(queue)
    refresh if @loaded_at.nil? || @clock.call - @loaded_at >= @ttl
    @counts.fetch(queue, [0, 0])
  end

  private

  # A metric must never fail a job: on an error the old counts stay and the next try is one TTL away.
  def refresh
    @counts = @loader.call
  rescue StandardError => e
    Rails.logger.warn("DelayedJobQueueCounts: #{e.class}: #{e.message}")
  ensure
    @loaded_at = @clock.call
  end
end
