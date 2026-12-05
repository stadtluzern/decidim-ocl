# frozen_string_literal: true

# 0.31.8 SMS verification cases (planning §5.6), INT only. No real SMS: the gateway is replaced by a stub in this process,
# everything runs in a transaction that is rolled back (the throwaway user keeps no authorization).
#
#   HOST=test.deinklima.ch USER_EMAIL=burkhalter+smoke-deinklima@puzzle.ch bundle exec rails runner scripts/sms_cases_int.rb
require 'warden/test/helpers'
include Warden::Test::Helpers # rubocop:disable Style/MixinUsage

Warden.test_mode!
ActionController::Base.allow_forgery_protection = false
Rails.application.env_config['action_dispatch.show_exceptions'] = :none

# Replaces the real gateway (DecidimOCL::Verifications::Sms::AspsmsGateway) for this process only.
class FakeSmsGateway
  def initialize(*); end

  def deliver_code = true # rubocop:disable Naming/PredicateMethod -- Decidim's gateway interface
end

org = Decidim::Organization.find_by!(host: ENV.fetch('HOST'))
user = Decidim::User.find_by!(organization: org, email: ENV.fetch('USER_EMAIL'))
raise 'sms is not an available authorization here' unless org.available_authorizations.include?('sms')
raise 'throwaway user must be a plain participant' if user.admin? || user.roles.any?

real_gateway = Decidim.sms_gateway_service
Decidim.sms_gateway_service = 'FakeSmsGateway'
max = Decidim.verification_max_failed_attempts
puts "#{org.host}: max_failed_attempts=#{max} unlock_in=#{Decidim.verification_unlock_in.inspect} expiry=#{Decidim.verification_code_expiry_minutes}min " \
     "gateway before=#{real_gateway} (stubbed), locales=#{org.available_locales.inspect}"

base = '/sms/authorizations'
session = lambda do
  s = ActionDispatch::Integration::Session.new(Rails.application)
  s.host!(org.host)
  s.https!
  login_as(Decidim::User.find(user.id), scope: :user)
  s
end
auth = -> { Decidim::Authorization.find_by(decidim_user_id: user.id, name: 'sms') }
step = lambda do |label, s|
  alert = s.flash.to_h['alert'] || s.flash.to_h['notice'] || s.response.body[/<[^>]*callout[^>]*>\s*(?:<[^>]*>\s*)*([^<]{5,160})/, 1]
  puts format('   %-34s -> %s %s | failed_attempts=%s locked=%s | %s', label, s.response.status,
              s.response.status.between?(300, 399) ? URI(s.response.headers['Location'].to_s).path : '', auth.call&.failed_attempts.inspect,
              auth.call&.locked_at.present?, alert.to_s.strip[0, 110])
end

ActiveRecord::Base.transaction do
  puts '-- A: request a code, then five wrong codes, then the right code while locked'
  s = session.call
  s.post(base, params: { mobile_phone: { mobile_phone_number: '+41791234567' } })
  step.call('request code (create)', s)
  code = auth.call.verification_metadata['verification_code']
  (1..max).each do |i|
    s.put(base, params: { confirmation: { verification_code: format('%06d', (code.to_i + i) % 1_000_000) } })
    step.call("wrong code ##{i}", s)
  end
  s.put(base, params: { confirmation: { verification_code: code } })
  step.call('RIGHT code while locked', s)
  puts "   locked body has locked text: #{s.response.body.include?('Zu viele fehlgeschlagene')}"

  puts '-- B: lock runs out (unlock_in passed), right code works'
  auth.call.update_columns(locked_at: (Decidim.verification_unlock_in + 1.minute).ago) # rubocop:disable Rails/SkipsModelValidations
  s = session.call
  s.put(base, params: { confirmation: { verification_code: code } })
  step.call('right code after lock expired', s)
  puts "   granted=#{auth.call.granted?}"

  puts '-- C: code older than the expiry'
  auth.call.destroy!
  s = session.call
  s.post(base, params: { mobile_phone: { mobile_phone_number: '+41791234567' } })
  code = auth.call.verification_metadata['verification_code']
  meta = auth.call.verification_metadata.merge('code_sent_at' => (Decidim.verification_code_expiry_minutes + 1).minutes.ago.iso8601)
  auth.call.update_columns(verification_metadata: meta) # rubocop:disable Rails/SkipsModelValidations
  s.put(base, params: { confirmation: { verification_code: code } })
  step.call('right code, sent 11 min ago', s)
  puts "   metadata cleared=#{auth.call.verification_metadata.blank?}"

  puts '-- D: texts per locale (key lookups, no fallback)'
  %w[update.locked update.expired].each do |k|
    %i[de it fr en].each do |l|
      t = I18n.backend.backends.find { _1.is_a?(I18n::Backend::Simple) }.send(:lookup, l, "decidim.verifications.sms.authorizations.#{k}")
      puts format('   %-15s %-3s %s', k, l, t ? t[0, 90] : '-- MISSING (falls back to de) --')
    end
  end
  raise ActiveRecord::Rollback
end
Decidim.sms_gateway_service = real_gateway
puts "authorizations left for the user: #{Decidim::Authorization.where(decidim_user_id: user.id).count}"
