# frozen_string_literal: true

# One-time data migration for the 0.29.7 -> 0.31.9 upgrade (decidim.swiss#228): copies the old survey settings onto the survey.
#
# 0.29 kept "open", "anonymous answers allowed" and the announcement in the settings of the component's current step
# (`default_step` for spaces without steps), the dates and `clean_after_publish` in its global settings. 0.31 reads them from
# columns of the survey (`allow_responses`, `allow_unregistered`, `announcement`, `starts_at`, `ends_at`, `clean_after_publish`).
# Decidim's migration adds the columns and leaves them NULL, so after the upgrade every survey is closed.
#
# Only surveys with `allow_responses` NULL are touched, and each of them gets true or false, so running it again changes
# nothing and a value set in the admin is never overwritten. Per column only NULLs are filled. The effective step is chosen
# like Decidim::HasSettings#current_settings does it: the active step of a space that has steps, else `default_step`.
# The announcement is the step one, else the global one. `allow_multiple_answers` (survey_multiple_answers module) is not
# touched.
#
# Run after the migrations and `decidim_surveys:upgrade:fix_survey_permissions`. Dry run by default (prints counts, writes
# nothing), APPLY=1 writes. VERBOSE=1 lists every survey.
#
#   N=pitc-decidim-stlu-int; P=$(oc -n $N get pods -l app=rails -o name | cut -d/ -f2 | head -1)
#   oc -n $N exec -i -c rails $P -- bundle exec rails runner - < scripts/migrate_survey_settings.rb
#   oc -n $N exec -i -c rails $P -- env APPLY=1 bundle exec rails runner - < scripts/migrate_survey_settings.rb

apply = ENV['APPLY'] == '1'
blank = ->(value) { value.blank? || (value.is_a?(Hash) && value.values.all?(&:blank?)) }
time = ->(value) { Time.zone.parse(value.to_s) if value.present? }
rows = []
orphans = []

Decidim::Surveys::Survey.where(allow_responses: nil).find_each do |survey|
  component = survey.component
  space = component&.participatory_space
  (orphans << survey.id) && next unless space

  settings = component[:settings] || {}
  active_step = space.allows_steps? && space.active_step
  step = (active_step ? settings.dig('steps', active_step.id.to_s) : settings['default_step']) || {}
  global = settings['global'] || {}

  attrs = { allow_responses: step['allow_answers'] == true, allow_unregistered: step['allow_unregistered'] == true }
  announcement = [step['announcement'], global['announcement']].find { !blank.call(_1) }
  attrs[:announcement] = announcement if announcement && survey.announcement.blank?
  attrs[:starts_at] = time.call(global['starts_at']) if survey.starts_at.nil? && global['starts_at'].present?
  attrs[:ends_at] = time.call(global['ends_at']) if survey.ends_at.nil? && global['ends_at'].present?
  attrs[:clean_after_publish] = global['clean_after_publish'] if survey.clean_after_publish.nil? && [true, false].include?(global['clean_after_publish'])

  rows << { survey:, host: space.organization.host, attrs:, step_announcement: !blank.call(step['announcement']),
            published: survey.published? && component.published? && space.published? }
end

rows.each { |row| row[:survey].update_columns(row[:attrs]) } if apply # rubocop:disable Rails/SkipsModelValidations

puts "#{apply ? 'APPLIED' : 'DRY RUN, nothing written'}: #{rows.size} surveys with allow_responses NULL, #{orphans.size} skipped (component or space gone)"
cols = %w[host surveys open anonymous announcement_step announcement_global dates ended published_open]
puts cols.join(',')
rows.group_by { _1[:host] }.sort.each do |host, list|
  open = list.select { _1[:attrs][:allow_responses] }
  puts [host, list.size, open.size, open.count { _1[:attrs][:allow_unregistered] },
        list.count { _1[:attrs].key?(:announcement) && _1[:step_announcement] },
        list.count { _1[:attrs].key?(:announcement) && !_1[:step_announcement] },
        list.count { _1[:attrs][:starts_at] || _1[:attrs][:ends_at] },
        open.count { _1[:attrs][:ends_at] && _1[:attrs][:ends_at] < Time.current },
        open.count { _1[:published] }].join(',')
end
rows.each { |r| puts "#{r[:host]} survey=#{r[:survey].id} component=#{r[:survey].decidim_component_id} #{r[:attrs].except(:announcement).inspect}" } if ENV['VERBOSE'] == '1'
