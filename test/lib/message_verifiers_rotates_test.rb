# frozen_string_literal: true

require 'test_helper'

# Permanent ActiveStorage signed ids in texts written with the digests of older app versions must keep verifying.
class MessageVerifiersRotatesTest < ActiveSupport::TestCase
  { 'SHA256 key (0.29 app since 2026-01-15)' => OpenSSL::Digest::SHA256, 'SHA1 key (before)' => OpenSSL::Digest::SHA1 }.each do |name, key_digest|
    test "ActiveStorage verifies a signed id from the #{name}, message digest SHA1" do
      key = ActiveSupport::KeyGenerator.new(Rails.application.secret_key_base, iterations: 1000, hash_digest_class: key_digest).generate_key('ActiveStorage')
      signed_id = ActiveSupport::MessageVerifier.new(key, digest: 'SHA1', serializer: Marshal, url_safe: false).generate(7, purpose: :blob_id)

      assert_equal 7, ActiveStorage.verifier.verified(signed_id, purpose: :blob_id)
    end
  end
end
