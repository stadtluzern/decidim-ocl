# frozen_string_literal: true

# Decidim 0.31 derives the key for encrypted attributes (SMTP password, omniauth secrets, authorization metadata, initiative
# signatures) with SHA1. This app switched to `load_defaults 7.0` on 2026-01-15 without pinning SHA1, so everything written since then
# by the 0.29 app is SHA256, older values are SHA1 (decidim.swiss#228; on INT the SMTP passwords were SHA256 and every mail failed with
# InvalidMessage). Reads try SHA1 and fall back to the SHA256 key, writes stay SHA1.
Decidim::AttributeEncryptor.singleton_class.prepend(
  Module.new do
    def decrypt(string_encrypted)
      super
    rescue ActiveSupport::MessageEncryptor::InvalidMessage
      legacy_cryptor.decrypt_and_verify(string_encrypted)
    end

    private

    def legacy_cryptor
      @legacy_cryptor ||= begin
        key = ActiveSupport::KeyGenerator.new('attribute', hash_digest_class: OpenSSL::Digest::SHA256)
                                         .generate_key(Rails.application.secret_key_base, ActiveSupport::MessageEncryptor.key_len)
        ActiveSupport::MessageEncryptor.new(key)
      end
    end
  end
)
