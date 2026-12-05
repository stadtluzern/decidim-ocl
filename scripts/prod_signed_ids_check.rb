# frozen_string_literal: true

# PROD pre-upgrade check, read-only (decidim.swiss#228): the ActiveStorage signed ids inside texts (images and files of processes, pages,
# blog posts, ...) and the key/digest pair each one was signed with. The 0.31 app verifies SHA256/SHA256 and rotates SHA256 key + SHA1
# digest (0.29 app since load_defaults 7.0) and SHA1 key + SHA1 digest (before); see config/initializers/message_verifiers_rotates.rb.
# `none` = no key we have verifies it: the second block lists those (blob id, whether the blob exists, dates).
#
#   oc exec -i -c rails "$(oc get pods -l app=rails -o name | head -1 | cut -d/ -f2)" -- bundle exec rails runner - \
#     < scripts/prod_signed_ids_check.rb > /tmp/prod_signed_ids_check.csv
require 'csv'
require 'base64'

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

# The blob id is readable in a signed id without any key (base64 of a JSON envelope around the serialized id); only an integer is ever read.
blob_id_of = lambda do |signed_id|
  message = Base64.decode64(CGI.unescape(signed_id).split('--').first)[/"message":"([^"]+)"/, 1]
  inner = Base64.decode64(message.to_s)
  if inner.start_with?("\x04\bi".b) then Marshal.load(inner) # rubocop:disable Security/MarshalLoad -- only an integer is ever read, guarded above
  elsif inner.match?(/\A\d+\z/) then inner.to_i
  end
rescue StandardError
  nil
end

stats = Hash.new(0)
unverifiable = []
columns = conn.select_rows(<<~SQL.squish)
  SELECT table_name, column_name FROM information_schema.columns
  WHERE table_schema = 'public' AND data_type IN ('text', 'jsonb', 'character varying') AND table_name LIKE 'decidim_%' AND table_name NOT LIKE '%versions%'
SQL
columns.each do |table, column|
  conn.select_rows("SELECT id, #{column}::text FROM #{table} WHERE #{column}::text LIKE '%active_storage/blobs/%'").each do |row|
    row.last.scan(%r{active_storage/blobs/(?:redirect|proxy)/([A-Za-z0-9_=%-]+--[a-f0-9]+)/([^"'\s<>?]+)}) do |(signed_id, url_filename)|
      signed_id = CGI.unescape(signed_id)
      match = combos.find { |_, verifier| verifier.verified(signed_id, purpose: :blob_id) }&.first
      stats[["#{table}.#{column}", match || 'none']] += 1
      unverifiable << [table, column, row.first, signed_id, CGI.unescape(url_filename.to_s).delete_suffix('\\')] unless match
    end
  end
end

puts CSV.generate_line(%w[column signed_with count])
stats.sort.each { |(column, with), count| puts CSV.generate_line([column, with, count]) }
warn stats.group_by { |(_, with), _| with }.map { |with, rows| "#{with}: #{rows.sum { _2 }}" }.join(', ')

# The ids no key verifies: where they sit, which blob they point to and when the text last changed.
puts
puts CSV.generate_line(%w[column row_id blob_id blob_exists blob_filename url_filename same_filename_blobs row_updated_at])
unverifiable.each do |table, column, row_id, signed_id, url_filename|
  blob_id = blob_id_of.call(signed_id)
  blob = blob_id && conn.select_rows("SELECT created_at, filename FROM active_storage_blobs WHERE id = #{blob_id.to_i}").first
  same_name = conn.select_values("SELECT id FROM active_storage_blobs WHERE filename = #{conn.quote(url_filename)} ORDER BY id DESC LIMIT 5").join(' ')
  updated = conn.column_exists?(table, :updated_at) && conn.select_value("SELECT updated_at FROM #{table} WHERE id = #{row_id.to_i}")
  puts CSV.generate_line(["#{table}.#{column}", row_id, blob_id, !blob.nil?, blob&.last, url_filename, same_name, updated || nil])
end
