# frozen_string_literal: true

# One-time data fix for the 0.29.7 -> 0.31.9 upgrade (decidim.swiss#228): the "call to action" link of the home page.
#
# 0.29 kept it in the organization (cta_button_path); the 0.31 migration copies it into the settings of the hero content block as it is
# (`cta_button_path_<locale>`). ImpulsKöniz has `users/sign_in` without a leading slash, which only works on the home page (a relative link
# resolves against the current path). This puts a `/` in front of every relative path of a hero block; absolute paths, full URLs,
# anchors, mailto: and tel: stay as they are. Running it again changes nothing.
#
# Run after the migrations. Dry run by default (prints what would change), APPLY=1 writes.
#
#   N=pitc-decidim-stlu-int; P=$(oc -n $N get pods -l app=rails -o name | cut -d/ -f2 | head -1)
#   oc -n $N exec -i -c rails $P -- bundle exec rails runner - < scripts/fix_hero_cta_paths.rb
#   oc -n $N exec -i -c rails $P -- env APPLY=1 bundle exec rails runner - < scripts/fix_hero_cta_paths.rb
apply = ENV['APPLY'] == '1'
fixed = 0

Decidim::ContentBlock.where(manifest_name: 'hero').find_each do |block|
  settings = (block[:settings] || {}).dup
  changes = settings.filter_map do |key, value|
    next unless key.start_with?('cta_button_path_') && value.is_a?(String)
    next if value.blank? || value.match?(%r{\A(/|https?://|mailto:|tel:|#)})

    settings[key] = "/#{value}"
    "#{key}: #{value.inspect} -> #{settings[key].inspect}"
  end
  next if changes.empty?

  fixed += 1
  puts "#{block.organization.host} (content block #{block.id}, #{block.scope_name}): #{changes.join(', ')}"
  block.update_columns(settings:) if apply # rubocop:disable Rails/SkipsModelValidations
end
puts "#{apply ? 'APPLIED' : 'DRY RUN, nothing written'}: #{fixed} hero block(s) with a relative link"
