# frozen_string_literal: true

# Read-only (SELECT only). Components whose public page answers 500 because a record they need is missing (found on INT, #228):
#   - pages: no Decidim::Pages::Page row -> decidim-pages show.html.erb calls `page.title` on nil
#   - participatory_documents: no Document row -> our documents_controller_override called `document.box_color` on nil (fixed in the override)
# Run on PROD before the upgrade (rails runner scripts/prod_missing_component_data.rb) and hand the list to the tenants:
# the pages ones stay broken after the upgrade until a page is created in admin (or the component is unpublished/deleted).
Decidim::Organization.order(:id).each do |org|
  spaces = [Decidim::ParticipatoryProcess, Decidim::Assembly, Decidim::Conference, Decidim::Initiative].select(&:table_exists?).flat_map do |klass|
    klass.where(decidim_organization_id: org.id).to_a
  end
  space_keys = spaces.map { |s| [s.class.name, s.id] }.to_set
  rows = []

  Decidim::Component.where(manifest_name: 'pages').find_each do |c|
    next unless space_keys.include?([c.participatory_space_type, c.participatory_space_id])
    next if Decidim::Pages::Page.exists?(decidim_component_id: c.id)

    rows << ['pages', c]
  end
  Decidim::Component.where(manifest_name: 'participatory_documents').find_each do |c|
    next unless space_keys.include?([c.participatory_space_type, c.participatory_space_id])
    next if Decidim::ParticipatoryDocuments::Document.exists?(decidim_component_id: c.id)

    rows << ['participatory_documents', c]
  end

  puts "== #{org.host}: #{rows.size} component(s) without their record"
  rows.each do |manifest, c|
    space = c.participatory_space
    state = [c.published? ? 'published' : 'unpublished', space.try(:published?) == false ? 'space unpublished' : nil].compact.join(', ')
    path = begin
      Decidim::EngineRouter.main_proxy(c).root_path
    rescue StandardError
      '?'
    end
    puts format('   %-24s component %-5s %-32s %s (%s)', manifest, c.id, "#{c.participatory_space_type.demodulize}/#{space.try(:slug) || space.id}", path, state)
  end
end
