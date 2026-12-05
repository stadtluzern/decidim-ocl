# frozen_string_literal: true

require 'test_helper'

# Values written with the SHA256 key (0.29 app since load_defaults 7.0) must stay readable next to the SHA1 ones Decidim 0.31 writes.
class AttributeEncryptorOverrideTest < ActiveSupport::TestCase
  def encrypt_with(digest, value)
    key = ActiveSupport::KeyGenerator.new('attribute', hash_digest_class: digest)
                                     .generate_key(Rails.application.secret_key_base, ActiveSupport::MessageEncryptor.key_len)
    ActiveSupport::MessageEncryptor.new(key).encrypt_and_sign(value)
  end

  test 'reads SHA1 and SHA256 values and writes SHA1' do
    assert_equal 'old', Decidim::AttributeEncryptor.decrypt(encrypt_with(OpenSSL::Digest::SHA1, 'old'))
    assert_equal 'new', Decidim::AttributeEncryptor.decrypt(encrypt_with(OpenSSL::Digest::SHA256, 'new'))
    assert_equal 'written', Decidim::AttributeEncryptor.cryptor.decrypt_and_verify(Decidim::AttributeEncryptor.encrypt('written'))
  end

  test 'a value that opens with neither key still raises' do
    assert_raises(ActiveSupport::MessageEncryptor::InvalidMessage) { Decidim::AttributeEncryptor.decrypt('a--b--c') }
  end
end
