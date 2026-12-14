# frozen_string_literal: true

# One-time spread of the first inactivity warnings (decidim.swiss#228, PROD release 2026-12-14). Decidim's nightly
# DeleteInactiveParticipantsJob queues one ProcessInactiveParticipantJob per user, each of which sends a mail at once; the first
# night on PROD would be ~3,300 mails, ~3,100 of them from Dialog's SMTP (INT answered 421 to bursts).
#
# Same work as the nightly job, but inside one transaction: DeleteInactiveParticipantsJob runs for the organizations in
# DELETE_INACTIVE_ACCOUNTS_ORGANIZATION_IDS, then the queued per-user jobs get run_at = now + n * EVERY_MINUTES for every
# PER_BATCH jobs, and only then the transaction commits, so no worker sees a job before its time.
# Dry run without APPLY=1 (everything is rolled back). Refuses to run when such jobs are already queued (no double mails).
# The nightly job at 00:00 queues whoever has no warning yet, so the last batch has to be due before the next midnight.
# Runbook step c-inactive-warnings-staggered, after 2-up:
#
#   oc exec -i -c rails "$(pod)" -- env APPLY=1 bundle exec rails runner - < scripts/stagger_inactive_warnings.rb
apply = ENV['APPLY'] == '1'
per_batch = ENV.fetch('PER_BATCH', 250).to_i
every = ENV.fetch('EVERY_MINUTES', 15).to_i.minutes
organization_ids = DeleteInactiveAccountsJob.organization_ids
raise 'DELETE_INACTIVE_ACCOUNTS_ORGANIZATION_IDS is empty' if organization_ids.empty?
raise "Inactivity period below Decidim's minimum" if Decidim.delete_inactive_users_after_days < Decidim.minimum_inactivity_period

jobs = Delayed::Job.where(failed_at: nil).where('handler LIKE ?', '%ProcessInactiveParticipantJob%')
raise "#{jobs.count} ProcessInactiveParticipantJob already queued" if jobs.exists?

now = Time.current
ActiveRecord::Base.transaction do
  Decidim::Organization.where(id: organization_ids).find_each { |organization| Decidim::DeleteInactiveParticipantsJob.perform_now(organization) }
  ids = jobs.order(:id).pluck(:id)
  ids.each_slice(per_batch).with_index { |slice, i| Delayed::Job.where(id: slice).update_all(run_at: now + (i * every)) } # rubocop:disable Rails/SkipsModelValidations
  batches = (ids.size / per_batch.to_f).ceil
  last = now + (([batches, 1].max - 1) * every)
  raise "last batch #{last} is after midnight" if last >= Time.zone.now.tomorrow.beginning_of_day

  puts "#{ids.size} jobs in #{batches} batches of #{per_batch}, every #{every.inspect}, first #{now}, last #{last}"
  puts(apply ? "STAGGERED: #{ids.size}" : 'dry run, rolled back (APPLY=1 commits)')
  raise ActiveRecord::Rollback unless apply
end
