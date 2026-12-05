# frozen_string_literal: true

require 'test_helper'

# Values written with the SHA1 key (Decidim's own, and the app before 2026-01-15) must stay readable next to the SHA256 ones we write.
class AttributeEncryptorOverrideTest < ActiveSupport::TestCase
  def encrypt_with(digest, value)
    key = ActiveSupport::KeyGenerator.new('attribute', hash_digest_class: digest)
                                     .generate_key(Rails.application.secret_key_base, ActiveSupport::MessageEncryptor.key_len)
    ActiveSupport::MessageEncryptor.new(key).encrypt_and_sign(value)
  end

  test 'reads SHA256 and SHA1 values and writes SHA256' do
    assert_equal 'old', Decidim::AttributeEncryptor.decrypt(encrypt_with(OpenSSL::Digest::SHA1, 'old'))
    assert_equal 'new', Decidim::AttributeEncryptor.decrypt(encrypt_with(OpenSSL::Digest::SHA256, 'new'))
    assert_equal 'written', Decidim::AttributeEncryptor.decrypt(Decidim::AttributeEncryptor.encrypt('written'))
    assert_raises(ActiveSupport::MessageEncryptor::InvalidMessage) do
      Decidim::AttributeEncryptor.cryptor.decrypt_and_verify(encrypt_with(OpenSSL::Digest::SHA1, 'x'))
    end
  end

  test 'a value that opens with neither key still raises' do
    assert_raises(ActiveSupport::MessageEncryptor::InvalidMessage) { Decidim::AttributeEncryptor.decrypt('a--b--c') }
  end
end
