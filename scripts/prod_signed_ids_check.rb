# frozen_string_literal: true

# PROD pre-upgrade check, read-only (decidim.swiss#228): the ActiveStorage signed ids inside texts (images and files of processes, pages,
# blog posts, ...) and the key/digest pair each one was signed with. The 0.31 app verifies SHA256/SHA256 and rotates SHA256 key + SHA1
# digest (0.29 app since load_defaults 7.0) and SHA1 key + SHA1 digest (before); see config/initializers/message_verifiers_rotates.rb.
# `none` = signed with another secret_key_base (pasted content): no configuration can verify these.
#
#   oc exec -i -c rails "$(oc get pods -l app=rails -o name | head -1 | cut -d/ -f2)" -- bundle exec rails runner - \
#     < scripts/prod_signed_ids_check.rb > /tmp/prod_signed_ids_check.csv
require 'csv'

conn = ActiveRecord::Base.connection
secret = Rails.application.secret_key_base
serializer = defined?(ActiveSupport::Messages::SerializerWithFallback) ? ActiveSupport::Messages::SerializerWithFallback[:json_allow_marshal] : Marshal
# Rails 7.0 (PROD today) has no url_safe option, its messages are standard base64 anyway
options = { serializer: }
options[:url_safe] = false if Gem::Version.new(ActiveSupport::VERSION::STRING) >= Gem::Version.new('7.1')
combos = {}
%w[SHA1 SHA256].each do |key_digest|
  key = ActiveSupport::KeyGenerator.new(secret, iterations: 1000, hash_digest_class: OpenSSL::Digest.const_get(key_digest))
                                   .generate_key('ActiveStorage')
  %w[SHA1 SHA256].each do |digest|
    combos["key #{key_digest} / digest #{digest}"] = ActiveSupport::MessageVerifier.new(key, digest:, **options)
  end
end

stats = Hash.new(0)
columns = conn.select_rows(<<~SQL.squish)
  SELECT table_name, column_name FROM information_schema.columns
  WHERE table_schema = 'public' AND data_type IN ('text', 'jsonb', 'character varying') AND table_name LIKE 'decidim_%' AND table_name NOT LIKE '%versions%'
SQL
columns.each do |table, column|
  conn.select_values("SELECT #{column}::text FROM #{table} WHERE #{column}::text LIKE '%active_storage/blobs/%'").each do |text|
    text.scan(%r{active_storage/blobs/(?:redirect|proxy)/([A-Za-z0-9_=%-]+--[a-f0-9]+)}) do |(signed_id)|
      signed_id = CGI.unescape(signed_id)
      match = combos.find { |_, verifier| verifier.verified(signed_id, purpose: :blob_id) }&.first
      stats[["#{table}.#{column}", match || 'none']] += 1
    end
  end
end

puts CSV.generate_line(%w[column signed_with count])
stats.sort.each { |(column, with), count| puts CSV.generate_line([column, with, count]) }
warn stats.group_by { |(_, with), _| with }.map { |with, rows| "#{with}: #{rows.sum { _2 }}" }.join(', ')
