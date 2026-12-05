# frozen_string_literal: true

require 'test_helper'

# lib/tasks/jobs.rake (db:schedule_jobs, run after every db:migrate) only requires app/jobs/**/*_job.rb: a CronJob in a file with another
# name is never scheduled (DeleteInactiveAccounts was not, found on the INT rehearsal 2026-12-05).
class CronJobSchedulingTest < ActiveSupport::TestCase
  test 'every CronJob lives in a *_job.rb file that db:schedule_jobs requires' do
    Rails.application.eager_load!

    scheduled_files = Rails.root.glob('app/jobs/**/*_job.rb').to_set(&:to_s)
    files = CronJob.subclasses.to_h { |job| [job.name, Object.const_source_location(job.name).first] }

    assert_not_empty files
    assert_empty files.reject { |_, file| scheduled_files.include?(file) }.keys, 'CronJob classes db:schedule_jobs does not find'
  end
end
