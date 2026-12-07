# frozen_string_literal: true

require 'test_helper'

# scripts/fix_hintergrundbild_banner.rb rewrites the deinklima title banner (decidim.swiss#237). The result has to survive the
# 0.31 sanitizer of the HTML content block: classes and the <img> stay, so the CSS (hintergrundbild.scss) can do the layout.
class HintergrundbildBannerTest < ActiveSupport::TestCase
  include Decidim::SanitizeHelper

  eval(File.read(Rails.root.join('scripts/fix_hintergrundbild_banner.rb')).split('# --- run').first) # rubocop:disable Security/Eval

  OLD = <<~HTML
    <section class="hintergrundbild fullwidth" style="position: relative; width: 100%; aspect-ratio: 2255 / 331; min-height: 200px; overflow: hidden;">
      <!-- Hintergrundbild: obere 2/3 -->
      <div style="position: absolute; inset: 0; background-image: url(/rails/active_storage/blobs/redirect/abc--def/Titel.jpg); background-size: cover; background-position: top;"></div>
      <!-- Slogan -->
      <div style="position: absolute; inset: 0; display: flex; align-items: center; justify-content: center; box-sizing: border-box;">
        <div style="width: 100%; max-width: 1200px; padding: 0 1rem; box-sizing: border-box;">
          <h1 style="margin: 0 0 0 -130px; color: #eaec2e; font-size: clamp(3rem, 6.5vw, 7rem);">Mitwirken am Klima der Schweiz.</h1>
        </div>
      </div>
    </section>
  HTML

  test 'inline styles are replaced by classes and an img, text and comments stay' do
    html = convert_hintergrundbild(OLD)

    assert_no_match(/style=/, html)
    assert_includes html, '<img class="hintergrundbild__bild" src="/rails/active_storage/blobs/redirect/abc--def/Titel.jpg" alt="">'
    assert_includes html, '<div class="hintergrundbild__slogan">'
    assert_includes html, '<div class="hintergrundbild__raster">'
    assert_includes html, '<h1 class="hintergrundbild__titel">Mitwirken am Klima der Schweiz.</h1>'
    assert_includes html, '<!-- Slogan -->'
  end

  test 'is idempotent and the sanitizer of the HTML block keeps the result' do
    html = convert_hintergrundbild(OLD)

    assert_equal html, convert_hintergrundbild(html)
    rendered = decidim_sanitize_editor_admin(html)
    %w(hintergrundbild__bild hintergrundbild__slogan hintergrundbild__raster hintergrundbild__titel).each { assert_includes rendered, _1 }
    assert_includes rendered, 'src="/rails/active_storage/blobs/redirect/abc--def/Titel.jpg"'
  end

  test 'html without a banner is left alone' do
    assert_equal '<p style="color: red">Hallo</p>', convert_hintergrundbild('<p style="color: red">Hallo</p>')
  end
end
