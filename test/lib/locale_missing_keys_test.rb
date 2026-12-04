# frozen_string_literal: true

require 'test_helper'

# German is our default locale, so a key that Decidim defines in English but not in German shows as "translation missing" on the page
# (0.31.9: the blog sorting labels, #228). Every English key of the Decidim gems must exist in German (gem or config/locales/de.yml),
# except the gaps listed in test/fixtures/known_missing_de_keys.txt, which were there when this test was written.
# A Decidim update that adds a new gap fails here with the key: translate it in config/locales/de.yml or, if the page is not used,
# add it to the list. A listed key that now exists fails too: remove it from the list.
class LocaleMissingKeysTest < ActiveSupport::TestCase
  def self.flat(hash, prefix = nil, out = {})
    hash.each do |key, value|
      path = [prefix, key].compact.join('.')
      value.is_a?(Hash) ? flat(value, path, out) : out[path] = value
    end
    out
  end

  def self.keys(locale)
    files = Gem.loaded_specs.values.select { _1.name.start_with?('decidim') }.map { File.join(_1.full_gem_path, "config/locales/#{locale}.yml") }
    files << Rails.root.join("config/locales/#{locale}.yml").to_s
    files.select { File.exist?(_1) }.flat_map { flat(YAML.load_file(_1, aliases: true)[locale] || {}).keys }.uniq
  end

  KNOWN = Rails.root.join('test/fixtures/known_missing_de_keys.txt').readlines(chomp: true).compact_blank
  MISSING = keys('en') - keys('de')

  test 'no new English key without a German translation' do
    new = MISSING - KNOWN
    assert_empty new, "Decidim keys without a German translation (add them to config/locales/de.yml or to test/fixtures/known_missing_de_keys.txt):\n#{new.sort.join("\n")}"
  end

  test 'the list of known gaps has no key that exists in German by now' do
    stale = KNOWN - MISSING
    assert_empty stale, "Remove from test/fixtures/known_missing_de_keys.txt, they are translated now:\n#{stale.sort.join("\n")}"
  end
end
