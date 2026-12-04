# frozen_string_literal: true

# 0.31.8 permission matrix (planning §5.6), requests through Rails in-process. INT only: needs a throwaway participant.
#
#   HOST=test.dialogluzern.ch USER_EMAIL=burkhalter+smoke-dialog@puzzle.ch ADMIN_EMAIL=burkhalter@puzzle.ch \
#     bundle exec rails runner scripts/permission_matrix_int.rb
#
# Per sampled space (all private ones, PUBLIC_N public and UNPUB_N unpublished ones per kind) and per role (participant, private member,
# space admin, collaborator, org admin) it GETs the space page, one published component per manifest and the admin components page.
# Roles are created in a transaction that is rolled back, so only the throwaway user stays. Nothing is written otherwise (GET only).
require 'warden/test/helpers'
include Warden::Test::Helpers # rubocop:disable Style/MixinUsage

Warden.test_mode!

org = Decidim::Organization.find_by!(host: ENV.fetch('HOST'))
user = Decidim::User.find_by!(organization: org, email: ENV.fetch('USER_EMAIL'))
admin = Decidim::User.find_by!(organization: org, email: ENV.fetch('ADMIN_EMAIL'))
raise 'throwaway user must be a plain participant' if user.admin? || user.roles.any?

public_n = ENV.fetch('PUBLIC_N', '4').to_i
unpub_n = ENV.fetch('UNPUB_N', '2').to_i

spaces = [Decidim::ParticipatoryProcess, Decidim::Assembly].flat_map do |klass|
  all = klass.where(organization: org).order(:id).to_a
  private_ones = all.select(&:private_space)
  pub = all.reject(&:private_space).select(&:published?).first(public_n)
  unpub = all.reject(&:private_space).reject(&:published?).first(unpub_n)
  (private_ones + pub + unpub).uniq
end

def admin_path(space)
  base = space.is_a?(Decidim::Assembly) ? 'assemblies' : 'participatory_processes'
  "/admin/#{base}/#{space.slug}/components"
end

def role_for(space, user, role)
  case space
  when Decidim::Assembly then Decidim::AssemblyUserRole.create!(user:, assembly: space, role:)
  else Decidim::ParticipatoryProcessUserRole.create!(user:, participatory_process: space, role:)
  end
end

Rails.application.env_config['action_dispatch.show_exceptions'] = :none

def fetch(host, who, paths)
  s = ActionDispatch::Integration::Session.new(Rails.application)
  s.host!(host)
  s.https!
  login_as(who, scope: :user) if who
  paths.to_h do |label, path|
    s.get(path)
    [label, "#{s.response.status}#{"->#{URI(s.response.headers['Location'].to_s).path}" if s.response.status.between?(300, 399)}"]
  rescue ActionController::RoutingError
    [label, '404'] # admin routes do not exist for non-admins (404 once show_exceptions is off)
  rescue StandardError => e
    [label, "EXC:#{e.class.name.demodulize}"]
  end
rescue StandardError => e
  { error: "#{e.class}: #{e.message[0, 80]}" }
end

anomalies = []
spaces.each do |space|
  kind = space.is_a?(Decidim::Assembly) ? 'assembly' : 'process'
  flags = [space.published? ? 'pub' : 'UNPUB', space.private_space ? 'PRIVATE' : 'public', space.respond_to?(:is_transparent) && space.is_transparent ? 'transparent' : nil].compact.join(',')
  comps = space.components.published.group_by(&:manifest_name).transform_values(&:first)
  paths = { 'space' => Decidim::ResourceLocatorPresenter.new(space).path }
  comps.each { |name, c| paths[name] = Decidim::EngineRouter.main_proxy(c).root_path }
  paths['ADMIN'] = admin_path(space)
  puts "== #{kind} #{space.id} #{space.slug} [#{flags}] urls=#{paths.size}"

  results = {}
  results['org admin'] = fetch(org.host, admin, paths)
  results['participant'] = fetch(org.host, user, paths)
  [['member', nil], ['space admin', 'admin'], ['collaborator', 'collaborator']].each do |name, role|
    next if name == 'member' && !space.private_space

    ActiveRecord::Base.transaction do
      Decidim::ParticipatorySpacePrivateUser.create!(user:, privatable_to: space) if name == 'member'
      role_for(space, user, role) if role
      user.update_columns(admin_terms_accepted_at: Time.current) if role # rubocop:disable Rails/SkipsModelValidations
      results[name] = fetch(org.host, Decidim::User.find(user.id), paths)
      raise ActiveRecord::Rollback
    end
  end

  results.each do |role, res|
    puts format('   %-12s %s', role, res.map { |k, v| "#{k}=#{v}" }.join(' '))
    res.each { |k, v| anomalies << "#{kind} #{space.id} #{role} #{k}=#{v} [5xx/error]" if v.to_s.start_with?('5') || v.to_s.start_with?('EXC') || k == :error }
  end

  baseline = results['org admin']
  accessible = space.published? && !space.private_space
  results['participant'].each do |k, v|
    next if k == :error

    anomalies << "#{kind} #{space.id} participant #{k}=#{v} but org admin #{baseline[k]} (public published space)" if accessible && k != 'ADMIN' && v != baseline[k] && v.start_with?('200') == false
    anomalies << "#{kind} #{space.id} participant #{k}=#{v}: should not load (#{flags})" if k != 'space' && v.start_with?('200') && (!accessible || k == 'ADMIN')
  end
  %w[member].each do |r|
    next unless results[r]

    results[r].each { |k, v| anomalies << "#{kind} #{space.id} #{r} #{k}=#{v}: member should load (#{flags})" if space.published? && k != 'ADMIN' && !v.start_with?('200') && baseline[k].to_s.start_with?('200') }
  end
  ['space admin', 'collaborator'].each do |r|
    results[r].each { |k, v| anomalies << "#{kind} #{space.id} #{r} #{k}=#{v}: should load (#{flags})" if !v.start_with?('200') && baseline[k].to_s.start_with?('200') && !(r == 'collaborator' && k == 'ADMIN') }
  end
end

puts "\nANOMALIES (#{anomalies.size}):"
puts anomalies
