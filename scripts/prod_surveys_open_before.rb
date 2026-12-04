# frozen_string_literal: true

# Read-only (SELECTs only, works on the 0.29 database). How many surveys are open on PROD BEFORE the upgrade, per tenant, with the
# rule scripts/migrate_survey_settings.rb applies after it: the active step of a process that has steps, else `default_step`, reads
# `allow_answers` from the component settings (0.31 reads the survey column, which the Decidim migration leaves NULL, so every survey
# is closed until that script ran). Keep the output: after the upgrade the dry run of migrate_survey_settings.rb must show the same
# numbers (`open`), and DEV/INT showed they do.
#
#   N=pitc-decidim-stlu-prod; P=$(oc -n $N get pods -l app=rails -o name | head -1)
#   oc -n $N exec -i -c rails $P -- bundle exec rails runner - < scripts/prod_surveys_open_before.rb | grep -v -E '^[DIWEF], \['
#
# Columns: host, surveys (with a component and space), open_029 (allow_answers true in the effective step), open_published (also the
# survey's component and space are published; these are the ones visitors see), open_published_not_ended (global ends_at not passed).
rows = ActiveRecord::Base.connection.select_rows(<<~SQL.squish.split.join(' '))
  WITH surv AS (
    SELECT s.id AS sid, c.published_at IS NOT NULL AS cpub, c.participatory_space_type AS st, c.participatory_space_id AS sp, c.settings
      FROM decidim_surveys_surveys s JOIN decidim_components c ON c.id = s.decidim_component_id),
  space AS (
    SELECT 'Decidim::ParticipatoryProcess' AS t, id, decidim_organization_id AS org, published_at IS NOT NULL AS pub FROM decidim_participatory_processes
    UNION ALL SELECT 'Decidim::Assembly', id, decidim_organization_id, published_at IS NOT NULL FROM decidim_assemblies
    UNION ALL SELECT 'Decidim::Conference', id, decidim_organization_id, published_at IS NOT NULL FROM decidim_conferences),
  eff AS (
    SELECT surv.*, space.org, space.pub,
           (SELECT ps.id FROM decidim_participatory_process_steps ps WHERE surv.st = 'Decidim::ParticipatoryProcess'
              AND ps.decidim_participatory_process_id = surv.sp AND ps.active LIMIT 1) AS active_step
      FROM surv JOIN space ON space.t = surv.st AND space.id = surv.sp),
  flag AS (
    SELECT eff.*, coalesce(CASE WHEN active_step IS NOT NULL THEN settings->'steps'->(active_step::text)->>'allow_answers'
                                ELSE settings->'default_step'->>'allow_answers' END, 'false') = 'true' AS is_open,
           (settings->'global'->>'ends_at') AS ends_at FROM eff)
  SELECT o.host, count(*), count(*) FILTER (WHERE is_open), count(*) FILTER (WHERE is_open AND cpub AND pub),
         count(*) FILTER (WHERE is_open AND cpub AND pub AND (ends_at IS NULL OR ends_at = '' OR ends_at::timestamptz >= now()))
    FROM flag JOIN decidim_organizations o ON o.id = flag.org GROUP BY o.host ORDER BY o.host
SQL
puts 'host,surveys,open_029,open_published,open_published_not_ended'
rows.each { |r| puts r.join(',') }
puts "total,#{rows.sum { _1[1].to_i }},#{rows.sum { _1[2].to_i }},#{rows.sum { _1[3].to_i }},#{rows.sum { _1[4].to_i }}"
