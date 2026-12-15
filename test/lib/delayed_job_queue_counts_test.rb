# frozen_string_literal: true

require 'test_helper'
require 'prometheus_exporter/instrumentation'
require 'delayed_job_queue_counts'

# config/initializers/prometheus.rb counts the rows of delayed_jobs at most once per TTL and worker instead of twice per job
# (decidim.swiss#228, PROD drain of 2026-12-14).
class DelayedJobQueueCountsTest < ActiveSupport::TestCase
  setup do
    @now = 0.0
    @loads = 0
    @counts = DelayedJobQueueCounts.new(ttl: 30, clock: -> { @now }) do
      @loads += 1
      { 'mailers' => [5, 3] }
    end
  end

  test 'queries once per TTL however many jobs run' do
    100.times { assert_equal [5, 3], @counts.for('mailers') }
    assert_equal 1, @loads
    @now = 30.0
    @counts.for('mailers')
    assert_equal 2, @loads
  end

  test 'a queue that is not in the table has no rows' do
    assert_equal [0, 0], @counts.for('default')
  end

  test 'a failing query keeps the old counts, does not raise and is not repeated within the TTL' do
    @counts.for('mailers')
    failing = DelayedJobQueueCounts.new(ttl: 30, clock: -> { @now }) { raise ActiveRecord::StatementInvalid, 'boom' }
    assert_equal [0, 0], failing.for('mailers')
    assert_equal [0, 0], failing.for('mailers')
  end

  test 'the database query counts all rows and the not yet tried, unlocked ones per queue' do
    Delayed::Job.create!(handler: '--- {}', queue: 'q', attempts: 0)
    Delayed::Job.create!(handler: '--- {}', queue: 'q', attempts: 1)
    Delayed::Job.create!(handler: '--- {}', queue: 'q', attempts: 0, locked_at: Time.current, locked_by: 'w')
    Delayed::Job.create!(handler: '--- {}', queue: 'other', attempts: 0)
    counts = DelayedJobQueueCounts.from_database
    assert_equal [3, 1], counts['q']
    assert_equal [1, 1], counts['other']
  end

  # The plugin calls the gem's instrumenter with (job, max_attempts, enqueued, pending, *args); a gem update that changes
  # this signature must fail here and not in a worker.
  test 'prometheus_exporter instrumenter still takes the counts as its 3rd and 4th argument' do
    params = PrometheusExporter::Instrumentation::DelayedJob.instance_method(:call).parameters
    assert_equal %i[job max_attempts enqueued_count pending_count], params.first(4).map(&:last)
  end
end
