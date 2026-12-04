# frozen_string_literal: true

# Read-only (SELECTs only, works on the 0.29 database). Data behind the findings of the INT/DEV rehearsals of the 0.31 upgrade
# (decidim.swiss#228); run it on PROD before the upgrade and hand the lines to the tenants / keep them for the go/no-go:
#
#   N=pitc-decidim-stlu-prod; P=$(oc -n $N get pods -l app=rails -o name | head -1)
#   oc -n $N exec -i -c rails $P -- bundle exec rails runner - < scripts/prod_pre_upgrade_checks.rb | grep -v -E '^[DIWEF], \['
#
# 1 search       comments whose commentable has comments disabled (component setting `comments_enabled` false): the global search crashed on
#                them (500); fixed by app/overrides/cells/decidim/comments/comment_metadata_cell_override.rb, so these are the cards to look at
# 2 cta          organizations whose "call to action" link is relative (no leading /): the 0.31 migration copies it into the hero block as is
#                and the link then only works on the home page (found on ImpulsKöniz: `users/sign_in`)
# 3 accountability  published accountability components in spaces that have categories: after the taxonomy import their category filter
#                tab can be empty (the results controller lists only direct root children)
# 4 documents    participatory documents components whose document is not published: every logged-in participant without a role in the
#                space gets a 500 there TODAY (existing bug, fixed by app/overrides/helpers/decidim/participatory_documents/documents_helper_override.rb)
# 5 uploads      allowed file extensions per organization with entries that are not lower case (an upload of IMG.PNG is rejected when only `png`
#                is listed; Zürich ticket #566) and organizations that miss a common extension
SPACES = <<~SQL.squish
  SELECT 'Decidim::ParticipatoryProcess' AS type, id, decidim_organization_id AS org, published_at FROM decidim_participatory_processes
  UNION ALL SELECT 'Decidim::Assembly', id, decidim_organization_id, published_at FROM decidim_assemblies
  UNION ALL SELECT 'Decidim::Conference', id, decidim_organization_id, published_at FROM decidim_conferences
SQL

conn = ActiveRecord::Base.connection
hosts = conn.select_rows('SELECT id, host FROM decidim_organizations').to_h { |id, host| [id.to_i, host] }
# 1 search
comments = conn.select_rows(<<~SQL.squish)
  WITH space AS (#{SPACES}), root AS (
    SELECT 'Decidim::Proposals::Proposal' AS t, id, decidim_component_id AS comp FROM decidim_proposals_proposals
    UNION ALL SELECT 'Decidim::Debates::Debate', id, decidim_component_id FROM decidim_debates_debates
    UNION ALL SELECT 'Decidim::Meetings::Meeting', id, decidim_component_id FROM decidim_meetings_meetings
    UNION ALL SELECT 'Decidim::Blogs::Post', id, decidim_component_id FROM decidim_blogs_posts
    UNION ALL SELECT 'Decidim::Accountability::Result', id, decidim_component_id FROM decidim_accountability_results
    UNION ALL SELECT 'Decidim::Budgets::Project', p.id, b.decidim_component_id FROM decidim_budgets_projects p
      JOIN decidim_budgets_budgets b ON b.id = p.decidim_budgets_budget_id)
  SELECT s.org, c.id, c.manifest_name, r.t, r.id, count(*)
    FROM decidim_comments_comments cm
    JOIN root r ON r.t = cm.decidim_root_commentable_type AND r.id = cm.decidim_root_commentable_id
    JOIN decidim_components c ON c.id = r.comp
    JOIN space s ON s.type = c.participatory_space_type AND s.id = c.participatory_space_id
   WHERE c.settings->'global'->>'comments_enabled' = 'false'
   GROUP BY s.org, c.id, c.manifest_name, r.t, r.id ORDER BY 1, 2
SQL
rows = comments.map { |org, comp, manifest, type, id, n| ['search', hosts[org.to_i], "component #{comp} (#{manifest})", "#{type.demodulize} #{id}", "#{n} comment(s) on a commentable with comments disabled"] } # rubocop:disable Metrics/ParameterLists

