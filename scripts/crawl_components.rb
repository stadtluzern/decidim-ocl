# frozen_string_literal: true

# Read-only crawl (GET only, in-process through Rails): opens the public page of every published component of every published
# space of one tenant as a plain participant (or as any user, see USER_EMAIL) and lists everything that is not 200/302, plus
# exceptions with class and message. Finds pages that answer 500 because a record is missing or a setting is odd (decidim.swiss#228:
# a pages component without its page, a documents component without a document). Search is checked with and without a term.
# Pages that show "translation missing: <key>" are listed too (a Decidim key without a translation in the tenant's language).
#
#   HOST=<tenant host> USER_EMAIL=<throwaway participant> bundle exec rails runner scripts/crawl_components.rb
#
# DEV/INT only with a throwaway user. On PROD use an existing account that is allowed to log in; GET requests change nothing
# except the sign-in tracking fields of that user (which also enqueues one FindAndUpdateDescendantsJob per login).
require 'warden/test/helpers'
include Warden::Test::Helpers # rubocop:disable Style/MixinUsage

Warden.test_mode!
Rails.application.env_config['action_dispatch.show_exceptions'] = :none

org = Decidim::Organization.find_by!(host: ENV.fetch('HOST'))
user = Decidim::User.find_by!(organization: org, email: ENV.fetch('USER_EMAIL'))
only_manifest = ENV.fetch('MANIFEST', nil)

spaces = [Decidim::ParticipatoryProcess, Decidim::Assembly, Decidim::Conference].flat_map do |klass|
  klass.where(organization: org).select(&:published?)
end

paths = spaces.flat_map do |space|
  base = { label: "#{space.class.name.demodulize} #{space.id} #{space.slug}", manifest: 'space', path: Decidim::ResourceLocatorPresenter.new(space).path }
  comps = space.components.published.map do |c|
    { label: "#{space.class.name.demodulize} #{space.id} #{space.slug} / #{c.manifest_name} #{c.id}", manifest: c.manifest_name,
      path: Decidim::EngineRouter.main_proxy(c).root_path }
  end
  [base] + comps
end
paths += %w[/search /search?term=lorem /search?term=test /].map { |p| { label: "tenant #{p}", manifest: 'tenant', path: p } }
paths.select! { [only_manifest, 'tenant'].include?(_1[:manifest]) } if only_manifest

session = ActionDispatch::Integration::Session.new(Rails.application)
session.host!(org.host)
session.https!
login_as(user, scope: :user)

bad = []
statuses = Hash.new(0)
paths.each_with_index do |entry, i|
  started = Time.current
  begin
    session.get(entry[:path])
    status = session.response.status
    detail = status.between?(300, 399) ? "->#{URI(session.response.headers['Location'].to_s).path}" : ''
  rescue StandardError => e
    status = 'EXC'
    frames = e.backtrace.to_a.grep(%r{decidim|/app-src/app}).reject { _1.include?('action_dispatch') }.first(3).map { _1.sub(%r{.*/(decidim-[^/]+|app-src)/}, '\\1/')[0, 150] }
    detail = "#{e.class}: #{e.message.to_s.lines.first.to_s.strip[0, 140]} @ #{frames.join(' | ')}"
  end
  seconds = Time.current - started
  statuses[status] += 1
  bad << "#{entry[:label]} #{entry[:path]} -> #{status} #{detail}" unless [200].include?(status) || (status.is_a?(Integer) && status.between?(300, 399))
  bad << "#{entry[:label]} #{entry[:path]} -> slow #{seconds.round(1)}s" if seconds > 8
  missing = status.is_a?(Integer) ? session.response.body.scan(/translation missing: [\w.]+/).uniq : []
  bad << "#{entry[:label]} #{entry[:path]} -> #{missing.first(3).join(', ')}" if missing.any?
  puts "  #{i + 1}/#{paths.size}" if ((i + 1) % 100).zero?
end

puts "#{org.host}: #{paths.size} pages as #{user.email}, #{statuses.sort_by(&:to_s).map { |s, n| "#{s}=#{n}" }.join(' ')}"
puts bad.empty? ? 'ALL OK' : "PROBLEMS (#{bad.size}):"
puts bad
