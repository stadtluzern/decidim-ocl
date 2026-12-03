# frozen_string_literal: true

require 'decidim/maintenance' # only the taxonomy rake tasks load it; without it the app fails to boot

# Taxonomy import (decidim:taxonomies:make_plan, 0.31): the scope filter of a component looks scopes up across all tenants.
# 1. A component with scopes enabled whose scope is set neither on the component nor on its space gets a filter over `all`
#    scopes, which are the scopes of every tenant, not of the one being planned (INT: 18 foreign scopes in dialogluzern
#    "~ Bereiche", also in the component's public filter).
# 2. A component or space whose scope_id points to a scope of another tenant (data inconsistency, INT: 3 components in
#    impulskoeniz) makes the import create that foreign scope as a taxonomy.
# Use the scopes of the organization everywhere, like the other methods of the model (all_in_org); a foreign scope counts
# as no scope. Found on INT (#228). Still unfixed in v0.31.9, openpoke 567b232 and develop (2026-12-03). Remove after the
# PROD taxonomy import (only make_plan uses it) or when the MD5 check in test/lib/decidim_overrides_test.rb reports an
# upstream change.
Decidim::Maintenance::ImportModels::Scope.class_eval do
  def self.filter_item_for_component(component, space) # rubocop:disable Metrics/CyclomaticComplexity
    return unless component.settings.respond_to?(:taxonomy_filters)

    scopes_enabled = component.attributes.dig('settings', 'global', 'scopes_enabled')
    scope_id = component.attributes.dig('settings', 'global', 'scope_id')
    return unless scopes_enabled
    return unless space.respond_to?(:scopes_enabled) && space.respond_to?(:decidim_scope_id) && space.scopes_enabled?

    scope = all_in_org.find_by(id: scope_id) || (space.scopes_enabled? && all_in_org.find_by(id: space.decidim_scope_id))
    list = scope ? [scope] + scope.all_children : all_in_org

    {
      name: root_taxonomy_name,
      internal_name: "#{root_taxonomy_name}: #{component.name[I18n.locale.to_s]}",
      items: list.map(&:all_names),
      components: [component.to_global_id.to_s]
    }
  end
end
