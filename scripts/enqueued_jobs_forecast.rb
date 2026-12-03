# frozen_string_literal: true

# Forecast of the jobs the 0.29.7 -> 0.31.9 upgrade enqueues (decidim.swiss#228): type and count. Read-only (SELECTs only).
#
#   N=pitc-decidim-stlu-prod; P=$(oc -n $N get pods -l app=rails -o name | head -1)
#   oc -n $N exec -i -c rails $P -- bundle exec rails runner - < scripts/enqueued_jobs_forecast.rb \
#     | grep -v -E '^[DIWEF], \[' > forecast-prod.csv
#
# Run it BEFORE the deployment: the scrubbed DEV copy cannot be used, scrub_database.rb nulls versions.object_changes,
# so the dominant source (PaperTrailJob) is missing there.
#
#   exact     counted with the rule the upgrade uses. Verified on INT: the 11-30 dump had 51,533 versions with a change set,
#             the migration queued 51,534; the follows count matched the 7,570 queued
#   estimate  mails of user_groups:remove, not verified; groups and members counted from the 0.29 tables
#
# Not predictable from the data, observed on INT: ActiveStorage::PurgeJob 238 (attachments_cleanup),
# Decidim::MachineTranslationResourceJob 288 and Decidim::FindAndUpdateDescendantsJob 5 (taxonomy import).
# Cron jobs are not counted (db:migrate recreates them).

conn = ActiveRecord::Base.connection
rows = []

# 1. ChangeObjectChangesOnVersions: one PaperTrailJob per version with a change set. After the migration (e.g. INT) the
#    data sits in old_object_changes.
column = conn.column_exists?(:versions, :old_object_changes) ? 'old_object_changes' : 'object_changes'
rows << ['Decidim::Migrate::PaperTrailJob', conn.select_value("SELECT count(*) FROM versions WHERE #{column} IS NOT NULL"), 'exact']

# 2. fix_deleted_private_follows: one DestroyPrivateUsersFollowsJob per user with follows and private, non-transparent space.
follower_ids = Decidim::Follow.distinct.pluck(:decidim_user_id)
follows = Decidim::Organization.order(:id).to_h do |org|
  spaces = org.participatory_spaces.select { |s| s.respond_to?(:private_space?) && s.private_space? }
  spaces = spaces.reject { |s| s.respond_to?(:is_transparent?) && s.is_transparent? }
  [org.host, spaces.size * org.users.where(id: follower_ids).count]
end
rows << ['Decidim::Admin::DestroyPrivateUsersFollowsJob', follows.values.sum, 'exact']

# 3. user_groups:remove: one mail per group (reset instructions) and one per confirmed, active member (deprecation notice).
mails = conn.select_rows(<<~SQL.squish).to_h { |host, n| [host, n.to_i] }
  SELECT o.host, count(*) FROM (
    SELECT g.decidim_organization_id AS org FROM decidim_users g
      WHERE g.type = 'Decidim::UserGroup' AND g.encrypted_password = ''
    UNION ALL
    SELECT g.decidim_organization_id FROM decidim_users g
      JOIN decidim_user_group_memberships m ON m.decidim_user_group_id = g.id AND m.role IN ('creator', 'admin', 'member')
      JOIN decidim_users u ON u.id = m.decidim_user_id AND u.deleted_at IS NULL AND NOT u.blocked AND u.confirmed_at IS NOT NULL
      WHERE g.type = 'Decidim::UserGroup' AND g.encrypted_password = ''
  ) q JOIN decidim_organizations o ON o.id = q.org GROUP BY o.host
SQL
kept = mails.select { |host, _| host.include?('winterthur') }.values.sum
rows << ['ActionMailer::MailDeliveryJob (Decidim::UserGroupMailer), all', mails.values.sum, 'estimate']
rows << ['ActionMailer::MailDeliveryJob (Decidim::UserGroupMailer), kept for Winterthur', kept, 'estimate']

puts 'job_class,count,basis'
rows.each { |klass, n, basis| puts "\"#{klass}\",#{n},#{basis}" }
puts "total (exact + estimate, mails only the kept ones),#{rows[0][1] + rows[1][1] + kept},"
warn "per tenant, follows: #{follows}"
warn "per tenant, group mails: #{mails}"
