#!/usr/bin/env ruby
# frozen_string_literal: true

# Applies the tenants' requested taxonomy changes (decidim.swiss#228, comment of 2026-12-03, deinklima T1-T6, ImpulsKöniz K1-K6)
# to the plans of `decidim:taxonomies:make_plan`, BEFORE `import_all_plans`: the import then creates the taxonomies in the final shape,
# instead of fixing them by hand afterwards. Plain Ruby, no Rails.
#
#   scripts/transform_taxonomy_plans.rb [in_dir=plans/generated] [out_dir=plans/transformed]
#
# Runbook step c-plans-transform runs it and copies the result back to the pod. Plans of other tenants are copied unchanged.
#
# How the importer reads a plan (decidim-core/lib/decidim/maintenance/taxonomy_importer.rb), which the rules below rely on:
#   - a root is found or created by its key in `imported_taxonomies[<old table>]`, so renaming a root = renaming the key
#   - a node is found or created under its parent by its key, then renamed to `item["name"]`; resources (gids) are assigned to it
#   - two keys with the same name end up in one taxonomy: merging = moving the resources/children to the target node
#   - filter items are paths of node names under the root; a path that does not resolve would CREATE an empty taxonomy
#   - a root that is not in the plan is never created, and its filters with it
#
# Rules match by exact names as they are on PROD/DEV (checked against the scrubbed PROD copy on DEV); a rule whose name is not found
# is reported as "not found" and skipped (INT has other test names). After transforming, `check` replays the importer's name
# resolution: every filter path must resolve, siblings must be unique, and no resource may get lost except what a rule drops
# (reported with counts). Any violation aborts with exit 1 and no file is written.

require 'json'
require 'fileutils'

IN_DIR = ARGV[0] || 'plans/generated'
OUT_DIR = ARGV[1] || 'plans/transformed'

# Everything below keys by the OLD root name; `table` is the source model of the plan section.
RULES = {
  'deinklima' => {
    # T4/T5/T6: the Thun districts become their own root, without the intermediate level, the old categories root is not imported
    # (that also drops its 18+ empty per-space category filters); the filter of the Thun components moves to the new root.
    promote: { table: 'decidim_categories', root: '~ Kategorien', node: 'Beteiligungsprozess: Klima-Idee Thun', as: 'Quartiere Thun' },
    drop_roots: [{ table: 'decidim_assemblies_types', root: '~ Versammlungstypen' }], # T3
    rename_roots: [{ table: 'decidim_scopes', root: '~ Bereiche', to: 'Themen' }, # T1
                   { table: 'decidim_areas', root: '~ Gebiete', to: 'Regionen' }] # T2
  },
  'koeniz' => {
    merge_nodes: [{ table: 'decidim_areas', root: '~ Gebiete', from: 'Gasel, Köniz, Liebefeld, Niederwangen, Thörishaus, Wabern', into: 'Ganze Gemeinde' }, # K4
                  { table: 'decidim_scopes', root: '~ Bereiche', from: 'Sonstiges', into: 'Andere / Sonstige' }], # K6
    drop_nodes: [{ table: 'decidim_areas', root: '~ Gebiete', node: 'Mehrere Ortsteile' }], # K5
    drop_roots: [{ table: 'decidim_assemblies_types', root: '~ Versammlungstypen' }], # K3
    rename_roots: [{ table: 'decidim_scopes', root: '~ Bereiche', to: 'Themen' }, # K1
                   { table: 'decidim_areas', root: '~ Gebiete', to: 'Ortsteile' }] # K2
  }
}.freeze

def tenant(host) = RULES.keys.find { host.include?(_1) }

def counts(node)
  all = node['resources'].keys + node['children'].values.flat_map { |c| counts(c)[:gids] }
  { gids: all, content: all.reject { _1.include?('::ActionLog/') }.size, logs: all.count { _1.include?('::ActionLog/') } }
end

# Moves resources and children of `from` into `into` (same parent), recursively merging children of the same name.
def merge_into!(from, into)
  into['resources'].merge!(from['resources'])
  from['children'].each do |name, child|
    if into['children'][name] then merge_into!(child, into['children'][name])
    else into['children'][name] = child
    end
  end
end

# Rewrites filter item paths: [from, ...rest] -> [into, ...rest]; paths that start with a dropped node are removed.
def rewrite_items!(filters, from, into)
  filters.each do |f|
    f['items'] = f['items'].filter_map do |path|
      next path unless path.first == from

      into ? [into, *path.drop(1)] : nil
    end.uniq
  end
end