# 2 cta
# (the column is gone after the 0.31 migration; then the link sits in the hero block and this check is skipped)
if conn.column_exists?(:decidim_organizations, :cta_button_path)
  conn.select_rows("SELECT id, cta_button_path FROM decidim_organizations WHERE cta_button_path <> '' AND cta_button_path !~ '^(/|https?://)'").each do |id, path|
    rows << ['cta', hosts[id.to_i], 'organization', path, 'relative link, add a leading /']
  end
end

# 3 accountability
conn.select_rows(<<~SQL.squish).each { |org, comp, type, sid, n| rows << ['accountability', hosts[org.to_i], "component #{comp}", "#{type.demodulize} #{sid}", "#{n} categories, category filter tab may be empty"] }
  WITH space AS (#{SPACES})
  SELECT s.org, c.id, c.participatory_space_type, c.participatory_space_id,
         (SELECT count(*) FROM decidim_categories ct WHERE ct.decidim_participatory_space_type = c.participatory_space_type AND ct.decidim_participatory_space_id = c.participatory_space_id)
    FROM decidim_components c JOIN space s ON s.type = c.participatory_space_type AND s.id = c.participatory_space_id
   WHERE c.manifest_name = 'accountability' AND c.published_at IS NOT NULL AND s.published_at IS NOT NULL
     AND EXISTS (SELECT 1 FROM decidim_categories ct WHERE ct.decidim_participatory_space_type = c.participatory_space_type AND ct.decidim_participatory_space_id = c.participatory_space_id)
   ORDER BY 1, 2
SQL

# 4 documents
conn.select_rows(<<~SQL.squish).each { |org, comp, type, sid, pub, slug| rows << ['documents', hosts[org.to_i], "component #{comp}", "#{type.demodulize} #{sid} #{slug}", "document not published, #{pub ? 'component published: logged-in participants get a 500' : 'component unpublished'}"] } # rubocop:disable Metrics/ParameterLists
  WITH space AS (#{SPACES})
  SELECT s.org, c.id, c.participatory_space_type, c.participatory_space_id, c.published_at IS NOT NULL,
         coalesce((SELECT slug FROM decidim_participatory_processes p WHERE c.participatory_space_type = 'Decidim::ParticipatoryProcess' AND p.id = c.participatory_space_id),
                  (SELECT slug FROM decidim_assemblies a WHERE c.participatory_space_type = 'Decidim::Assembly' AND a.id = c.participatory_space_id), '')
    FROM decidim_participatory_documents_documents d JOIN decidim_components c ON c.id = d.decidim_component_id
    JOIN space s ON s.type = c.participatory_space_type AND s.id = c.participatory_space_id
   WHERE d.published_at IS NULL ORDER BY 1, 2
SQL

# 5 uploads
conn.select_rows('SELECT id, file_upload_settings FROM decidim_organizations ORDER BY id').each do |id, json|
  settings = json.is_a?(String) ? JSON.parse(json) : json.to_h
  (settings['allowed_file_extensions'] || {}).each do |kind, list|
    upper = Array(list).reject { _1 == _1.downcase }
    missing = %w[png jpg jpeg pdf] - Array(list).map(&:downcase) unless kind == 'image'
    missing = %w[png jpg jpeg] - Array(list).map(&:downcase) if kind == 'image'
    rows << ['uploads', hosts[id.to_i], "allowed_file_extensions.#{kind}", Array(list).join(' '), [upper.any? ? "not lower case: #{upper.join(' ')}" : nil, missing.any? ? "missing: #{missing.join(' ')}" : nil].compact.join('; ')] if upper.any? || missing.any?
  end
end

puts 'check,host,what,detail,note'
rows.each { |r| puts r.map { |v| v.to_s.include?(',') ? "\"#{v}\"" : v }.join(',') }
warn rows.group_by(&:first).map { |check, list| "#{check}: #{list.size}" }.join(', ')
