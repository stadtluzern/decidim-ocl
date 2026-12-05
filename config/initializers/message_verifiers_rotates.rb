Rails.application.config.after_initialize do |app|
  # Signed ids are verified with the primary key (SHA256 key, SHA256 digest) first, then with the keys the older app versions used:
  #   - 0.29 app since load_defaults 7.0 (2026-01-15): SHA256 key, SHA1 message digest
  #   - before that:                                    SHA1 key, SHA1 message digest
  # Checked on INT: 83 of 109 signed ids in the texts verify with this chain, 71 with the SHA1 pin the 0.31 upgrade had; the rest were
  # signed with another secret_key_base.
  key_generators = [OpenSSL::Digest::SHA256, OpenSSL::Digest::SHA1].map do |digest|
    ActiveSupport::KeyGenerator.new(app.secret_key_base, iterations: 1000, hash_digest_class: digest)
  end

  # In theory all the verifiers but ActiveStorage can be removed from the list in a few months from now on.
  # Note: ActiveStorage is used by trix to create permanent signed ids for the attached images of the blog posts.
  verifiers = ["ActiveStorage"]

  verifiers.each do |verifier|
    key_generators.each do |key_generator|
      app.message_verifier(verifier).rotate(key_generator.generate_key(verifier), digest: "SHA1")
    end
  end
end
