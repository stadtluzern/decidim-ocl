# frozen_string_literal: true

require 'test_helper'
require 'factory_bot_rails'
require 'decidim/core/test/factories'

# A mailer action that skips `mail(...)` must stay a NullMail: Decidim's after_actions (set_smtp, set_from) call `mail`
# and would otherwise turn it into an empty message that SMTP rejects (digest mails of deleted comments, #228).
class ApplicationMailerOverrideTest < ActiveSupport::TestCase
  include FactoryBot::Syntax::Methods

  class SkippingMailer < Decidim::ApplicationMailer
    def skip(organization)
      @organization = organization
    end

    def send_it(organization)
      @organization = organization
      mail(to: 'a@example.org', subject: 'x', body: 'x')
    end
  end

  def organization(**attrs)
    create(:organization, available_locales: %w[de], default_locale: 'de', **attrs)
  end

  def smtp_settings
    { 'address' => 'smtp.example.org', 'port' => 25, 'encrypted_password' => Decidim::AttributeEncryptor.encrypt('x') }
  end

  def test_skipped_mail_stays_null_mail
    [{}, { smtp_settings: smtp_settings }].each do |attrs|
      organization = organization(**attrs)

      assert_kind_of ActionMailer::Base::NullMail, SkippingMailer.skip(organization).message
    end
  end

  def test_sent_mail_gets_sender
    organization = organization(smtp_settings: smtp_settings)
    message = SkippingMailer.send_it(organization).message

    assert_equal ['a@example.org'], message.to
    assert_predicate message.from.first, :present?
  end
end
