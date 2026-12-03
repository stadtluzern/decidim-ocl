# frozen_string_literal: true

# Admin attachments (file upload) answer 422 on save: the form always posts an empty `link`, and Decidim 0.31 validates it
# with `validates :link, url: true`. `url:` resolves through ActiveModel::Validations to the UrlValidator of the validate_url
# gem (a dependency of omniauth_openid_connect), which rejects a blank value, while Decidim's own ::UrlValidator accepts it.
# The WAF turns the 422 into its /pages/help422 error page, so the form errors are never shown. Found on INT (#228), same fix as
# in DecidimZuerich (DecidimZuerich::Admin::AttachmentForm, 2025-08-25): validate the link only when it is not blank.
# Remove when Decidim's validator is the one that is used or the MD5 check in test/lib/decidim_overrides_test.rb reports an
# upstream change.
Decidim::Admin::AttachmentForm.class_eval do
  _validators[:link] = []
  _validate_callbacks.select { |callback| callback.filter.respond_to?(:attributes) && callback.filter.attributes.include?(:link) }
                     .each { |callback| _validate_callbacks.delete(callback) }

  validates :link, url: true, allow_blank: true
end
