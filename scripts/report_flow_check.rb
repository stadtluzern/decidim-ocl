# frozen_string_literal: true

# Walks the public "report a damage" flow (reporting_proposals / proposals: new -> create draft -> preview -> publish) as one user,
# in-process through Rails, inside a transaction that is rolled back: nothing stays in the database and no job is enqueued.
# DEV/INT only. Prints the status of every step, and the validation errors if a step is answered with a form.
#
#   HOST=<tenant host> USER_EMAIL=<participant> COMPONENT_PATH=/assemblies/schadenmelden/f/498 \
#     bundle exec rails runner scripts/report_flow_check.rb
require 'warden/test/helpers'
include Warden::Test::Helpers # rubocop:disable Style/MixinUsage

Warden.test_mode!
ActionController::Base.allow_forgery_protection = false
Rails.application.env_config['action_dispatch.show_exceptions'] = :none

org = Decidim::Organization.find_by!(host: ENV.fetch('HOST'))
user = Decidim::User.find_by!(organization: org, email: ENV.fetch('USER_EMAIL'))
base = ENV.fetch('COMPONENT_PATH').chomp('/')
address = { address: 'Stadthaus, Hirschengraben 17, 6003 Luzern', latitude: '47.0493781', longitude: '8.3044479' }

session = ActionDispatch::Integration::Session.new(Rails.application)
session.host!(org.host)
session.https!

describe = lambda do |label|
  location = session.response.status.between?(300, 399) ? " -> #{URI(session.response.headers['Location'].to_s).path}" : ''
  errors = session.response.body.scan(/class="form-error[^"]*"[^>]*>([^<]{3,80})</).flatten.uniq.first(4)
  flash = session.flash.to_h.values.first(2).map(&:to_s)
  puts format('   %-22s %s%s %s %s', label, session.response.status, location, flash.inspect, errors.empty? ? '' : "form errors: #{errors.inspect}")
end

ActiveRecord::Base.transaction do
  login_as(user, scope: :user)
  session.get("#{base}/proposals/new")
  describe.call('GET new')
  html = Nokogiri::HTML(session.response.body)
  form = html.at_css("form[action$='/proposals']") || html.css('form').find { _1['action'].to_s.end_with?('/proposals') }
  raise 'no proposal form on the page (no permission or creation disabled?)' unless form

  hidden = form.css('input[type=hidden]').to_h { [_1['name'], _1['value']] }.compact
  category = form.at_css("select[name='proposal[taxonomies][]'] option[value]:not([value=''])")&.[]('value')
  sleep 5 # invisible_captcha: a form posted faster than its threshold counts as spam
  params = hidden.merge('proposal[title]' => 'TEST Berichtsfluss Smoketest 2026-12-04', 'proposal[body]' => 'TESTMELDUNG: automatischer Test, bitte ignorieren.',
                        'proposal[has_no_attachments]' => '1', 'proposal[address]' => address[:address], 'proposal[latitude]' => address[:latitude],
                        'proposal[longitude]' => address[:longitude])
  params['proposal[taxonomies][]'] = category if category
  session.post("#{base}/proposals", params:)
  describe.call('POST create (draft)')
  # create -> compare (similar proposals) -> preview -> publish; each step may redirect to the next
  4.times do
    break unless session.response.status.between?(300, 399)

    session.get(URI(session.response.headers['Location'].to_s).path)
    describe.call("GET #{session.request.path.split('/').last}")
  end
  next_link = Nokogiri::HTML(session.response.body).css('a[href*="/preview"]').first&.[]('href')
  if next_link && !session.request.path.end_with?('/preview')
    session.get(URI(next_link).path)
    describe.call('GET preview (link)')
  end
  publish_form = Nokogiri::HTML(session.response.body).css('form').find { _1['action'].to_s.end_with?('/publish') }
  if publish_form
    session.post(publish_form['action'], params: publish_form.css('input[type=hidden]').to_h { [_1['name'], _1['value']] }.compact)
    describe.call('POST publish')
    session.get(URI(session.response.headers['Location'].to_s).path) if session.response.status.between?(300, 399)
    describe.call('GET published proposal')
  else
    puts '   no publish form on the last page'
  end
  raise ActiveRecord::Rollback
end
puts "rolled back; proposals with the test title left: #{Decidim::Proposals::Proposal.where("title->>'de' like 'TEST Berichtsfluss%'").count}"
