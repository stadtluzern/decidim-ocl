# frozen_string_literal: true

# Read-only (SELECTs only). Components whose taxonomy-import scope filter would list the scopes of ALL tenants instead of
# their own (decidim.swiss#228; fixed by app/overrides/maintenance/import_models/scope_override.rb). Run on PROD before the
# upgrade, the 0.29 tables are the ones the import reads:
#
#   N=pitc-decidim-stlu-prod; P=$(oc -n $N get pods -l app=rails -o name | head -1)
#   oc -n $N exec -i -c rails $P -- bundle exec rails runner - < scripts/prod_scope_filter_candidates.rb \
#     | grep -v -E '^[DIWEF], \[' > scope-filter-prod.csv
#
# Output: CSV `what,host,manifest,component,space_type,space_id,detail`, one row per finding, a summary per tenant on stderr.
#
# 1. candidate: a component of a manifest that gets a scope filter (proposals, meetings, budgets, debates, accountability,
#    sortitions; the others never got one on INT), in a space with scopes enabled, where neither the component nor its space
#    has a scope that exists. The component's own "scopes_enabled" setting is read when present; when it is not stored, the
#    manifest default applies (accountability "Umsetzungsstand" on INT), so this is a superset: not every candidate gets a
#    filter. `foreign_scopes` is how many other-tenant scopes would be added. Validated on INT: includes the two components
#    that got a 46-item filter.
# 2. foreign scope: the component or its space points to a scope of another tenant; the import then plans that scope tree.

SPACES = <<~SQL.squish
  SELECT 'Decidim::ParticipatoryProcess' AS type, id, decidim_organization_id AS org, scopes_enabled, decidim_scope_id FROM decidim_participatory_processes
  UNION ALL SELECT 'Decidim::Assembly', id, decidim_organization_id, scopes_enabled, decidim_scope_id FROM decidim_assemblies
  UNION ALL SELECT 'Decidim::Conference', id, decidim_organization_id, scopes_enabled, decidim_scope_id FROM decidim_conferences
SQL

conn = ActiveRecord::Base.connection

candidates = conn.select_rows(<<~SQL.squish)
  WITH space AS (#{SPACES})
  SELECT o.host, c.manifest_name, c.id, s.type, s.id,
         'setting=' || coalesce(c.settings->'global'->>'scopes_enabled', 'default') || ' foreign_scopes=' ||
           (SELECT count(*) FROM decidim_scopes f WHERE f.decidim_organization_id <> s.org)
    FROM decidim_components c
    JOIN space s ON s.type = c.participatory_space_type AND s.id = c.participatory_space_id
    JOIN decidim_organizations o ON o.id = s.org
    LEFT JOIN decidim_scopes cs ON cs.id = nullif(c.settings->'global'->>'scope_id', '')::int
    LEFT JOIN decidim_scopes ss ON ss.id = s.decidim_scope_id
   WHERE s.scopes_enabled AND cs.id IS NULL AND ss.id IS NULL
     AND c.manifest_name IN ('proposals', 'meetings', 'budgets', 'debates', 'accountability', 'sortitions')
     AND coalesce(c.settings->'global'->>'scopes_enabled', 'true') <> 'false'
     AND EXISTS (SELECT 1 FROM decidim_scopes f WHERE f.decidim_organization_id <> s.org)
   ORDER BY o.host, c.manifest_name, c.id
SQL

foreign = conn.select_rows(<<~SQL.squish)
  WITH space AS (#{SPACES})
  SELECT o.host, c.manifest_name, c.id, s.type, s.id, 'scope_of=' || so.host
    FROM decidim_components c
    JOIN space s ON s.type = c.participatory_space_type AND s.id = c.participatory_space_id
    JOIN decidim_organizations o ON o.id = s.org
    LEFT JOIN decidim_scopes cs ON cs.id = nullif(c.settings->'global'->>'scope_id', '')::int
    LEFT JOIN decidim_scopes ss ON ss.id = s.decidim_scope_id
    JOIN decidim_organizations so ON so.id = coalesce(cs.decidim_organization_id, ss.decidim_organization_id)
   WHERE s.scopes_enabled AND so.id <> s.org
   ORDER BY o.host, c.manifest_name, c.id
SQL

puts 'what,host,manifest,component,space_type,space_id,detail'
{ '1 candidate' => candidates, '2 foreign scope' => foreign }.each do |what, rows|
  rows.each { |row| puts [what, *row].join(',') }
end

[['candidates', candidates], ['foreign scope', foreign]].each do |label, rows|
  warn "#{label}: #{rows.size} (#{rows.group_by(&:first).transform_values(&:size)})"
end
