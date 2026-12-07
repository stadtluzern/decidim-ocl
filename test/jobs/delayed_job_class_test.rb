# frozen_string_literal: true

require 'test_helper'

# config/initializers/delayed_job_class.rb: job_class resolved from the handler YAML in SQL.
class DelayedJobClassTest < ActiveSupport::TestCase
  def create_job(job_class, failed_at: nil)
    Delayed::Job.create!(
      handler: "--- !ruby/object:ActiveJob::QueueAdapters::DelayedJobAdapter::JobWrapper\n" \
               "job_data:\n  job_class: #{job_class}\n  queue_name: default\n",
      failed_at:
    )
  end

  setup do
    @foo = create_job('FooJob')
    @foo_bar = create_job('FooBarJob')
  end

  test 'with_job_class exposes the class from the handler' do
    assert_equal %w[FooBarJob FooJob], Delayed::Job.with_job_class.map(&:job_class).sort
  end

  test 'for_job_class matches exactly, not by prefix' do
    assert_equal [@foo], Delayed::Job.for_job_class('FooJob').to_a
    assert_empty Delayed::Job.for_job_class('Foo')
  end

  test 'search_job_class is case-insensitive and substring-based' do
    assert_equal [@foo, @foo_bar].sort_by(&:id), Delayed::Job.search_job_class('foo').sort_by(&:id)
    assert_equal [@foo_bar], Delayed::Job.search_job_class('BARjob').to_a
  end

  test 'search_job_class treats LIKE wildcards literally' do
    assert_empty Delayed::Job.search_job_class('%')
    assert_empty Delayed::Job.search_job_class('F_oJob')
  end

  test 'search_job_class ignores handler content other than the class' do
    assert_empty Delayed::Job.search_job_class('queue_name')
  end

  test 'CronJob.delayed_job finds the job by exact class and skips failed ones' do
    cron = Class.new(CronJob) { def self.name = 'FooJob' }

    assert_equal @foo, cron.delayed_job
    @foo.update!(failed_at: Time.current)
    assert_nil cron.delayed_job
  end
end
