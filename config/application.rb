# frozen_string_literal: true

require_relative 'boot'
require 'decidim/rails'
require 'action_cable/engine'

# Require the gems listed in Gemfile, including any gems
# you've limited to :test, :development, or :production.
Bundler.require(*Rails.groups)

module DecidimOCL
  class Application < Rails::Application
    # Initialize configuration defaults for originally generated Rails version.
    config.load_defaults 7.2

    # Pin the digests instead of relying on load_defaults: SHA256 for key derivation (cookies, signed ids, Devise tokens) and signatures.
    # Decidim 0.31 encrypts attributes with its own key, see app/overrides/lib/decidim/attribute_encryptor_override.rb. Signed ids written
    # with the older digests stay valid through the rotations in config/initializers/message_verifiers_rotates.rb.
    config.active_support.hash_digest_class = OpenSSL::Digest::SHA256
    config.active_support.key_generator_hash_digest_class = OpenSSL::Digest::SHA256

    # Settings in config/environments/* take precedence over those specified here.
    # Application configuration can go into files in config/initializers
    # -- all .rb files in that directory are automatically loaded after loading
    # the framework and any gems in your application.

    config.autoloader = :zeitwerk

    # This option silences the logging of Redirector related SQL queries in your log file
    # config.redirector.silence_sql_logs = true
  end
end
