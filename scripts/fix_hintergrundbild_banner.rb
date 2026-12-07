# frozen_string_literal: true

# One-time data fix for the 0.29.7 -> 0.31.9 upgrade (decidim.swiss#237): the title banner of the deinklima home page.
#
# It is an HTML content block whose layout and background image are inline styles. Decidim 0.31 sanitizes the block when rendering and
# drops position, inset, background-image, background-size, box-sizing and font-size. The layout now lives in
# app/packs/stylesheets/extra/hintergrundbild.scss; this rewrites the stored HTML of every HTML block with `class="hintergrundbild`:
# the inline styles go, the classes `hintergrundbild__bild|slogan|raster|titel` come, and the background-image div becomes
# <img class="hintergrundbild__bild" src="...">, which the sanitizer keeps. Text, comments and the image URL stay as they are.
# Running it again changes nothing (no style attribute left in the banner).
#
# Run after the deploy of the image that contains the CSS. Dry run by default, APPLY=1 writes.
#
#   N=pitc-decidim-stlu-int; P=$(oc -n $N get pods -l app=rails -o name | cut -d/ -f2 | head -1)
#   oc -n $N exec -i -c rails $P -- bundle exec rails runner - < scripts/fix_hintergrundbild_banner.rb
#   oc -n $N exec -i -c rails $P -- env APPLY=1 bundle exec rails runner - < scripts/fix_hintergrundbild_banner.rb
require 'nokogiri'

def convert_hintergrundbild(html)
  fragment = Nokogiri::HTML5.fragment(html)
  fragment.css('section.hintergrundbild').each do |section|
    section.remove_attribute('style')
    section.css('div').each do |div|
      style = div['style'].to_s
      if (url = style[/background-image:\s*url\(\s*["']?([^"')]+)["']?\s*\)/, 1])
        img = Nokogiri::XML::Node.new('img', fragment.document)
        img['class'] = 'hintergrundbild__bild'
        img['src'] = url
        img['alt'] = ''
        div.replace(img)
      else
        div.remove_attribute('style')
        klass = if style.include?('align-items') then 'hintergrundbild__slogan'
                elsif style.include?('max-width') then 'hintergrundbild__raster'
                end
        div['class'] = klass if klass
      end
    end
    section.css('h1').each do |h1|
      h1.remove_attribute('style')
      h1['class'] = 'hintergrundbild__titel'
    end
  end
  fragment.to_html
end

# --- run
apply = ENV['APPLY'] == '1'
fixed = 0

Decidim::ContentBlock.where(manifest_name: 'html').find_each do |block|
  settings = (block[:settings] || {}).dup
  changed = settings.keys.select do |key|
    next false unless key.start_with?('html_content_') && settings[key].is_a?(String) && settings[key].include?('hintergrundbild')

    new_html = convert_hintergrundbild(settings[key])
    next false if new_html == settings[key]

    settings[key] = new_html
  end
  next if changed.empty?

  fixed += 1
  puts "#{block.organization.host} (content block #{block.id}, #{block.scope_name}): #{changed.join(', ')}"
  block.update_columns(settings:) if apply # rubocop:disable Rails/SkipsModelValidations
end
puts "#{apply ? 'APPLIED' : 'DRY RUN, nothing written'}: #{fixed} banner block(s)"
