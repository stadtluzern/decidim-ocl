# frozen_string_literal: true

#  Decidim Luzern Override
#
#  Original:
#    Module: decidim-reporting_proposals
#    File: app/helpers/concerns/decidim/reporting_proposals/admin/proposals_helper_override.rb
#
#  Why?:
#    A proposal that has a state but no answered_at (33 on INT, 12 in the PROD copy of 2026-11-27) made the module raise:
#    grace_period_evaluating? compares Time.current with last_day_to_evaluate, which is nil without answered_at, and
#    time_elapsed_to_answer passes the nil to distance_of_time_in_words. That broke the admin proposals export of the
#    component, the daily OpenDataJob (retried 25 times, about 20 days) and the admin list (decidim.swiss#228).
#    Without an answer date there is no evaluation period to count, so there is nothing to show.

module DecidimOCL
  module Proposals
    module Admin
      # Prepended to Decidim::Proposals::Admin::ProposalsHelper, which also is what the proposal serializer includes
      module OverdueHelper
        def grace_period_evaluating?(proposal)
          proposal.answered? && super
        end

        def time_elapsed_to_answer(proposal)
          super if proposal.answered_at
        end
      end
    end
  end
end
