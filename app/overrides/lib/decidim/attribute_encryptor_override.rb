# frozen_string_literal: true

# Decidim 0.31 derives the key for encrypted attributes (SMTP password, omniauth secrets, authorization metadata, initiative
# signatures) with SHA1. This app moved to `load_defaults 7.0` on 2026-01-15, so what the 0.29 app wrote since then is SHA256 (PROD: all
# four SMTP passwords; without this every mail would fail with InvalidMessage), older values are SHA1 (PROD: 21 authorization
# values from 2021 to 2024), see decidim.swiss#228. Like the digest pin in config/application.rb we write SHA256 and read SHA256 first,
# then SHA1. Nothing is re-encrypted; old SHA1 values stay readable.
Decidim::AttributeEncryptor.singleton_class.prepend(
  Module.new do
    def cryptor
      @cryptor ||= build_cryptor(OpenSSL::Digest::SHA256)
    end

    def decrypt(string_encrypted)
      super
    rescue ActiveSupport::MessageEncryptor::InvalidMessage
      sha1_cryptor.decrypt_and_verify(string_encrypted)
    end

    private

    def sha1_cryptor
      @sha1_cryptor ||= build_cryptor(OpenSSL::Digest::SHA1)
    end

    def build_cryptor(digest)
      key = ActiveSupport::KeyGenerator.new('attribute', hash_digest_class: digest)
                                       .generate_key(Rails.application.secret_key_base, ActiveSupport::MessageEncryptor.key_len)
      ActiveSupport::MessageEncryptor.new(key)
    end
  end
)
