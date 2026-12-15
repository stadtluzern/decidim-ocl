# frozen_string_literal: true

if !Rails.env.test? && ENV['PROMETHEUS_EXPORTER_HOST']
  require 'prometheus_exporter/middleware'
  require 'prometheus_exporter/instrumentation'

  PrometheusExporter::Client.default = PrometheusExporter::Client.new(
    host: ENV['PROMETHEUS_EXPORTER_HOST'],
    port: ENV['PROMETHEUS_EXPORTER_PORT'] || PrometheusExporter::DEFAULT_PORT
  )

  # This reports stats per request like HTTP status and timings
  Rails.application.middleware.unshift PrometheusExporter::Middleware

  # This reports basic process stats like RSS and GC info
  proc_type = $ARGV.to_s.match?(/jobs\:work/) ? 'delayed_job' : 'puma_master'
  PrometheusExporter::Instrumentation::Process.start(
    type: proc_type,
    labels: { hostname: `hostname`.strip }
  )

  # This reports delayed job info. Same plugin as PrometheusExporter::Instrumentation::DelayedJob.register_plugin, but the row
  # counts (enqueued, pending) come from DelayedJobQueueCounts, once per 30 s and worker, not twice per job (see there).
  require 'delayed_job_queue_counts'
  if defined?(Delayed::Plugin)
    instrumenter = PrometheusExporter::Instrumentation::DelayedJob.new
    counts = DelayedJobQueueCounts.new
    Delayed::Worker.plugins << Class.new(Delayed::Plugin) do
      callbacks do |lifecycle|
        lifecycle.around(:invoke_job) do |job, *args, &block|
          enqueued, pending = counts.for(job.queue)
          instrumenter.call(job, Delayed::Worker.max_attempts, enqueued, pending, *args, &block)
        end
      end
    end
  end

end
