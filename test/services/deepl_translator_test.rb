# frozen_string_literal: true

require 'test_helper'
require 'minitest/mock'

# A machine translation job without text (the source locale has no value) must not reach DeepL: it answers 400 and Delayed Job
# retries the job 25 times (INT 2026-12-08: new proposals component, states with German titles only, admin working in Italian).
class DeeplTranslatorTest < ActiveSupport::TestCase
  def translate(text, target, source)
    deepl_calls = []
    saved = []
    DeepL.stub :translate, ->(*args) { (deepl_calls << args) && Struct.new(:text).new('Übersetzt') } do
      Decidim::MachineTranslationSaveJob.stub :perform_later, ->(*args) { saved << args } do
        DecidimOCL::DeeplTranslator.new(Object.new, 'title', text, target, source).translate
      end
    end
    [deepl_calls, saved]
  end

  test 'a text is translated and saved' do
    deepl_calls, saved = translate('Angenommen', 'fr', 'de')

    assert_equal [%w[Angenommen de fr]], deepl_calls
    assert_equal 'Übersetzt', saved.first.last
  end

  test 'nothing is sent to DeepL without text or with the same source and target locale' do
    [[nil, 'fr', 'it'], ['', 'fr', 'it'], ['Text', 'it', 'it']].each do |args|
      deepl_calls, saved = translate(*args)

      assert_empty deepl_calls, args.inspect
      assert_empty saved, args.inspect
    end
  end
end
