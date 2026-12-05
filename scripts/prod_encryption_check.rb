# frozen_string_literal: true

# PROD pre-upgrade check, read-only (decidim.swiss#228): which key derivation the stored encrypted attributes use. Decidim 0.31
# derives the key with SHA1; this app wrote SHA1 until load_defaults 7.0 (2026-01-15) and SHA256 since. Counts per organization and
# kind how many values open with SHA1 only, with SHA256 only, or with neither (neither = wrong secret_key_base or damaged value).
# Works on 0.29 and 0.31, does not use Decidim::AttributeEncryptor:
#
#   oc exec -i -c rails $(oc get pods -l app=rails -o name | head -1 | cut -d/ -f2) -- bundle exec rails runner - \
#     < scripts/prod_encryption_check.rb > /tmp/prod_encryption_check.csv
require 'csv'

conn = ActiveRecord::Base.connection
cryptors = { sha1: OpenSSL::Digest::SHA1, sha256: OpenSSL::Digest::SHA256 }.transform_values do |digest|
  key = ActiveSupport::KeyGenerator.new('attribute', hash_digest_class: digest)
                                   .generate_key(Rails.application.secret_key_base, ActiveSupport::MessageEncryptor.key_len)
  ActiveSupport::MessageEncryptor.new(key, cipher: 'aes-256-gcm')
end
ENCRYPTED = /\A[^-]+--[^-]+--[^-]+\z/

def opens?(cryptor, value)
  cryptor.decrypt_and_verify(value)
  true
rescue ActiveSupport::MessageEncryptor::InvalidMessage
  false
end

hosts = conn.select_rows('SELECT id, host FROM decidim_organizations').to_h { |id, host| [id.to_i, host] }
stats = Hash.new { |h, k| h[k] = { total: 0, sha1: 0, sha256_only: 0, neither: 0 } }
count = lambda do |org, kind, value|
  next unless value.is_a?(String) && value.match?(ENCRYPTED)

  s = stats[[hosts[org.to_i], kind]]
  s[:total] += 1
  if opens?(cryptors[:sha1], value) then s[:sha1] += 1
  elsif opens?(cryptors[:sha256], value) then s[:sha256_only] += 1
  else s[:neither] += 1
  end
end

conn.select_rows("SELECT id, smtp_settings->>'encrypted_password' FROM decidim_organizations").each { |org, v| count.call(org, 'smtp password', v) }
conn.select_rows('SELECT id, omniauth_settings::text FROM decidim_organizations WHERE omniauth_settings IS NOT NULL').each do |org, json|
  JSON.parse(json).each_value { |v| count.call(org, 'omniauth setting', v) } if json.start_with?('{')
end
%w[metadata verification_metadata].each do |column|
  conn.select_rows(<<~SQL.squish).each { |org, json| JSON.parse(json).each_value { |v| count.call(org, "authorization #{column}", v) } }
    SELECT u.decidim_organization_id, a.#{column}::text FROM decidim_authorizations a JOIN decidim_users u ON u.id = a.decidim_user_id
    WHERE jsonb_typeof(a.#{column}) = 'object' AND a.#{column}::text <> '{}'
  SQL
end
conn.select_rows(<<~SQL.squish).each { |org, v| count.call(org, 'initiative signature', v) }
  SELECT i.decidim_organization_id, v.encrypted_metadata FROM decidim_initiatives_votes v JOIN decidim_initiatives i ON i.id = v.decidim_initiative_id
  WHERE v.encrypted_metadata IS NOT NULL AND v.encrypted_metadata <> ''
SQL

puts CSV.generate_line(%w[host kind total opens_with_sha1 opens_with_sha256_only opens_with_neither])
stats.sort_by { |(host, kind), _| [host.to_s, kind] }.each do |(host, kind), s|
  puts CSV.generate_line([host, kind, s[:total], s[:sha1], s[:sha256_only], s[:neither]])
end
warn "#{stats.values.sum { _1[:total] }} encrypted values, #{stats.values.sum { _1[:sha256_only] }} only open with SHA256, #{stats.values.sum { _1[:neither] }} open with neither"
