# frozen_string_literal: true

# The participatory documents module asks the admin role helper in `preview_mode?` for every logged-in user as soon as the document
# is not published. `user_role_config` calls `role_name.to_sym` with the nil role of a user who is neither admin nor has a role in
# the space, so every logged-in participant got a 500 on such a component (found by the DEV crawl, decidim.swiss#228; the same code
# is in Decidim 0.29.7, so PROD has it too). Only admins and users with a role in the space can preview, everybody else sees what
# the public sees.
Decidim::ParticipatoryDocuments::DocumentsHelper.module_eval do
  def preview_mode?
    return false if document.published?
    return false if current_user.blank?
    return false unless current_user.admin? || current_participatory_space.user_roles.exists?(user: current_user)

    current_component.manifest.admin_engine && user_role_config.component_is_accessible?(current_component.manifest_name)
  end
end