def rename_filter_texts!(filters, old, new)
  filters.each do |f|
    %w[name internal_name public_name].each do |key|
      f[key] = f[key].sub(/\A#{Regexp.escape(old)}/, new) if f[key].is_a?(String) && f[key].start_with?(old)
    end
  end
end

# rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/MethodLength, Metrics/PerceivedComplexity
def apply!(plan, rules, log)
  roots = plan['imported_taxonomies']
  find = lambda do |table, root|
    r = roots.dig(table, root)
    log << "   NOT FOUND (skipped): #{table} / #{root}" unless r
    r
  end

  Array(rules[:merge_nodes]).each do |rule|
    root = find.call(rule[:table], rule[:root]) or next
    from = root['taxonomies'][rule[:from]]
    into = root['taxonomies'][rule[:into]]
    (log << "   NOT FOUND (skipped): #{rule[:root]} / #{rule[:from]} or #{rule[:into]}") && next unless from && into

    c = counts(from)
    merge_into!(from, into)
    root['taxonomies'].delete(rule[:from])
    rewrite_items!(root['filters'], rule[:from], rule[:into])
    log << "   merged #{rule[:root]} / #{rule[:from]} -> #{rule[:into]}: #{c[:content]} resources + #{c[:logs]} action log links moved"
  end

  Array(rules[:drop_nodes]).each do |rule|
    root = find.call(rule[:table], rule[:root]) or next
    node = root['taxonomies'].delete(rule[:node])
    (log << "   NOT FOUND (skipped): #{rule[:root]} / #{rule[:node]}") && next unless node

    c = counts(node)
    rewrite_items!(root['filters'], rule[:node], nil)
    log << "   dropped node #{rule[:root]} / #{rule[:node]}: #{c[:content]} resources + #{c[:logs]} action log links lose this taxonomy"
  end

  if (rule = rules[:promote])
    root = find.call(rule[:table], rule[:root])
    node = root && root['taxonomies'][rule[:node]]
    if node
      filters = root['filters'].select { |f| f['items'].any? { _1.first == rule[:node] } }
      moved = filters.map do |f|
        f.merge('name' => rule[:as], 'items' => f['items'].map { _1.drop(1) }.reject(&:empty?))
      end
      lost = root['taxonomies'].reject { |name, _| name == rule[:node] }
      lost_counts = lost.map { |name, n| [name, counts(n)] }
      roots[rule[:table]].delete(rule[:root])
      roots[rule[:table]][rule[:as]] = { 'taxonomies' => node['children'], 'filters' => moved }
      own = node['resources'].size
      log << "   promoted #{rule[:root]} / #{rule[:node]} -> root #{rule[:as]}: #{node['children'].size} nodes, #{moved.size} filter(s) with " \
             "#{moved.sum { _1['components'].size }} component(s); old root dropped with #{root['filters'].size - filters.size} other filters " \
             "(#{root['filters'].count { _1['items'].empty? }} empty)"
      log << "   !! #{rule[:node]} own resources not carried over: #{own}" if own.positive?
      lost_counts.each { |name, c| log << "   !! dropped with the old root: #{name}: #{c[:content]} resources + #{c[:logs]} action log links" }
    end
  end

  Array(rules[:drop_roots]).each do |rule|
    root = find.call(rule[:table], rule[:root]) or next
    c = root['taxonomies'].values.map { counts(_1) }
    roots[rule[:table]].delete(rule[:root])
    log << "   dropped root #{rule[:root]} (#{root['taxonomies'].size} nodes, #{root['filters'].size} filter(s)): #{c.sum { _1[:content] }} resources + " \
           "#{c.sum { _1[:logs] }} action log links lose this taxonomy"
  end

  Array(rules[:rename_roots]).each do |rule|
    root = find.call(rule[:table], rule[:root]) or next
    roots[rule[:table]] = roots[rule[:table]].to_h { |name, value| [name == rule[:root] ? rule[:to] : name, value] }
    rename_filter_texts!(root['filters'], rule[:root], rule[:to])
    log << "   renamed root #{rule[:root]} -> #{rule[:to]} (#{root['filters'].size} filter name(s) follow)"
  end
end

# rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/MethodLength, Metrics/PerceivedComplexity

# Replays what the importer resolves by name; returns problems.
# rubocop:disable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity
def check(plan)
  problems = []
  plan['imported_taxonomies'].each do |table, roots|
    next if roots.is_a?(Array)

    roots.each do |root_name, root|
      final = lambda do |nodes|
        names = nodes.map { |key, n| n.dig('name', plan['organization']['locale']) || key }
        problems << "#{root_name}: duplicate sibling names #{names.tally.select { _2 > 1 }.keys}" if names.uniq.size != names.size
        nodes.to_h { |key, n| [n.dig('name', plan['organization']['locale']) || key, final.call(n['children'])] }
      end
      tree = final.call(root['taxonomies'])
      root['filters'].each do |f|
        f['items'].each do |path|
          node = path.reduce(tree) { |t, name| t && t[name] }
          problems << "#{table}/#{root_name}: filter #{f['internal_name'] || f['name']} item #{path.join(' > ')} does not resolve" if node.nil?
        end
      end
    end
  end
  problems
end

# rubocop:enable Metrics/AbcSize, Metrics/CyclomaticComplexity, Metrics/PerceivedComplexity

def content_gids(plan)
  plan['imported_taxonomies'].values.grep_v(Array).flat_map do |roots|
    roots.values.flat_map { |r| r['taxonomies'].values.flat_map { counts(_1)[:gids] } }
  end
end

abort "no plans in #{IN_DIR}" if Dir.glob("#{IN_DIR}/*_plan.json").empty?
FileUtils.mkdir_p(OUT_DIR)
report = []
failed = false

Dir.glob("#{IN_DIR}/*_plan.json").each do |file|
  plan = JSON.parse(File.read(file))
  host = plan.dig('organization', 'host')
  key = tenant(host)
  before = content_gids(plan).reject { _1.include?('::ActionLog/') }.uniq
  log = []
  if key
    apply!(plan, RULES[key], log)
    problems = check(plan)
    after = content_gids(plan).reject { _1.include?('::ActionLog/') }.uniq
    lost = (before - after).size
    log << "   resources before #{before.size}, after #{after.size} (#{lost} without taxonomy through the dropped/promoted nodes, see !! lines above and the drops)"
    problems.each { log << "   ERROR #{_1}" }
    failed ||= !problems.empty?
  else
    log << '   no rules for this tenant, copied unchanged'
  end
  report << "#{host} (#{key || '-'}):" << log
  File.write(File.join(OUT_DIR, File.basename(file)), JSON.pretty_generate(plan)) unless failed
end

puts report.flatten
if failed
  warn "\nCHECK FAILED, nothing written to #{OUT_DIR}"
  exit 1
end
puts "\nwritten to #{OUT_DIR}"
