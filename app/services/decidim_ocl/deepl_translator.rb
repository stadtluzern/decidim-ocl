# frozen_string_literal: true

module DecidimOCL
  class DeeplTranslator
    attr_reader :text, :source_locale, :target_locale, :resource, :field_name

    def initialize(resource, field_name, text, target_locale, source_locale)
      @resource = resource
      @field_name = field_name
      @text = text
      @target_locale = target_locale
      @source_locale = source_locale
    end

    def translate
      # Decidim enqueues a job per field and target locale even when the source locale has no text (a new proposals component creates
      # its states with German titles only, the admin works in it: source it, value nil, target it). DeepL answers 400 "Expected 'text'
      # parameter to be an array of strings", and Delayed Job retries it 25 times. There is nothing to translate (#228).
      return if text.blank? || source_locale.to_s == target_locale.to_s

      translation = DeepL.translate text, source_locale, target_locale

      Decidim::MachineTranslationSaveJob.perform_later(
        resource,
        field_name,
        target_locale,
        translation.text
      )
    end
  end
end
