# frozen_string_literal: true

# Global search (/search) answers 500 when a matching comment sits on a resource with comments switched off:
# CommentMetadataCell#items returns [author_item, commentable_item, comments_count_item] and comments_count_item is nil
# unless the root commentable is `commentable?`. The base CardMetadataCell#items drops nils (`@items.compact`), this
# override of it does not, so card_metadata/show.erb calls `item[:hook]` on nil. Seen on INT (#228): impulskoeniz, search
# term "test", comment on a proposal of a component with comments disabled; every visitor whose term matches such a
# comment gets the error page. Still unfixed in v0.31.9, openpoke 567b232 and develop (2026-12-03). Remove when the MD5
# check in test/lib/decidim_overrides_test.rb reports an upstream change.
Decidim::Comments::CommentMetadataCell.class_eval do
  private

  def items
    [author_item, commentable_item, comments_count_item].compact
  end
end
