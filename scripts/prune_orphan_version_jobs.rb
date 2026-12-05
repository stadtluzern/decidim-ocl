# frozen_string_literal: true

# Removes queued Decidim::Migrate::PaperTrailJob jobs whose PaperTrail version is gone (decidim.swiss#228). The data migration queues
# one job per version; decidim:upgrade:remove_deleted_users_left_data then destroys the versions of deleted users. Those jobs raise
# RecordNotFound, are retried 25 times with a growing delay (about 20 days) and keep the queue from ever being empty (INT rehearsal
# 2026-12-05: 362 of 51,533). A job whose version has no old_object_changes anymore fails the same way, so it goes too.
# Dry run without APPLY=1, idempotent. Runbook step c-prune-orphan-version-jobs, after the cleanup steps and before the drain snapshot:
#
#   oc exec -i -c rails "$(pod)" -- env APPLY=1 bundle exec rails runner - < scripts/prune_orphan_version_jobs.rb
apply = ENV['APPLY'] == '1'
jobs = Delayed::Job.where(failed_at: nil, cron: nil).where('handler LIKE ?', '%Decidim::Migrate::PaperTrailJob%')
version_id = 'substring(delayed_jobs.handler from ?)'
orphans = jobs.where(<<~SQL.squish, 'arguments:\n  - (\d+)', 'arguments:\n  - (\d+)')
  #{version_id} IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM versions v WHERE v.id = (#{version_id})::bigint AND v.old_object_changes IS NOT NULL)
SQL

puts "PaperTrailJobs queued: #{jobs.count}, version gone or already migrated: #{orphans.count}"
puts(apply ? "PRUNED: #{orphans.delete_all}" : 'dry run, nothing deleted (APPLY=1 deletes)')
